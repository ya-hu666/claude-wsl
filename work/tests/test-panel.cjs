// node --test work/tests/test-panel.cjs   (no WSL, proxy or network access needed)
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const project = path.join(__dirname, '../..');
const { createPanel, listen } = require('../../panel/server.cjs');

const ok = { code: 0, out: '', err: '' };
const input = () => ({
  nodes: [
    { name: 'A', type: 'hysteria2', server: '198.51.100.1', port: '443', password: 'node-secret', extra: { sni: 'example.com', 'obfs-password': 'obfs-secret' } },
    { name: 'B', type: 'socks5', server: '198.51.100.2', port: 1080 },
  ],
  exit: { type: 'socks5', server: '203.0.113.1', port: '1080', username: 'u', password: 'exit-secret' }, egressIp: '8.8.8.8',
});

async function fixture(t, overrides = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'panel-'));
  const dir = path.join(root, 'runtime/proxy');
  fs.mkdirSync(dir, { recursive: true });
  for (const name of ['prepare-proxy.cjs', 'subscription.cjs', 'clash-groups.cjs', 'vendor']) fs.cpSync(path.join(project, 'runtime', name), path.join(root, 'runtime', name), { recursive: true });
  fs.mkdirSync(path.join(root, 'work/rebuild/guest'), { recursive: true });
  fs.copyFileSync(path.join(project, 'work/rebuild/guest/components.json'), path.join(root, 'work/rebuild/guest/components.json'));
  fs.mkdirSync(path.join(root, 'work/linux'));
  if (overrides.version) fs.writeFileSync(path.join(root, 'version.txt'), overrides.version);
  const calls = [], jobs = [];
  const log = name => async (...a) => { calls.push(name === 'ip' ? `ip ${a[0]}` : name); return ok; };
  const system = {
    distro: async () => 'running', hasProxyBinary: () => true, protect: log('protect'), closeGate: log('close'),
    setEgressIp: log('ip'), start: log('start'), stop: log('stop'), saveJob: (_, job) => { jobs.push(job); },
    guardStatus: async () => ({ ...ok, out: JSON.stringify({ open: true, monitor_alive: true, expected_ip: '8.8.8.8', kernel_lease: 'elements = { 172.20.0.1 }' }) }),
    checks: async () => ({ ...ok, out: '[{"Name":"Node.js","Ok":true,"Detail":"22","Later":false}]' }),
    guestState: async () => ({ ...ok, out: 'complete\n["core"]' }),
    ...overrides,
  };
  const { server, token } = createPanel({ root, system, restart: () => calls.push('restart') });
  await listen(server, 0);
  t.after(() => { server.close(); fs.rmSync(root, { recursive: true, force: true }); });
  const port = server.address().port;
  const request = (name, data, headers = {}) => new Promise((resolve, reject) => {
    const req = http.request({ host: '127.0.0.1', port, path: name, method: data ? 'POST' : 'GET', headers: { 'X-Panel-Token': token, ...headers } }, res => {
      let s = ''; res.on('data', d => s += d).on('end', () => resolve({ status: res.statusCode, text: s, json: () => JSON.parse(s) }));
    });
    req.on('error', reject); req.end(data && JSON.stringify(data));
  });
  const json = f => JSON.parse(fs.readFileSync(path.join(dir, f)));
  return { dir, calls, jobs, request, json };
}

test('apply closes the gate before changing anything and reopens last', async t => {
  const f = await fixture(t);
  fs.writeFileSync(path.join(f.dir, 'node.json'), '{"name":"old","type":"socks5","server":"198.51.100.9","port":1}');
  const r = (await f.request('/api/apply', input())).json();
  assert.equal(r.ok, true, JSON.stringify(r));
  assert.deepEqual(f.calls, ['close', 'protect', 'ip 8.8.8.8', 'start']);
  assert.deepEqual(fs.readdirSync(f.dir).sort(), ['approved-exit.pin', 'exit.json', 'upstreams.json']);
  assert.equal(f.json('exit.json').udp, false);
  // The launcher's own generator accepts the result.
  const g = spawnSync(process.execPath, [path.join(f.dir, '../prepare-proxy.cjs'), '192.0.2.1', '192.0.2.2', 'NIC'], { encoding: 'utf8' });
  assert.equal(g.status, 0, g.stderr);
  assert.deepEqual(f.json('config.yaml').rules, ['MATCH,Pinned exit']);
});

test('secrets stay on the host and are kept only for the same endpoint', async t => {
  const f = await fixture(t);
  await f.request('/api/apply', input());
  const view = await f.request('/api/config');
  assert.doesNotMatch(view.text, /secret/);
  const c = view.json();
  const keep = { nodes: c.nodes, exit: c.exit, egressIp: '' };
  keep.nodes[0].name = 'Renamed';
  assert.equal((await f.request('/api/apply', keep)).json().ok, true);
  assert.equal(f.json('upstreams.json')[0].password, 'node-secret');
  assert.equal(f.json('upstreams.json')[0]['obfs-password'], 'obfs-secret');
  assert.equal(f.json('exit.json').password, 'exit-secret');
  keep.exit.server = '203.0.113.2';
  keep.nodes[0].origin = 'Renamed';
  const moved = await f.request('/api/apply', keep);
  assert.equal(moved.status, 400);
  assert.match(moved.text, /重新输入密码/);
  assert.equal(f.json('exit.json').server, '203.0.113.1');
});

