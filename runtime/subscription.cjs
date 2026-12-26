// Clash-style subscriptions, from a link or a configuration file: read the nodes and policy
// groups and keep a local copy.
// mihomo itself reads the content, so every format that Clash Verge accepts works here.
const fs = require('node:fs');
const http = require('node:http');
const net = require('node:net');
const os = require('node:os');
const path = require('node:path');
const { createHash, randomBytes } = require('node:crypto');
const { spawn } = require('node:child_process');
const groups = require('./clash-groups.cjs');

const INFO = 'subscription.json';
const LIMIT = 20 * 1024 * 1024;
const wait = ms => new Promise(resolve => setTimeout(resolve, ms));

// Also accepts the clash://install-config?url=... links behind "import" buttons.
function parseLink(text) {
  let value = String(text ?? '').trim();
  const wrapped = /^(?:clash|clash-verge|clashmeta|mihomo):\/\/.*?[?&]url=([^&]+)/i.exec(value);
  if (wrapped) value = decodeURIComponent(wrapped[1]);
  let url;
  try { url = new URL(value); } catch { throw new Error('订阅链接不正确，应以 https:// 开头。'); }
  if (!['http:', 'https:'].includes(url.protocol)) throw new Error('订阅链接不正确，应以 https:// 开头。');
  return url.href;
}

async function download(link, fallback) {
  const url = parseLink(link);
  let reason;
  try {
    const r = await fetch(url, { headers: { 'User-Agent': 'clash.meta' }, signal: AbortSignal.timeout(20000) });
    if (!r.ok) throw new Error(`服务器返回 ${r.status}`);
    const data = Buffer.from(await r.arrayBuffer());
    if (data.length > LIMIT) throw new Error('内容过大');
    return data;
  } catch (e) { reason = e.name === 'TimeoutError' ? '连接超时' : e.cause?.code || e.message; }
  // Windows PowerShell uses the system proxy, so an active Clash Verge can help here.
  if (fallback) {
    const data = await fallback(url).catch(() => null);
    if (data?.length) return data;
  }
  // Never include the link: it contains the account token.
  throw new Error(`下载订阅失败：${reason}。请检查链接是否过期。`);
}

const freePort = () => new Promise((resolve, reject) => {
  const s = net.createServer().once('error', reject).listen(0, '127.0.0.1', () => { const { port } = s.address(); s.close(() => resolve(port)); });
});

const query = (port, secret) => new Promise((resolve, reject) => {
  http.get({ host: '127.0.0.1', port, path: '/providers/proxies/subscription', headers: { Authorization: `Bearer ${secret}` }, timeout: 2000 }, r => {
    let text = '';
    r.setEncoding('utf8').on('data', d => { text += d; }).on('end', () => { try { resolve(JSON.parse(text)); } catch (e) { reject(e); } });
  }).on('error', reject).on('timeout', function () { this.destroy(new Error('timeout')); });
});

// A short-lived mihomo without any proxy port reads the file and reports the nodes.
async function readContent(exe, content) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'claude-wsl-sub-'));
  const port = await freePort(), secret = randomBytes(16).toString('hex');
  let child;
  try {
    fs.writeFileSync(path.join(dir, 'nodes.yaml'), content, { mode: 0o600 });
    fs.writeFileSync(path.join(dir, 'config.yaml'), JSON.stringify({
      'external-controller': `127.0.0.1:${port}`, secret, mode: 'rule', 'log-level': 'silent', 'geo-auto-update': false, dns: { enable: false },
      'proxy-providers': { subscription: { type: 'file', path: './nodes.yaml', 'health-check': { enable: false, url: 'https://www.gstatic.com/generate_204', interval: 0 } } },
      'proxy-groups': [{ name: 'All', type: 'select', use: ['subscription'] }], rules: ['MATCH,DIRECT'],
    }), { mode: 0o600 });
    child = spawn(exe, ['-d', dir, '-f', path.join(dir, 'config.yaml')], { stdio: 'ignore', windowsHide: true });
    let failed = false;
    child.on('error', () => { failed = true; }).on('exit', () => { failed = true; });
    for (let i = 0; i < 60 && !failed; i++) {
      await wait(150);
      const answer = await query(port, secret).catch(() => null);
      if (answer?.proxies) {
        const notice = new RegExp(groups.NOTICE, 'i');
        const nodes = answer.proxies.filter(p => !groups.LOCAL_TYPES.includes(p.type.toLowerCase()) && !notice.test(p.name)).map(p => ({ name: p.name, type: p.type }));
        if (nodes.length) return { nodes, groups: [...groups.parse(content).groups].map(([name, g]) => ({ name, type: g.type, count: g.members.length + g.payload.length })) };
        break;
      }
    }
    throw new Error('订阅里没有找到可用节点。请确认是 Clash 订阅链接或 Clash 配置文件，并且套餐没有过期。');
  } finally {
    if (child && child.exitCode === null) { child.kill(); await Promise.race([new Promise(r => child.once('exit', r)), wait(3000)]); }
    fs.rmSync(dir, { recursive: true, force: true, maxRetries: 5, retryDelay: 200 });
  }
}

