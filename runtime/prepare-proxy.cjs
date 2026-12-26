const fs = require('node:fs');
const path = require('node:path');
const net = require('node:net');
const checkOnly = process.argv[2] === '--check-inputs';
const privateDir = checkOnly ? process.argv[3] : path.join(__dirname, 'proxy');

// Never forward parser excerpts from files containing passwords to launcher logs.
function readPrivate(file) {
  try {
    return JSON.parse(fs.readFileSync(path.join(privateDir, file), 'utf8').replace(/^\uFEFF/, ''));
  } catch {
    throw new Error('Cannot read or parse private input: ' + file);
  }
}

function publish(file, data) {
  const dest = path.join(privateDir, file);
  const tmp = dest + '.' + require('node:crypto').randomUUID() + '.tmp';
  try {
    fs.writeFileSync(tmp, data, { flag: 'wx', mode: 0o600 });
    fs.renameSync(tmp, dest);
  } finally {
    fs.rmSync(tmp, { force: true });
  }
}

async function main() {
  const [gateway, sourceIp, physicalInterface, print] = process.argv.slice(2);
  if (!checkOnly && (!net.isIPv4(gateway) || !net.isIPv4(sourceIp) || !physicalInterface))
    throw new Error('Expected gateway IPv4, WSL source IPv4 and physical interface.');
  const sources = ['subscription.json', 'upstreams.json', 'node.json'].filter(f => fs.existsSync(path.join(privateDir, f)));
  if (sources.length !== 1) throw new Error('Expected exactly one upstream configuration.');
  const multi = sources[0] !== 'node.json';
  const subscription = sources[0] === 'subscription.json' ? readPrivate('subscription.json') : null;
  if (subscription && (!/^subscription-[0-9a-f]{16}\.yaml$/.test(subscription.file) || !fs.existsSync(path.join(privateDir, subscription.file)) ||
      typeof (subscription.node ?? '') !== 'string'))
    throw new Error('Invalid subscription; offline.');
  const proxies = subscription ? [] : multi ? readPrivate('upstreams.json') : [readPrivate('node.json')];
  const targetName = 'Pinned exit';
  const fallback = 'Upstream fallback';
  const reserved = new Set([targetName, fallback, 'DIRECT', 'REJECT', 'GLOBAL', 'PASS']);
  // An empty upstreams.json is an explicit choice to reach the exit directly.
  if (!Array.isArray(proxies) || (!multi && !proxies.length) || proxies.some(p =>
      !p || typeof p.name !== 'string' || !p.name.trim() || reserved.has(p.name) ||
      !['socks5', 'http', 'vless', 'vmess', 'trojan', 'hysteria2', 'ss'].includes(p.type) ||
      !net.isIPv4(p.server) || !Number.isInteger(p.port) || p.port < 1 || p.port > 65535 ||
      p['skip-cert-verify'] || p['dialer-proxy']))
    throw new Error('Invalid upstream configuration; offline.');
  const names = proxies.map(p => p.name);
  if (new Set(names).size !== names.length) throw new Error('Duplicate upstream names.');
  // Named groups, single nodes and chained nodes of the subscription, rebuilt for mihomo.
  const clash = subscription && require('./clash-groups.cjs');
  const parsed = subscription && clash.parse(fs.readFileSync(path.join(privateDir, subscription.file)));
  const chosen = (name, wanted) => parsed.groups.has(wanted) || parsed.nodes.has(wanted)
    ? { name, type: 'select', proxies: [wanted] }
    : { name, type: 'select', use: ['subscription'], filter: clash.only(wanted) };
  const probe = { url: 'https://www.gstatic.com/generate_204', 'expected-status': '204', interval: 300, timeout: 5000 };
  const node = subscription ? (subscription.node ? chosen(fallback, subscription.node)
    : { name: fallback, use: ['subscription'], type: 'url-test', 'exclude-filter': `(?i)${clash.NOTICE}`, 'exclude-type': clash.LOCAL_TYPES.join('|'), tolerance: 150, 'max-failed-times': 2, lazy: false, ...probe })
    : !proxies.length ? null : multi ? { name: fallback, type: 'fallback', proxies: names,
    url: 'https://www.google.com/generate_204', 'expected-status': '204',
    interval: 180, timeout: 8500, lazy: true } : proxies[0];
  if (fs.existsSync(path.join(privateDir, 'alternate-exit.json')))
    throw new Error('Ambiguous exit configuration; offline.');
  const exit = readPrivate('exit.json');
  // One node of the subscription can be the fixed exit itself. The guard still pins its address.
  const exitNode = exit?.type === 'subscription' ? exit.node : null;
  if (exitNode !== null && (!subscription || typeof exitNode !== 'string' || !exitNode))
    throw new Error('Invalid exit configuration; refusing to use the approved exit.');
  const pinnedExit = exitNode ? null : fs.readFileSync(path.join(privateDir, 'approved-exit.pin'), 'utf8').trim();
  if (!exitNode && !net.isIPv4(pinnedExit)) throw new Error('Invalid approved exit server pin.');
  const login = [exit?.username, exit?.password];
  if (!exitNode && (!exit || !['socks5', 'http'].includes(exit.type) || exit.server !== pinnedExit ||
      !Number.isInteger(exit.port) || exit.port < 1 || exit.port > 65535 ||
      !(login.every(v => v === undefined) || login.every(v => typeof v === 'string' && v)) ||
      exit['skip-cert-verify'] ||
      exit['dialer-proxy'] !== undefined || exit.udp))
    throw new Error('Invalid exit configuration; refusing to use the approved exit.');
  if (checkOnly) return;
  // Automatic selection can use every node, so every chain must be complete.
  const { groups: helpers, providers } = !subscription ? { groups: [] } : clash.rebuild(parsed, exitNode ? [exitNode] : subscription.node ? [subscription.node]
    : [...new Set([...parsed.nodes.values()].filter(Boolean))]);
  if (!exitNode) proxies.push({...exit, name: targetName, ...(node ? { 'dialer-proxy': node.name } : {})});
  const config = {
    port: 17897,
    'allow-lan': true,
    'bind-address': gateway,
    'lan-allowed-ips': [`${sourceIp}/32`],
    'lan-disallowed-ips': [],
    mode: 'rule',
    ipv6: false,
    'log-level': 'warning',
    'find-process-mode': 'off',
    'interface-name': physicalInterface,
    'geo-auto-update': false,
    'external-controller': '',
    tun: { enable: false },
    dns: {
      enable: true,
      ipv6: false,
      'enhanced-mode': 'redir-host',
      'respect-rules': true,
      'default-nameserver': [`https://1.1.1.1/dns-query#${targetName}`],
      nameserver: [`https://1.1.1.1/dns-query#${targetName}`],
      // Nodes are often host names. They are needed before any proxy works, so only these
      // names are resolved directly. Everything else is resolved behind the exit.
      'proxy-server-nameserver': subscription ? ['https://223.5.5.5/dns-query', 'https://1.12.12.12/dns-query', 'https://1.1.1.1/dns-query']
        : [`https://1.1.1.1/dns-query#${targetName}`],
    },
    proxies,
    ...(subscription ? { 'proxy-providers': { subscription: { type: 'file', path: './' + subscription.file, 'health-check': { enable: true, lazy: false, ...probe } }, ...providers } } : {}),
    ...(exitNode ? { 'proxy-groups': [chosen(targetName, exitNode), ...helpers] }
      : multi && node ? { 'proxy-groups': [node, ...helpers] } : {}),
    rules: [`MATCH,${targetName}`],
  };
  // For Download-Proxy.cjs, which must not replace the files of a running proxy.
  if (print === '--print') return void process.stdout.write(JSON.stringify(config));
  publish('config.yaml', JSON.stringify(config, null, 2));
  publish('binding.json', JSON.stringify({gateway, sourceIp, physicalInterface}));
}
main().catch(error => { console.error(error.message); process.exitCode = 1; });