test('invalid input never touches the gate or the files', async t => {
  const f = await fixture(t);
  const bad = [
    d => { d.exit.type = 'ss'; }, d => { d.exit.username = ''; }, d => { d.nodes[0].server = 'proxy.example.com'; }, d => { d.nodes[1].name = 'A'; },
    d => { d.nodes[0].extra['skip-cert-verify'] = true; }, d => { d.nodes[0].extra['dialer-proxy'] = 'B'; },
    d => { d.exit.port = 70000; }, d => { d.exit.password = ''; }, d => { d.egressIp = '192.168.1.1'; },
    d => { d.nodes[0].name = 'DIRECT'; }, d => { d.nodes[0].type = 'direct'; },
  ];
  for (const change of bad) {
    const d = input(); change(d);
    assert.equal((await f.request('/api/apply', d)).status, 400, String(change));
  }
  assert.deepEqual(f.calls, []);
  assert.deepEqual(fs.readdirSync(f.dir), []);
});

test('a failed step stops the sequence', async t => {
  const f = await fixture(t, { closeGate: async () => ({ code: 1, out: '', err: 'nope' }) });
  const r = (await f.request('/api/apply', input())).json();
  assert.equal(r.ok, false);
  assert.deepEqual(f.calls, []);
  assert.deepEqual(fs.readdirSync(f.dir), []);
});

test('concurrent changes are refused', async t => {
  let release;
  const f = await fixture(t, { start: () => new Promise(r => { release = () => r(ok); }) });
  const first = f.request('/api/start', {});
  while (!release) await new Promise(r => setTimeout(r, 5));
  assert.equal((await f.request('/api/close', {})).status, 409);
  release();
  assert.equal((await first).json().ok, true);
});

test('the network can be closed during a download and stays closed', async t => {
  let say, release;
  const f = await fixture(t, { updateApps: (root, onText) => new Promise(r => { say = onText; release = () => r(ok); }) });
  await f.request('/api/update-apps', {});
  assert.equal((await f.request('/api/close', {})).json().ok, true);
  assert.deepEqual(f.calls, ['close']);
  say('== 下载并安装更新\n');
  assert.deepEqual(f.calls, ['close', 'close'], 'the script verified the network after the first one');
  assert.equal((await f.request('/api/stop', {})).status, 409, 'packages may be half installed');
  await f.request('/api/close', {});
  release();
  await settled(f);
  assert.equal(f.calls.length, 3, 'somebody may have opened the network again on purpose');
  const failing = await fixture(t, { closeGate: async () => ({ code: 1, out: '', err: 'nope' }), updateApps: () => new Promise(() => {}) });
  await failing.request('/api/update-apps', {});
  assert.match((await failing.request('/api/close', {})).text, /断网没有成功：nope/);
});

test('all windows share one read of the state, but never one from before a change', async t => {
  let reads = 0;
  const f = await fixture(t, { distro: async () => { reads++; await new Promise(r => setTimeout(r, 20)); return 'running'; } });
  await Promise.all([1, 2, 3].map(() => f.request('/api/status')));
  await f.request('/api/status');
  assert.equal(reads, 1);
  await f.request('/api/status?fresh');
  assert.equal(reads, 2, 'a window that becomes visible');
  await f.request('/api/start', {});
  await f.request('/api/status');
  assert.equal(reads, 3);
});

test('a WSL that does not answer is not a missing installation', async t => {
  const { distro } = require('../../panel/system.cjs');
  const late = { code: -1, out: '', err: '', timedOut: true }, none = { code: 4294967295, out: 'no distributions', err: '' };
  const ask = (...answers) => distro(async () => answers.shift() ?? assert.fail('asked too often'));
  assert.equal(await ask({ ...ok, out: 'Claude-WSL' }), 'running');
  assert.equal(await ask(none, { ...ok, out: 'Ubuntu\r\nClaude-WSL' }), 'stopped');
  assert.equal(await ask(none, { ...ok, out: 'Ubuntu' }), 'missing');
  assert.equal(await ask(late), 'unknown');
  assert.equal(await ask(none, late), 'unknown');
  assert.equal(await ask(none, none, { code: 1, out: '', err: '' }), 'missing', 'WSL without distributions, or no WSL');
  assert.equal(await ask(none, none, { ...ok, out: 'HKEY_CURRENT_USER\\...\\{1}\r\n    DistributionName    REG_SZ    Claude-WSL\r\n' }), 'unknown');

  const f = await fixture(t, { distro: async () => 'unknown', guardStatus: () => assert.fail('asked'), setup: () => assert.fail('installed') });
  assert.equal((await f.request('/api/status')).json().distro, 'unknown');
  assert.equal((await f.request('/api/install', { mode: 'install', components: [], proxy: input() })).status, 503);
  assert.equal((await f.request('/api/apply', input())).json().ok, false);
  assert.deepEqual(f.calls, []);
});

// Plays mihomo: every "name:" of the file is a node.
const reader = `#!${process.execPath}
const fs = require('node:fs'), path = require('node:path'), dir = process.argv[3];
const c = JSON.parse(fs.readFileSync(path.join(dir, 'config.yaml')));
const proxies = [...fs.readFileSync(path.join(dir, 'nodes.yaml'), 'utf8').matchAll(/name: (\\w+)/g)].map(m => ({ name: m[1], type: 'Socks5' }));
require('node:http').createServer((q, r) => r.end(JSON.stringify({ proxies }))).listen(c['external-controller'].split(':')[1], '127.0.0.1');`;

