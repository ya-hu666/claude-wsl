// Reads, validates and transactionally replaces the private inputs in runtime/proxy.
// Secrets never leave this module: the browser only learns whether one is stored.
const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const { randomUUID } = require('node:crypto');
const { execFileSync } = require('node:child_process');
const subscription = require('../runtime/subscription.cjs');

const TYPES = ['socks5', 'http', 'vless', 'vmess', 'trojan', 'hysteria2', 'ss'];
const RESERVED_NAMES = new Set(['Pinned exit', 'Upstream fallback', 'DIRECT', 'REJECT', 'GLOBAL', 'PASS']);
const BASE_KEYS = ['name', 'type', 'server', 'port', 'username', 'password'];
const FORBIDDEN_KEYS = new Set([...BASE_KEYS, 'dialer-proxy', 'skip-cert-verify', '__proto__']);
const SECRET = /pass|secret|token|uuid|psk|private-key|pre-shared-key|^auth|cookie/i;
const MASK = '********';

class InputError extends Error {}
const isObject = v => v !== null && typeof v === 'object' && !Array.isArray(v);
const text = v => (typeof v === 'string' ? v.trim() : '');

const nonPublic = new net.BlockList();
for (const [ip, bits] of [['0.0.0.0', 8], ['10.0.0.0', 8], ['100.64.0.0', 10], ['127.0.0.0', 8],
  ['169.254.0.0', 16], ['172.16.0.0', 12], ['192.0.0.0', 24], ['192.0.2.0', 24], ['192.168.0.0', 16],
  ['198.18.0.0', 15], ['198.51.100.0', 24], ['203.0.113.0', 24], ['224.0.0.0', 3]])
  nonPublic.addSubnet(ip, bits);
const isPublicIPv4 = ip => net.isIPv4(ip) && !nonPublic.check(ip);

function mask(value, key = '') {
  if (Array.isArray(value)) return value.map(v => mask(v, key));
  if (isObject(value)) return Object.fromEntries(Object.entries(value).map(([k, v]) => [k, mask(v, k)]));
  return SECRET.test(key) && value !== '' ? MASK : value;
}

function unmask(value, previous, label) {
  if (Array.isArray(value)) return value.map((v, i) => unmask(v, previous?.[i], label));
  if (isObject(value))
    return Object.fromEntries(Object.entries(value).map(([k, v]) =>
      [k, unmask(v, isObject(previous) && Object.hasOwn(previous, k) ? previous[k] : undefined, label)]));
  if (value !== MASK) return value;
  if (previous === undefined || previous === null || typeof previous === 'object')
    throw new InputError(`${label}：高级参数里有 ${MASK} 占位符，但没有可沿用的旧值，请重新填写。`);
  return previous;
}

function port(value, label) {
  const n = Number(value);
  if (!Number.isInteger(n) || n < 1 || n > 65535) throw new InputError(`${label}：端口须为 1–65535。`);
  return n;
}

const sameEndpoint = (a, b) => Boolean(a && a.type === b.type && a.server === b.server && a.port === b.port);

// A stored password is only reused for the endpoint it was saved for.
function password(input, previous, next, label) {
  if (typeof input === 'string' && input) return input;
  if (!previous?.password) return undefined;
  if (!sameEndpoint(previous, next)) throw new InputError(`${label}：服务器或端口已变更，请重新输入密码。`);
  return previous.password;
}

function read(dir, file) {
  let data;
  try { data = fs.readFileSync(path.join(dir, file), 'utf8'); }
  catch (e) { if (e.code === 'ENOENT') return null; throw new InputError(`无法读取 ${file}。`); }
  // Do not forward parser excerpts; they may contain credentials.
  try { return JSON.parse(data.replace(/^\uFEFF/, '')); }
  catch { throw new InputError(`${file} 不是有效的 JSON。`); }
}

function load(dir) {
  const many = read(dir, 'upstreams.json');
  const one = read(dir, 'node.json');
  const nodes = many ?? (one ? [one] : []);
  if (!Array.isArray(nodes) || !nodes.every(isObject)) throw new InputError('中转代理配置格式不正确。');
  const exit = read(dir, 'exit.json');
  if (exit !== null && !isObject(exit)) throw new InputError('exit.json 格式不正确。');
  return { nodes, exit, subscription: read(dir, subscription.INFO) };
}

