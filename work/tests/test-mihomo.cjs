// node work/tests/test-mihomo.cjs MIHOMO   (checks routes through policy groups with the real proxy)
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const net = require('node:net');
const os = require('node:os');
const path = require('node:path');
const { spawn, spawnSync } = require('node:child_process');
const project = path.join(__dirname, '../..');
const subscription = require('../../runtime/subscription.cjs');
const exe = path.resolve(process.argv[2]);
const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
const lineReader = socket => { // Exact byte counts; SOCKS replies and payloads can arrive together.
  let data = Buffer.alloc(0), wake = () => {};
  socket.on('data', d => { data = Buffer.concat([data, d]); wake(); });
  return { async take(n) { while (data.length < n) await new Promise(r => { wake = r; }); const out = data.subarray(0, n); data = data.subarray(n); return out; }, rest: () => data };
};

const seen = [];
const sockets = new Set();
// A SOCKS5 node that records who used it for which port.
async function socksNode(name) {
  const server = net.createServer(async client => {
    sockets.add(client.on('error', () => {}));
    const input = lineReader(client);
    const [, methods] = await input.take(2);
    await input.take(methods);
    client.write(Buffer.from([5, 0]));
    const head = await input.take(4);
    const host = head[3] === 1 ? (await input.take(4)).join('.') : (await input.take((await input.take(1))[0])).toString();
    const port = (await input.take(2)).readUInt16BE();
    seen.push(`${name}>${port}`);
    const target = net.connect(port, host).on('error', () => client.destroy());
    sockets.add(target);
    target.on('connect', () => {
      client.write(Buffer.from([5, 0, 0, 1, 0, 0, 0, 0, 0, 0]));
      client.removeAllListeners('data');
      target.write(input.rest());
      client.pipe(target).pipe(client);
    });
  });
  return new Promise(resolve => server.listen(0, '127.0.0.1', () => resolve({ port: server.address().port, server })));
}

async function main() {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'mihomo-test-'));
  const dir = path.join(root, 'runtime/proxy');
  fs.cpSync(path.join(project, 'runtime'), path.join(root, 'runtime'), { recursive: true, filter: f => !f.includes(`runtime${path.sep}proxy`) });
  fs.mkdirSync(dir, { recursive: true });
  const web = http.createServer((q, r) => { r.writeHead(204); r.end(); });
  const site = await new Promise(resolve => web.listen(0, '127.0.0.1', () => resolve(web.address().port)));
  const [jp, vps, exit] = await Promise.all(['jp', 'vps', 'exit'].map(socksNode));
  const url = `http://127.0.0.1:${site}/`;
  // Accepts connections and never answers, like a blocked line.
  const silent = net.createServer(s => sockets.add(s.on('error', () => {})));
  const blocked = await new Promise(resolve => silent.listen(0, '127.0.0.1', () => resolve(silent.address().port)));
  const node = (name, port, extra = '') => `  - {name: "${name}", type: socks5, server: 127.0.0.1, port: ${port}${extra}}`;
  const content = Buffer.from(['proxies:', node('剩余流量：1 GB', 9), node('JP (A05) x0.01', jp.port), node('VPS dead', blocked, ', dialer-proxy: "JP (A05) x0.01"'),
    node('VPS via JP', vps.port, ', dialer-proxy: "JP (A05) x0.01"'), '  - {name: Local, type: direct}',
    node('VPS via provider', vps.port, ', dialer-proxy: Entry'),
    'proxy-providers:', '  Relays:', '    type: inline', '    payload:',
    '    ' + node('Bypass', 9), '    ' + node('Relay', jp.port),
    'proxy-groups:',
    '  - {name: Entry, type: select, use: [Relays], filter: "^Relay$"}',
    '  - {name: RackNerd VPN, type: select, proxies: [DIRECT, RackNerd Auto, VPS via JP]}',
    `  - {name: RackNerd Auto, type: fallback, url: "${url}", interval: 300, timeout: 1500, proxies: [Local, VPS dead, VPS via JP]}`].join('\n'));

  const found = await subscription.readContent(exe, content);
  assert.deepEqual(found.nodes.map(n => n.name), ['JP (A05) x0.01', 'VPS dead', 'VPS via JP', 'VPS via provider']);
  assert.deepEqual(found.groups, [{ name: 'Entry', type: 'select', count: 1 },
    { name: 'RackNerd VPN', type: 'select', count: 2 }, { name: 'RackNerd Auto', type: 'fallback', count: 2 }]);

  const { stage } = require('../../panel/config.cjs');
  const loopback = Object.entries(os.networkInterfaces()).find(([, addrs]) => addrs.some(a => a.address === '127.0.0.1'))[0];
  const through = async (label, value, expected) => {
    stage(root, { nodes: [], egressIp: '', ...value }, true, { name: 'test.yaml', content, ...found });
    const made = spawnSync(process.execPath, [path.join(root, 'runtime/prepare-proxy.cjs'), '127.0.0.1', '127.0.0.1', loopback], { encoding: 'utf8' });
    assert.equal(made.status, 0, made.stderr);
    const child = spawn(exe, ['-d', dir, '-f', path.join(dir, 'config.yaml')], { stdio: ['ignore', 'pipe', 'inherit'] });
    let log = '';
    child.stdout.on('data', d => { log += d; });
    try {
      let status;
      for (let i = 0; i < 20 && status !== 204; i++) {
        await wait(400);
        seen.length = 0;
        status = await new Promise(resolve => http.get({ host: '127.0.0.1', port: 17897, path: url, headers: { Host: `127.0.0.1:${site}` }, agent: false, timeout: 3000 }, r => { r.resume(); resolve(r.statusCode); })
          .on('error', () => resolve(0)).on('timeout', function () { this.destroy(); }));
        await wait(50);
      }
      assert.equal(status, 204, label + '\n' + log);
      for (const hop of expected) assert.ok(seen.includes(hop), `${label}: ${hop} missing in ${seen}`);
      console.log('ok   ' + label);
    } finally { child.kill(); await new Promise(r => child.once('exit', r)); }
  };
  const fixed = { type: 'socks5', server: '127.0.0.1', port: exit.port, username: '', password: '' };
  const vpsChain = [`jp>${vps.port}`, `vps>${site}`];
  await through('a chained node is the exit', { subscription: { node: '' }, exit: { type: 'subscription', node: 'VPS via JP' } }, vpsChain);
  await through('a fallback group skips the dead line', { subscription: { node: '' }, exit: { type: 'subscription', node: 'RackNerd Auto' } }, vpsChain);
  await through('a nested group never leaves directly', { subscription: { node: '' }, exit: { type: 'subscription', node: 'RackNerd VPN' } }, vpsChain);
  await through('a group before a separate fixed exit', { subscription: { node: 'RackNerd Auto' }, exit: fixed }, [`jp>${vps.port}`, `vps>${exit.port}`, `exit>${site}`]);
  await through('an inline provider before a separate fixed exit', { subscription: { node: 'VPS via provider' }, exit: fixed },
    [`jp>${vps.port}`, `vps>${exit.port}`, `exit>${site}`]);
  await through('automatic selection with chained nodes', { subscription: { node: '' }, exit: fixed }, [`exit>${site}`]);
  for (const s of sockets) s.destroy();
  for (const s of [web, silent, jp.server, vps.server, exit.server]) s.close();
  fs.rmSync(root, { recursive: true, force: true });
}
main().then(() => process.exit(0), e => { console.error(e); process.exit(1); });