test('every window saves the subscription that it shows', { skip: process.platform === 'win32' }, async t => {
  let verge = '';
  const f = await fixture(t, { proxyProgram: root => path.join(root, 'reader'), clashVergeConfig: () => verge });
  const root = path.join(f.dir, '../..');
  fs.writeFileSync(path.join(root, 'reader'), reader, { mode: 0o755 });
  verge = path.join(root, 'verge.yaml');
  const nodes = name => `proxies:\n  - {name: ${name}, type: socks5, server: 192.0.2.1, port: 1}\n`;
  const load = async (name, node) => (await f.request('/api/subscription', { content: nodes(node), name })).json();
  const save = id => f.request('/api/apply', { ...input(), nodes: [], subscription: { id, node: '' } });
  const saved = async () => (await f.request('/api/config')).json().subscription;

  const a = await load('1.yaml', 'A'), b = await load('2.yaml', 'B');
  assert.deepEqual([a.ok, a.nodes[0].name, b.nodes[0].name], [true, 'A', 'B'], JSON.stringify(a));
  assert.equal((await save(a.id)).json().ok, true);
  const first = await saved();
  assert.deepEqual([first.host, first.version], ['1.yaml', a.version], 'not what the other window loaded');
  assert.equal((await save(b.id)).json().ok, true);
  f.calls.length = 0;
  const conflict = await save(first.id);
  assert.equal(conflict.status, 400);
  assert.match(conflict.text, /另一个窗口/);
  assert.equal((await save()).status, 400);
  assert.equal((await f.request('/api/subscription', { id: first.id })).status, 400);
  assert.deepEqual(f.calls, [], 'the network was not touched');

  // New nodes from the same source: the page gets them and may still save.
  fs.writeFileSync(verge, nodes('old'));
  await save((await f.request('/api/subscription', { verge: true })).json().id);
  const before = await saved();
  fs.writeFileSync(verge, nodes('new'));
  const update = (await f.request('/api/subscription-update', {})).json();
  const after = await saved();
  assert.deepEqual([update.ok, update.nodes[0].name, update.version], [true, 'new', after.version]);
  assert.deepEqual([after.id === before.id, after.version === before.version], [true, false]);
  assert.equal((await save(before.id)).json().ok, true);
});

test('status trusts the kernel lease and does not boot a stopped distribution', async t => {
  const f = await fixture(t);
  assert.equal((await f.request('/api/status')).json().protected, true);
  const expired = await fixture(t, { guardStatus: async () => ({ ...ok, out: '{"open":true,"monitor_alive":true,"kernel_lease":"set {}"}' }) });
  assert.equal((await expired.request('/api/status')).json().protected, false);
  const stopped = await fixture(t, { distro: async () => 'stopped', guardStatus: () => assert.fail('booted') });
  assert.equal((await stopped.request('/api/status')).status, 200);
});

test('requests need the token and the exact host and origin', async t => {
  const f = await fixture(t);
  assert.equal((await f.request('/api/config', null, { 'X-Panel-Token': 'x' })).status, 401);
  assert.equal((await f.request('/api/config', null, { Host: 'evil.test' })).status, 403);
  assert.equal((await f.request('/api/close', {}, { Origin: 'http://evil.test' })).status, 403);
  assert.equal((await f.request('/../runtime/proxy/exit.json')).status, 404);
  assert.deepEqual(f.calls, []);
});

const generate = dir => {
  const r = spawnSync(process.execPath, [path.join(dir, '../prepare-proxy.cjs'), '192.0.2.1', '192.0.2.2', 'NIC'], { encoding: 'utf8' });
  assert.equal(r.status, 0, r.stderr);
  return JSON.parse(fs.readFileSync(path.join(dir, 'config.yaml')));
};

test('an HTTP exit without a login can be reached directly', async t => {
  const f = await fixture(t);
  const r = await f.request('/api/apply', { nodes: [], exit: { type: 'http', server: '203.0.113.5', port: 8080, username: '', password: '' }, egressIp: '' });
  assert.equal(r.json().ok, true, r.text);
  const config = generate(f.dir);
  assert.equal(config['proxy-groups'], undefined);
  assert.deepEqual(config.proxies, [{ type: 'http', server: '203.0.113.5', port: 8080, name: 'Pinned exit' }]);
  assert.deepEqual(config.rules, ['MATCH,Pinned exit']);
});

test('upstreams are chained in order and the exit goes through them', async t => {
  const f = await fixture(t);
  await f.request('/api/apply', input());
  const config = generate(f.dir);
  assert.deepEqual(config['proxy-groups'][0].proxies, ['A', 'B']);
  assert.equal(config.proxies.at(-1)['dialer-proxy'], 'Upstream fallback');
  assert.equal(config.proxies.at(-1).udp, false);
});

test('a failed verification names the address that sites saw', async t => {
  const guard = ip => ({ start: async () => ({ code: 1, out: '', err: '' }), guardStatus: async () => ({ ...ok, out: JSON.stringify({ open: false, probes: [{ ip }, { ip }] }) }) });
  const wrong = await fixture(t, guard('9.9.9.9'));
  assert.match((await wrong.request('/api/start', {})).text, /9\.9\.9\.9/);
  const silent = await fixture(t, guard(null));
  assert.match((await silent.request('/api/start', {})).text, /没有响应/);
});

const settled = async f => { for (;;) { const { job } = (await f.request('/api/status')).json(); if (!job.running) return job; await new Promise(r => setTimeout(r, 10)); } };