function publicView(dir) {
  try {
    const { nodes, exit, subscription: sub } = load(dir);
    return {
      subscription: sub && { id: subscription.sourceId(sub), version: sub.file, host: subscription.label(sub), refreshable: Boolean(sub.url || sub.path), node: sub.node ?? '', updatedAt: sub.updatedAt },
      nodes: nodes.map(n => ({
        origin: n.name, name: n.name, type: n.type, server: n.server, port: n.port,
        username: n.username ?? '', hasPassword: Boolean(n.password),
        extra: mask(Object.fromEntries(Object.entries(n).filter(([k]) => !BASE_KEYS.includes(k)))),
      })),
      exit: exit && exit.type === 'subscription' ? { type: 'subscription', node: exit.node } : exit && { type: exit.type, server: exit.server, port: exit.port, username: exit.username ?? '', hasPassword: Boolean(exit.password) },
    };
  } catch (e) {
    if (!(e instanceof InputError)) throw e;
    return { subscription: null, nodes: [], exit: null, error: e.message };
  }
}

// pending is a subscription that the user has just loaded: { url | path | name, content, nodes, groups }.
function buildSubscription(input, previous, pending) {
  const source = pending ? { url: pending.url, path: pending.path, name: pending.name, file: subscription.fileName(pending.content), updatedAt: Date.now() } : previous.subscription;
  if (!source) throw new InputError('请先读取订阅，或导入 Clash 配置。');
  const node = text(input.node);
  const known = name => !pending || [...pending.nodes, ...pending.groups ?? []].some(n => n.name === name);
  if (node && !known(node)) throw new InputError('选择的节点或策略组不在订阅里，请重新选择。');
  return { info: { url: source.url, path: source.path, name: source.name, file: source.file, updatedAt: source.updatedAt, ...(node ? { node } : {}) }, known };
}

function build(input, previous, pending) {
  if (!isObject(input) || !Array.isArray(input.nodes) || !isObject(input.exit)) throw new InputError('请求格式不正确。');
  const sub = input.subscription ? buildSubscription(input.subscription, previous, pending) : null;
  if (sub && input.nodes.length) throw new InputError('订阅和手动节点只能用一种。');
  const egressIp = text(input.egressIp);
  if (egressIp && !isPublicIPv4(egressIp)) throw new InputError('固定 IP 须为公网 IPv4 地址。');
  if (input.exit.type === 'subscription') {
    const name = text(input.exit.node);
    if (!sub) throw new InputError('用订阅节点做固定 IP，需要先读取订阅。');
    if (!name || !sub.known(name)) throw new InputError('请选择哪个节点或策略组是固定 IP。');
    return { subscription: { ...sub.info, exitNode: name }, nodes: [], exit: { type: 'subscription', node: name }, egressIp };
  }
  const names = new Set();
  const nodes = input.nodes.map((raw, i) => {
    if (!isObject(raw)) throw new InputError('请求格式不正确。');
    const name = text(raw.name);
    const label = `节点 ${i + 1}${name ? `（${name}）` : ''}`;
    if (!name) throw new InputError(`${label}：请填写名称。`);
    if (RESERVED_NAMES.has(name)) throw new InputError(`${label}：这个名称不能用。`);
    if (names.has(name)) throw new InputError(`${label}：名称重复。`);
    names.add(name);
    if (!TYPES.includes(raw.type)) throw new InputError(`${label}：不支持的协议。`);
    const server = text(raw.server);
    if (!net.isIPv4(server)) throw new InputError(`${label}：服务器须为 IPv4 地址，不能用域名（避免解析时泄漏 DNS）。`);
    const node = { name, type: raw.type, server, port: port(raw.port, label) };
    const old = previous.nodes.find(n => n.name === raw.origin);
    const username = text(raw.username);
    if (username) node.username = username;
    const loginOptional = raw.type === 'socks5' || raw.type === 'http';
    if (!loginOptional || username) {
      const secret = password(raw.password, old, node, label);
      if (secret) node.password = secret;
    }
    if (['trojan', 'hysteria2', 'ss'].includes(raw.type) && !node.password)
      throw new InputError(`${label}：${raw.type} 需要密码。`);
    const extra = raw.extra ?? {};
    if (!isObject(extra)) throw new InputError(`${label}：高级参数须为 JSON 对象。`);
    for (const key of Object.keys(extra))
      if (FORBIDDEN_KEYS.has(key)) throw new InputError(`${label}：高级参数不允许包含 ${key}。`);
    Object.assign(node, unmask(extra, sameEndpoint(old, node) ? old : undefined, label));
    if (['vless', 'vmess'].includes(raw.type) && !node.uuid)
      throw new InputError(`${label}：${raw.type} 需要在高级参数里填写 uuid。`);
    if (raw.type === 'ss' && !node.cipher) throw new InputError(`${label}：ss 需要在高级参数里填写 cipher。`);
    return node;
  });

  const label = '固定 IP 代理';
  if (!['socks5', 'http'].includes(input.exit.type)) throw new InputError(`${label}：协议须为 socks5 或 http。`);
  const target = { type: input.exit.type, server: text(input.exit.server), port: port(input.exit.port, label) };
  if (!net.isIPv4(target.server)) throw new InputError(`${label}：服务器须为 IPv4 地址。`);
  const username = text(input.exit.username);
  const secret = username ? password(input.exit.password, previous.exit, target, label) : undefined;
  if (username ? !secret : input.exit.password) throw new InputError(`${label}：用户名和密码须同时填写，或都留空。`);
  const { username: _user, password: _password, ...kept } = sameEndpoint(previous.exit, target) ? previous.exit : {};
  const exit = { ...kept, ...target, ...(username ? { username, password: secret } : {}), ...(target.type === 'socks5' ? { udp: false } : {}) };

  return { subscription: sub?.info ?? null, nodes, exit, egressIp };
}