function readFile(file) {
  try {
    if (fs.statSync(file).size > LIMIT) throw new Error();
    return fs.readFileSync(file);
  } catch { throw new Error('无法读取 Clash Verge 的配置。请确认 Clash Verge 已安装并启用了配置。'); }
}
// What the page may show. The rest of a link is an account token.
const label = info => (info.url ? new URL(info.url).hostname : info.path ? 'Clash Verge 当前配置' : info.name);

const fileName = content => `subscription-${createHash('sha256').update(content).digest('hex').slice(0, 16)}.yaml`;
// Tells two saved subscriptions apart. New nodes from the same source keep it, and it does not reveal the link.
const sourceId = info => createHash('sha256').update(JSON.stringify(info.url ? ['url', info.url] : info.path ? ['path', info.path] : ['file', info.name, info.file])).digest('hex').slice(0, 16);
function readInfo(dir) {
  try { return JSON.parse(fs.readFileSync(path.join(dir, INFO), 'utf8')); } catch (e) { if (e.code === 'ENOENT') return null; throw new Error('subscription.json 无法读取。'); }
}
function removeOldFiles(dir, keep) {
  for (const name of fs.readdirSync(dir)) if (/^subscription-[0-9a-f]{16}\.yaml$/.test(name) && name !== keep) fs.rmSync(path.join(dir, name), { force: true });
}

// Replace the cached nodes only with content that mihomo accepts. The file name carries the
// digest, so the generated configuration changes and the launcher restarts the proxy.
async function refresh(dir, exe, fallback) {
  const info = readInfo(dir);
  // A file that the user picked by hand has no source to read again.
  if (!info?.url && !info?.path) return null;
  const content = info.url ? await download(info.url, fallback) : readFile(info.path);
  const found = await readContent(exe, content);
  const wanted = [info.node, info.exitNode].filter(Boolean);
  const missing = wanted.find(name => ![...found.nodes, ...found.groups].some(n => n.name === name));
  if (missing) throw new Error(`新的订阅里没有“${missing}”，已保留原来的节点。请重新选择。`);
  const file = fileName(content);
  // A running mihomo watches this file and would start all its checks again.
  if (!fs.existsSync(path.join(dir, file))) fs.writeFileSync(path.join(dir, file), content, { mode: 0o600 });
  const temp = path.join(dir, INFO + '.new');
  fs.writeFileSync(temp, JSON.stringify({ ...info, file, updatedAt: Date.now() }, null, 2), { mode: 0o600 });
  fs.renameSync(temp, path.join(dir, INFO));
  removeOldFiles(dir, file);
  return { ...found, version: file };
}

module.exports = { INFO, parseLink, download, readFile, readContent, label, fileName, sourceId, readInfo, refresh, removeOldFiles };

// The launcher calls this once a day. A failed update keeps the previous nodes.
if (require.main === module) {
  const dir = path.join(__dirname, 'proxy');
  refresh(dir, path.join(dir, 'mihomo.exe')).then(() => process.exit(0), e => {
    // Try again in an hour instead of delaying every start.
    const hour = 3600 * 1000, file = path.join(dir, INFO);
    if (fs.existsSync(file)) fs.utimesSync(file, new Date(), new Date(Date.now() - 23 * hour));
    console.error(e.message);
    process.exit(1);
  });
}