test('installation saves the proxy, follows the script and verifies the exit', async t => {
  let distro = 'missing', seen;
  const f = await fixture(t, {
    distro: async () => distro,
    setup: async (root, args, onText) => {
      seen = args;
      onText('== 下载 Ubuntu\r\n#####   12.5%\r'); onText('\r##### 100.0%\r\n\n== 安装'); onText(' Linux 环境\nGet:1 package\n');
      distro = 'running';
      return ok;
    },
  });
  const r = await f.request('/api/install', { mode: 'install', components: ['core', 'gui'], proxy: input() });
  assert.equal(r.status, 200, r.text);
  const job = await settled(f);
  assert.equal(job.ok, true, JSON.stringify(job));
  assert.deepEqual(job.steps.map(s => s.name), ['保存代理设置', '下载 Ubuntu', '安装 Linux 环境', '确认固定 IP']);
  assert.deepEqual(seen, ['-Components', 'core,gui', '-ExpectedIp', '8.8.8.8']);
  assert.equal(f.json('exit.json').server, '203.0.113.1');
  assert.ok(job.log.includes('Get:1 package') && !job.log.some(l => l.includes('%')));
  assert.doesNotMatch(JSON.stringify(job), /secret/);
});

test('Xfce checks live files even after a successful install and never starts a stopped guest', async t => {
  let distro = 'running', probes = 0;
  const hash = require('node:crypto').createHash('sha256').update('launcher').digest('hex');
  let report = 'ready connected\n' + hash;
  const f = await fixture(t, {
    distro: async () => distro, guestState: async () => ({ ...ok, out: 'complete\n["core","desktop"]' }),
    setup: async () => ok, xfce: async () => { probes++; return { ...ok, out: report }; }
  });
  const root = path.resolve(f.dir, '../..');
  fs.mkdirSync(path.join(root, 'outputs'));
  fs.writeFileSync(path.join(root, 'outputs/Clipboard-Bridge.cs'), 'CLAUDE_CLIPBOARD_MODE=attach-v1');
  fs.writeFileSync(path.join(root, 'work/linux/claude-trial-desktop'), 'launcher');
  fs.writeFileSync(path.join(root, 'work/rebuild/guest/files.json'), JSON.stringify([
    { path: '/usr/local/bin/claude-trial-desktop', source: 'claude-trial-desktop' }
  ]));
  await f.request('/api/install', { mode: 'update' }); await settled(f);
  const env = async () => (await f.request('/api/environment')).json();
  assert.equal((await env()).guestOutdated, false);
  assert.deepEqual((await env()).xfce, { windows: true, matches: true, session: 'ready', clipboard: 'connected' });
  report = 'legacy\nmissing';
  assert.equal((await env()).guestOutdated, true);
  report = 'invalid response';
  assert.equal((await f.request('/api/xfce')).json().session, 'unknown');
  distro = 'stopped';
  const previous = probes;
  assert.equal((await f.request('/api/xfce')).json().session, 'stopped');
  assert.equal(probes, previous);
});

test('only Xfce accepts a bounded numeric monitor hint', async t => {
  const points = [];
  const f = await fixture(t, { open: (_, name, hold, point) => points.push(point) });
  for (const center of [[2750,-50], [1.5,2], ['3',4], [0,100000], null])
    await f.request('/api/open', { name: 'trial', center });
  await f.request('/api/open', { name: 'browser', center: [1,2] });
  assert.deepEqual(points, ['2750,-50', null, null, null, null, null]);
});

test('a failed application does not ask for the Linux update again', async t => {
  let last = '== 更新 Linux 环境\n';
  const f = await fixture(t, { setup: async (root, args, onText) => { onText(last); return { code: 1, out: '', err: '' }; } });
  const outdated = async () => { await f.request('/api/install', { mode: 'update' }); await settled(f); return (await f.request('/api/environment')).json().guestOutdated; };
  assert.equal(await outdated(), true, 'the Linux files were not replaced');
  last += '== 核验固定 IP\n== 安装应用\n没有装上：Firefox\n';
  assert.equal(await outdated(), false);
});

test('settings of another folder are offered, taken over and used at once', async t => {
  const f = await fixture(t, { setup: async (root, args) => { f.calls.push(args.join()); return ok; },
    checks: async () => ({ ...ok, out: '[{"Name":"旧版设置","Ok":false,"Detail":"D:\\\\old","Later":true},{"Name":"旧版文件夹","Ok":false,"Detail":"D:\\\\old","Later":true}]' }) });
  assert.equal((await f.request('/api/environment')).json().oldCopy, 'D:\\old');
  assert.equal((await f.request('/api/adopt', {})).json().ok, true);
  assert.deepEqual(f.calls, ['protect', '-Adopt', 'start']);
});