const paths = root => ({ dir: path.join(root, 'runtime', 'proxy'), preparer: path.join(root, 'runtime', 'prepare-proxy.cjs') });

// Validate in a staging directory with the launcher's own policy, then swap.
// A launcher running mid-swap sees an inconsistent set, which it rejects by closing the gate.
function stage(root, input, commit, pending) {
  const { dir, preparer } = paths(root);
  if (fs.existsSync(path.join(dir, 'alternate-exit.json')))
    throw new InputError('runtime/proxy 里存在 alternate-exit.json，出口有歧义，请先移走它。');
  let previous;
  try { previous = load(dir); }
  catch (e) { if (!(e instanceof InputError)) throw e; previous = { nodes: [], exit: null, subscription: null }; }
  const built = build(input, previous, pending);
  const files = {
    ...(built.subscription ? { [subscription.INFO]: JSON.stringify(built.subscription, null, 2) } : { 'upstreams.json': JSON.stringify(built.nodes, null, 2) }),
    'exit.json': JSON.stringify(built.exit, null, 2),
    ...(built.exit.server ? { 'approved-exit.pin': built.exit.server + '\n' } : {}),
  };
  const nodeFile = built.subscription?.file;
  if (nodeFile) {
    try { files[nodeFile] = pending ? pending.content : fs.readFileSync(path.join(dir, nodeFile)); }
    catch { throw new InputError('保存的订阅内容丢失，请重新读取订阅。'); }
  }
  const temp = path.join(dir, '.panel-' + randomUUID());
  fs.mkdirSync(temp, { recursive: true, mode: 0o700 });
  try {
    for (const [name, data] of Object.entries(files)) fs.writeFileSync(path.join(temp, name), data, { mode: 0o600 });
    try { execFileSync(process.execPath, [preparer, '--check-inputs', temp], { stdio: 'pipe', windowsHide: true }); }
    catch { throw new InputError('配置未通过启动器的校验策略，未作任何改动。'); }
    if (commit) {
      const removed = ['node.json', 'upstreams.json', subscription.INFO, 'approved-exit.pin'].filter(name => !(name in files));
      const affected = [...Object.keys(files), ...removed];
      const backup = affected.map(name => {
        const file = path.join(dir, name);
        return [file, fs.existsSync(file) ? fs.readFileSync(file) : null];
      });
      try {
        for (const name of Object.keys(files)) fs.renameSync(path.join(temp, name), path.join(dir, name));
        for (const name of removed) fs.rmSync(path.join(dir, name), { force: true });
        subscription.removeOldFiles(dir, nodeFile);
      } catch (e) {
        for (const [file, data] of backup)
          if (data) fs.writeFileSync(file, data, { mode: 0o600 }); else fs.rmSync(file, { force: true });
        throw e;
      }
    }
  } finally { fs.rmSync(temp, { recursive: true, force: true }); }
  return { egressIp: built.egressIp };
}

module.exports = { InputError, paths, publicView, stage, isPublicIPv4, TYPES };