test('an old copy is removed on its own, and Linux only when asked', async t => {
  let out = '[{"Name":"旧版文件夹","Ok":false,"Detail":"D:\\\\old","Later":true}]';
  const f = await fixture(t, { checks: async () => ({ ...ok, out }), setup: async (root, args) => { f.calls.push(args.join()); return ok; } });
  const noted = path.join(f.dir, '../old-folders.json');
  const e = (await f.request('/api/environment')).json();
  assert.deepEqual([e.oldFolders, e.oldCopy, e.configured], [['D:\\old'], null, false]);
  assert.deepEqual(JSON.parse(fs.readFileSync(noted)), ['D:\\old'], 'kept, because the traces of it disappear later');
  out = 'failed';
  await f.request('/api/environment');
  assert.ok(fs.existsSync(noted), 'a failed check forgets nothing');
  out = '[]';
  await f.request('/api/environment');
  assert.ok(!fs.existsSync(noted));

  const good = { confirm: true, folder: ' "D:\\old one\\" ', linux: false };
  for (const change of [{ confirm: false }, { linux: undefined }, { linux: true }, { folder: '' }, { folder: 'old' }, { folder: '-Uninstall' }, { folder: 'D:\\' }, { folder: 5 }])
    assert.equal((await f.request('/api/remove-old', { ...good, ...change })).status, 400, JSON.stringify(change));
  assert.deepEqual(f.calls, []);
  await f.request('/api/remove-old', good); await settled(f);
  await f.request('/api/remove-old', { ...good, linux: true, backup: true }); await settled(f);
  await f.request('/api/remove-old', { ...good, linux: true, backup: false }); await settled(f);
  fs.writeFileSync(path.join(f.dir, 'exit.json'), '{}');
  await f.request('/api/remove-old', good); await settled(f);
  await f.request('/api/remove-old', { ...good, linux: true, backup: true }); await settled(f);
  const only = '-RemoveOld,D:\\old one', all = `${only},-Uninstall`;
  assert.deepEqual(f.calls, [only, all, `${all},-NoBackup`, only, 'start', all], 'nothing starts after Linux is gone');
});

test('uninstalling needs a confirmation and an explicit choice about the backup', async t => {
  const f = await fixture(t, { setup: async (root, args) => { f.calls.push(args.join()); return ok; } });
  for (const bad of [{}, { confirm: true }, { backup: true }, { confirm: 'yes', backup: true }]) assert.equal((await f.request('/api/uninstall', bad)).status, 400);
  assert.deepEqual(f.calls, []);
  for (const backup of [true, false]) {
    await f.request('/api/uninstall', { confirm: true, backup });
    assert.match((await settled(f)).steps.at(-1).detail, /再删除这个文件夹/);
  }
  assert.deepEqual(f.calls, ['-Uninstall', '-Uninstall,-NoBackup']);
});

test('windows whose result has to be read stay open', async t => {
  const seen = [];
  const f = await fixture(t, { open: (root, name, hold) => seen.push([name, hold]) });
  for (const name of ['code', 'import-files', 'paste', 'export', 'diagnose']) await f.request('/api/open', { name });
  assert.deepEqual(seen, [['code', false], ['import-files', true], ['paste', true], ['export', true], ['diagnose', true]]);
});

test('applications are updated from the page, one operation at a time', async t => {
  let release;
  const f = await fixture(t, { updateApps: (root, onText) => new Promise(r => { onText('== 下载并安装更新\nGet:1 x\n'); release = () => r(ok); }) });
  const job = (await f.request('/api/update-apps', {})).json();
  assert.deepEqual(job.steps.map(s => s.name), ['启动并核验固定 IP', '下载并安装更新']);
  assert.equal((await f.request('/api/apps', {})).status, 409);
  release();
  assert.deepEqual((await settled(f)).steps.map(s => s.state), ['done', 'done']);
});

test('errors of Windows PowerShell are shown without the place in the script', async t => {
  const err = '端口 17897 被占用。\r\n所在位置 C:\\x y\\a.ps1:33 字符: 42\r\n+ ... throw\r\n+     ~~~\r\n    + CategoryInfo          : x\r\n    + FullyQualifiedErrorId : y';
  const f = await fixture(t, { start: async () => ({ code: 1, out: '', err }) });
  assert.equal((await f.request('/api/start', {})).json().steps[0].detail, '端口 17897 被占用。');
});

test('a failing script marks its step and shows the last lines', async t => {
  const f = await fixture(t, { setup: async (root, args, onText) => { onText('== 更新 Linux 环境\nsomething broke\n'); return { code: 1, out: '', err: '' }; } });
  await f.request('/api/install', { mode: 'update' });
  const job = await settled(f);
  assert.equal(job.ok, false);
  assert.deepEqual(job.steps.map(s => [s.name, s.state]), [['更新 Linux 环境', 'failed']]);
  assert.match(job.steps[0].detail, /something broke/);
  assert.deepEqual(f.jobs.map(j => [j.title, j.ok, j.log.at(-1)]), [['更新', false, 'something broke']]);
});

test('the last operations are kept for the diagnostic report', t => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'jobs-'));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const { saveJob } = require('../../panel/system.cjs');
  saveJob(root, { title: 'no runtime folder', ok: true, steps: [] });
  fs.mkdirSync(path.join(root, 'runtime'));
  for (let i = 0; i < 7; i++) saveJob(root, { title: `job ${i}`, ok: i !== 6, steps: [{ name: 's', state: 'failed', detail: 'd' }], log: ['a', 'b'] });
  const jobs = JSON.parse(fs.readFileSync(path.join(root, 'runtime/panel-jobs.json')));
  assert.deepEqual(jobs.map(j => j.title), ['job 2', 'job 3', 'job 4', 'job 5', 'job 6']);
  assert.deepEqual(jobs.map(j => j.log.length), [0, 0, 0, 0, 2]);
  assert.match(jobs[4].at, /^\d{4}-\d\d-\d\d \d\d:\d\d:\d\d$/);
});

test('destructive and malformed installation requests are refused', async t => {
  const f = await fixture(t, { setup: () => assert.fail('started') });
  const good = { mode: 'reinstall', components: [], proxy: input(), confirm: true };
  for (const change of [{ confirm: false }, { confirm: undefined }, { components: ['core; rm'] }, { mode: 'install' }, { mode: 'x' }, { proxy: { ...input(), egressIp: '' } }])
    assert.equal((await f.request('/api/install', { ...good, ...change })).status, 400, JSON.stringify(change));
  assert.equal((await f.request('/api/open', { name: 'calc' })).status, 400);
  assert.equal((await f.request('/api/repair', { what: 'x' })).status, 400);
});

test('an installation that stopped half-way continues with the address of the page', async t => {
  const seen = [];
  const f = await fixture(t, { guestState: async () => ({ ...ok, out: 'unfinished' }), setup: async (root, args) => { seen.push(args); return ok; } });
  // Left behind by an earlier installation; the distribution knows better.
  fs.writeFileSync(path.join(f.dir, '../components.json'), '["core","gui"]');
  assert.deepEqual((await f.request('/api/environment')).json().unfinished, []);
  const refused = await f.request('/api/install', { mode: 'update', components: ['core'] });
  assert.equal(refused.status, 400);
  assert.match(refused.text, /继续安装/);
  for (const mode of ['update', 'install']) {
    await f.request('/api/install', { mode, components: ['core', 'gui'], proxy: input() });
    const job = await settled(f);
    assert.deepEqual([job.title, job.ok, job.steps[0].name], ['继续安装', true, '保存代理设置'], JSON.stringify(job));
  }
  assert.deepEqual(seen, [1, 2].map(() => ['-Components', 'core,gui', '-ExpectedIp', '8.8.8.8']));
});

test('an update downloads only components that are new', async t => {
  const seen = [];
  let state = 'complete\n["core"]';
  const f = await fixture(t, { distro: async () => 'stopped', guestState: async () => ({ ...ok, out: state }), setup: async (root, args) => { seen.push(args); return ok; } });
  const update = async components => { await f.request('/api/install', { mode: 'update', components }); await settled(f); };
  await update(['core', 'ssh']);
  state = 'complete';  // The first releases kept no list.
  await update(['core']);
  assert.deepEqual(seen, [['-Components', 'ssh'], []]);
});

test('the environment lists components without starting a stopped distribution', async t => {
  const f = await fixture(t, { distro: async () => 'stopped', guestState: () => assert.fail('booted') });
  const record = value => fs.writeFileSync(path.join(f.dir, '../components.json'), value);
  let e = (await f.request('/api/environment')).json();
  assert.deepEqual([e.installed, e.unfinished], [null, null], 'nobody knows yet');
  record('{"unfinished":["core","gui"]}');
  e = (await f.request('/api/environment')).json();
  assert.deepEqual([e.installed, e.unfinished, e.guestOutdated], [null, ['core', 'gui'], false]);
  record('["core","gui"]');
  e = (await f.request('/api/environment')).json();
  assert.deepEqual([e.installed, e.unfinished], [['core', 'gui'], null]);
  assert.equal(e.components[0].name, 'core');
  assert.equal(e.checks[0].ok, true);
});

test('subscription links are parsed like Clash imports', () => {
  const { parseLink } = require('../../runtime/subscription.cjs');
  assert.equal(parseLink(' https://a.example/s?token=1&x=2 '), 'https://a.example/s?token=1&x=2');
  assert.equal(parseLink('clash://install-config?url=https%3A%2F%2Fa.example%2Fs%3Ftoken%3D1&name=n'), 'https://a.example/s?token=1');
  for (const bad of ['', 'abc', 'file:///etc/passwd', 'ftp://a.example']) assert.throws(() => parseLink(bad), /订阅链接不正确/);
});

test('a saved subscription feeds the fixed exit and hides its token', async t => {
  const f = await fixture(t);
  const config = require('../../panel/config.cjs');
  const root = path.join(f.dir, '../..');
  const pending = { url: 'https://airport.example/s?token=TOKEN', content: Buffer.from('proxies: []'), nodes: [{ name: '🇭🇰 HK (1) `x`' }, { name: 'Static' }] };
  const { exit } = input();
  const save = (value, p = pending) => config.stage(root, { nodes: [], egressIp: '', ...value }, true, p);
  fs.writeFileSync(path.join(f.dir, 'upstreams.json'), '[]');

  save({ subscription: { node: '' }, exit });
  let c = generate(f.dir);
  assert.equal(c['proxy-groups'][0].type, 'url-test');
  assert.deepEqual(c['proxy-groups'][0].use, ['subscription']);
  assert.equal(c.proxies[0]['dialer-proxy'], c['proxy-groups'][0].name);
  assert.deepEqual(c.rules, ['MATCH,Pinned exit']);
  assert.ok(!c.dns['proxy-server-nameserver'].some(s => s.includes('#')), 'node names resolve before the exit works');
  assert.ok(c.dns.nameserver.every(s => s.endsWith('#Pinned exit')), 'everything else resolves behind the exit');
  assert.equal(fs.existsSync(path.join(f.dir, 'upstreams.json')), false);
  const view = await f.request('/api/config');
  assert.doesNotMatch(view.text, /TOKEN/);
  assert.equal(view.json().subscription.host, 'airport.example');

  // Later changes reuse the stored nodes without loading the link again.
  save({ subscription: { node: '🇭🇰 HK (1) `x`' }, exit: { ...exit, password: '' } }, null);
  c = generate(f.dir);
  assert.equal(c['proxy-groups'][0].filter, '^🇭🇰 HK \\(1\\) .x.$');

  save({ subscription: { node: '' }, exit: { type: 'subscription', node: 'Static' } });
  c = generate(f.dir);
  assert.deepEqual(c.proxies, []);
  assert.deepEqual([c['proxy-groups'][0].name, c['proxy-groups'][0].filter], ['Pinned exit', '^Static$']);

  assert.throws(() => save({ subscription: { node: 'missing' }, exit }), /不在订阅里/);
  assert.throws(() => save({ subscription: null, exit: { type: 'subscription', node: 'Static' } }), /需要先读取订阅/);
  save({ subscription: null, exit });
  assert.ok(!fs.readdirSync(f.dir).some(n => n.startsWith('subscription')), 'removing it deletes the cached nodes');
});

test('policy groups keep their order and chains and never leave directly', async t => {
  const f = await fixture(t);
  const config = require('../../panel/config.cjs');
  const groups = require('../../runtime/clash-groups.cjs');
  const content = Buffer.from(`
proxies:
  - {name: JP, type: ss}
  - {name: HK, type: ss}
  - {name: B, type: vless, dialer-proxy: Entry}
  - {name: A, type: vless, dialer-proxy: JP}
  - {name: 剩余流量, type: ss}
  - {name: Out, type: direct}
proxy-groups:
  - {name: Auto, type: fallback, interval: 60, proxies: [DIRECT, B, Out, A, 剩余流量, missing]}
  - {name: Entry, type: url-test, include-all: true, filter: '(?i)hk\`^JP$'}
  - {name: Only direct, type: select, proxies: [DIRECT, Out]}
  - {name: Nested, type: select, proxies: [Only direct, Auto]}
  - {name: Loop, type: select, proxies: [Loop]}
  - {name: Pinned exit, type: select, proxies: [A]}
`);
  const parsed = groups.parse(content);
  assert.deepEqual([...parsed.groups].map(([n, g]) => [n, g.members]), [['Auto', ['B', 'A']], ['Entry', ['HK', 'JP']], ['Nested', ['Auto']]]);
  const pending = { path: 'C:\\x\\clash-verge.yaml', content, nodes: [{ name: 'A' }], groups: [{ name: 'Nested' }] };
  config.stage(path.join(f.dir, '../..'), { nodes: [], egressIp: '', subscription: { node: '' }, exit: { type: 'subscription', node: 'Nested' } }, true, pending);
  const made = generate(f.dir)['proxy-groups'];
  assert.deepEqual(made[0], { name: 'Pinned exit', type: 'select', proxies: ['Nested'] });
  assert.deepEqual(made.map(g => g.name).sort(), ['Auto', 'Entry', 'JP', 'Nested', 'Pinned exit']);
  assert.equal(made.find(g => g.name === 'Auto').filter, '^B$`^A$');
  assert.doesNotMatch(JSON.stringify(made), /DIRECT|"Out"/);
  const view = (await f.request('/api/config')).json();
  assert.deepEqual([view.subscription.host, view.subscription.refreshable, view.exit.node], ['Clash Verge 当前配置', true, 'Nested']);
  for (const other of ['', 'dm1lc3M6Ly9hYmM=', 'a: [']) assert.equal(groups.parse(Buffer.from(other)).groups.size, 0);
});

test('automatic upstream selection restores only the inline relays used by chained nodes', async t => {
  const f = await fixture(t);
  const content = Buffer.from(`
proxies:
  - {name: VPS, type: vless, dialer-proxy: Entry}
proxy-providers:
  subscription:
    type: inline
    payload:
      - {name: JP 1, type: ss}
      - {name: JP 2, type: ss}
      - {name: JP 3, type: direct}
      - {name: JP 4, type: vmess}
      - {name: HK, type: ss}
      - {name: JP 剩余流量, type: ss}
  External: {type: http, url: https://invalid.example/, payload: [{name: JP 5, type: ss}]}
  Unused: {type: inline, payload: [{name: Other, type: ss}]}
proxy-groups:
  - {name: Entry, type: select, use: [subscription, External], filter: '(?i)^jp', exclude-filter: '2$', exclude-type: vmess}
  - {name: Empty, type: select, use: [subscription], filter: '^JP 3$'}
  - {name: OtherGroup, type: select, use: [Unused]}
`);
  const parsed = require('../../runtime/clash-groups.cjs').parse(content);
  assert.deepEqual([...parsed.nodes.keys()], ['VPS']);
  assert.deepEqual([...parsed.groups.keys()], ['Entry', 'OtherGroup']);
  const pending = { name: 'chain.yaml', content, nodes: [{ name: 'VPS' }], groups: [] };
  require('../../panel/config.cjs').stage(path.join(f.dir, '../..'),
    { ...input(), nodes: [], subscription: { node: '' } }, true, pending);
  const config = generate(f.dir);
  const [auto, entry] = config['proxy-groups'];
  assert.deepEqual(auto.use, ['subscription']);
  assert.equal(entry.name, 'Entry');
  assert.equal(config['proxy-providers'].subscription.type, 'file');
  assert.equal(Object.keys(config['proxy-providers']).length, 2);
  assert.deepEqual(config['proxy-providers'][entry.use[0]], { type: 'inline', payload: [{ name: 'JP 1', type: 'ss' }] });
  assert.deepEqual(config.rules, ['MATCH,Pinned exit']);
});

test('a new version is offered, installed and followed by the Linux files', async t => {
  const [old, next] = ['a'.repeat(40), 'b'.repeat(40)];
  let checks = 0;
  const f = await fixture(t, { version: `${old} 2026-12-01\n`, latestVersion: async () => { checks++; return { ...ok, out: `${next} 2026-12-25` }; },
    updateProject: async (root, sha) => { f.calls.push('replace ' + sha); return ok; }, setup: async () => ok });
  const state = (await f.request('/api/update')).json();
  assert.deepEqual([state.available, state.version.date, state.latest.date], [true, '2026-12-01', '2026-12-25']);
  await f.request('/api/update');
  assert.equal(checks, 1, 'GitHub is not asked on every page load');
  assert.equal((await f.request('/api/update-project', {})).json().ok, true);
  await new Promise(r => setTimeout(r, 600));
  assert.deepEqual(f.calls, ['replace ' + next, 'restart']);
  assert.equal((await f.request('/api/status')).json().version, old, 'the page compares this to notice the new process');

  assert.equal((await f.request('/api/environment')).json().guestOutdated, true);
  await f.request('/api/install', { mode: 'update' });
  await settled(f);
  assert.equal((await f.request('/api/environment')).json().guestOutdated, false);
  fs.writeFileSync(path.join(f.dir, '../../work/linux/x'), 'changed');
  assert.equal((await f.request('/api/environment')).json().guestOutdated, true);
});

test('updates are refused when there is nothing to do or it is unsafe', async t => {
  const sha = 'a'.repeat(40);
  const same = await fixture(t, { version: `${sha} 2026-12-01`, latestVersion: async () => ({ ...ok, out: `${sha} 2026-12-01` }), updateProject: () => assert.fail('replaced') });
  assert.match((await same.request('/api/update-project', {})).text, /已经是最新/);
  const offline = await fixture(t, { latestVersion: async () => ({ code: 1, out: '', err: 'x' }) });
  assert.match((await offline.request('/api/update')).json().error, /GitHub/);
  const clone = await fixture(t, { version: '$Format:%H %cs$', latestVersion: async () => ({ ...ok, out: `${sha} 2026-12-01` }) });
  fs.mkdirSync(path.join(clone.dir, '../../.git'));
  assert.match((await clone.request('/api/update-project', {})).text, /git pull/);
});

test('the download proxy uses the system proxy, then the node, and spares the fixed exit', async t => {
  const f = await fixture(t);
  const root = path.join(f.dir, '../..');
  fs.mkdirSync(path.join(root, 'outputs'));
  fs.copyFileSync(path.join(project, 'outputs/Download-Proxy.cjs'), path.join(root, 'outputs/Download-Proxy.cjs'));
  const make = (...more) => {
    const r = spawnSync(process.execPath, [path.join(root, 'outputs/Download-Proxy.cjs'), '192.0.2.1', '17897', '192.0.2.2', 'http://archive.ubuntu.com/ubuntu/', ...more], { encoding: 'utf8' });
    return { ...r, config: r.status === 0 && f.json('download.yaml') };
  };
  const last = c => c['proxy-groups'].at(-1).proxies;
  assert.equal(make().status, 1, 'nothing to use');
  assert.deepEqual(fs.readdirSync(f.dir), []);

  let { config } = make('http://127.0.0.1:7890');
  assert.deepEqual(config.proxies, [{ name: 'Windows system proxy', type: 'http', server: '127.0.0.1', port: 7890 }]);
  assert.deepEqual([config['bind-address'], config['lan-allowed-ips']], ['192.0.2.1', ['192.0.2.2/32']]);

  await f.request('/api/apply', input());
  const r = make('http://127.0.0.1:7890');
  assert.deepEqual(last(r.config), ['Windows system proxy', 'Upstream fallback']);
  assert.doesNotMatch(JSON.stringify(r.config), /exit-secret/);
  assert.doesNotMatch(r.stdout + r.stderr, /secret|198\.51/);
  assert.ok(!fs.existsSync(path.join(f.dir, 'config.yaml')), 'the files of the dedicated proxy stay as they are');

  await f.request('/api/apply', { ...input(), nodes: [] });
  ({ config } = make());
  assert.deepEqual([last(config), config.proxies.length], [['Pinned exit'], 1]);
});

test('the list of program files is complete', () => {
  // Removing an old copy deletes only what is listed.
  const { stdout } = spawnSync('git', ['ls-files'], { cwd: project, encoding: 'utf8' });
  const listed = fs.readFileSync(path.join(project, 'outputs/program-files.list'), 'utf8').split('\n');
  assert.deepEqual(stdout.trim().split('\n').filter(f => !listed.includes(f)), []);
});

test('the page knows whether the panel has its own window', async t => {
  const f = await fixture(t);
  assert.equal((await f.request('/api/status')).json().window, false);
});

test('removing an old copy requires a choice when multiple folders exist', () => {
  const html = fs.readFileSync(path.join(project, 'panel/index.html'), 'utf8');
  const controls = {};
  const $ = id => controls[id] ??= { replaceChildren() {}, showModal() {} };
  const env = { oldFolders: ['D:/one', 'D:/two'] };
  const source = html.slice(html.indexOf("$('drop').onclick ="), html.indexOf("$('dropNo').onclick ="));
  require('node:vm').runInNewContext(source, { $, env, Option: class {} });
  $('drop').onclick();
  assert.equal($('dropFolder').value, '');
  assert.equal($('dropYes').disabled, true);
  $('dropFolder').value = env.oldFolders[1];
  $('dropFolder').oninput();
  assert.equal($('dropYes').disabled, false);
  $('dropLinux').checked = true;
  $('dropLinux').onchange();
  assert.equal($('dropYes').disabled, true);
  env.oldFolders.pop();
  $('drop').onclick();
  assert.equal($('dropFolder').value, env.oldFolders[0]);
});
