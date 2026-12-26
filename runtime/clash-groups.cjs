// Reads the policy groups of a Clash configuration. mihomo loads only the nodes of a
// provider file, so groups and chained nodes ("dialer-proxy") are rebuilt here by name.
const yaml = require('./vendor/js-yaml.min.js');

// Providers list notices such as the remaining traffic as if they were nodes.
const NOTICE = '剩余|流量|到期|过期|套餐|重置|官网|网址|续费|公告|客服|Expire|Traffic|Remaining';
const TYPES = ['select', 'fallback', 'url-test', 'load-balance'];
// These leave from the real address, so they never become part of a route.
const LOCAL_TYPES = ['direct', 'reject', 'rejectdrop', 'reject-drop', 'pass', 'dns', 'compatible'];
const LOCAL_NAMES = ['DIRECT', 'REJECT', 'REJECT-DROP', 'PASS', 'COMPATIBLE', 'GLOBAL'];
const RESERVED = new Set(['Pinned exit', 'Upstream fallback', ...LOCAL_NAMES]);
const PROBE_URL = 'https://www.gstatic.com/generate_204';

const isObject = v => v !== null && typeof v === 'object' && !Array.isArray(v);
const list = v => (Array.isArray(v) ? v : v === undefined || v === null ? [] : [v]);
// An exact name. A backtick would separate two expressions.
const only = name => '^' + name.replace(/[\\^$.*+?()[\]{}|]/g, '\\$&').replace(/`/g, '.') + '$';

// mihomo accepts several expressions separated by backticks, usually starting with (?i).
function patterns(text) {
  return String(text ?? '').split('`').filter(Boolean).map(p => {
    const flags = /^\(\?([is]+)\)/.exec(p);
    return new RegExp(flags ? p.slice(flags[0].length) : p, 'u' + (flags ? [...new Set(flags[1])].join('') : ''));
  });
}

// Keep provider members separate from top-level nodes. A relay must not become
// a candidate for automatic selection just because a group uses it.
// Subscriptions in other formats, such as base64 links, have no groups.
function parse(content) {
  const empty = { nodes: new Map(), groups: new Map() };
  let data;
  try { data = yaml.load(Buffer.from(content).toString('utf8').replace(/^\uFEFF/, ''), { json: true }); } catch { return empty; }
  if (!isObject(data)) return empty;
  const notice = new RegExp(NOTICE, 'i');
  const nodes = new Map();
  const usable = p => isObject(p) && p.name !== undefined && !LOCAL_TYPES.includes(String(p.type).toLowerCase()) &&
    !notice.test(p.name) && !RESERVED.has(String(p.name));
  for (const p of list(data.proxies).filter(usable)) {
    nodes.set(String(p.name), p['dialer-proxy'] ? String(p['dialer-proxy']) : null);
  }
  // Never import provider URLs, file paths, overrides or health checks.
  const inline = new Map();
  for (const [name, provider] of Object.entries(data['proxy-providers'] ?? {})) {
    if (provider?.type === 'inline' && Array.isArray(provider.payload))
      inline.set(name, provider.payload.filter(usable));
  }
  const raw = new Map(list(data['proxy-groups']).filter(g => isObject(g) && g.name !== undefined && TYPES.includes(g.type) &&
    !RESERVED.has(String(g.name)) && !nodes.has(String(g.name))).map(g => [String(g.name), g]));

  const select = (g, entries, name) => {
    if (g.filter) entries = [...new Set(patterns(g.filter).flatMap(r => entries.filter(p => r.test(name(p)))))];
    const excluded = patterns(g['exclude-filter']);
    return entries.filter(p => !excluded.some(r => r.test(name(p))));
  };
  const groups = new Map();
  const visiting = new Set();
  // Depth first, so that a group left without any usable member also leaves its parents.
  const add = name => {
    if (groups.has(name)) return true;
    if (!raw.has(name) || visiting.has(name)) return false;
    visiting.add(name);
    const g = raw.get(name);
    let members = [], payload = [];
    try {
      const all = g['include-all'] || g['include-all-proxies'] ? select(g, [...nodes.keys()], n => n) : [];
      const sources = g['include-all'] || g['include-all-providers'] ? [...inline.keys()] : list(g.use);
      const excluded = String(g['exclude-type'] ?? '').toLowerCase().split('|');
      payload = [...new Set(sources)].flatMap(key => select(g, inline.get(key) ?? [], p => p.name))
        .filter(p => !excluded.includes(String(p.type).toLowerCase()));
      members = [...new Set([...list(g.proxies).map(String), ...all])].filter(m => nodes.has(m) || add(m));
    } catch {} // An unsupported expression.
    visiting.delete(name);
    if (members.length || payload.length) groups.set(name, { type: g.type, members, payload, options: options(g) });
    return groups.has(name);
  };
  for (const name of raw.keys()) add(name);
  // The order of the file, not of the traversal.
  return { nodes, groups: new Map([...raw.keys()].filter(n => groups.has(n)).map(n => [n, groups.get(n)])) };
}

function options(g) {
  if (g.type === 'select') return {};
  const number = (key, low, high, other) => { const n = Number(g[key]); return Number.isInteger(n) && n >= low && n <= high ? n : other; };
  return {
    url: /^https?:\/\/\S+$/.test(g.url) ? g.url : PROBE_URL,
    // While the guard is closed only its two probes use the route. A broken line must be
    // noticed from those, so check often, give up early and check again after two failures.
    interval: Math.min(60, number('interval', 10, 86400, 60)),
    timeout: Math.min(3000, number('timeout', 500, 60000, 3000)),
    'max-failed-times': 2,
    lazy: false,
    ...(g.type === 'url-test' ? { tolerance: number('tolerance', 0, 10000, 50) } : {}),
    ...(g.type === 'load-balance' && ['consistent-hashing', 'round-robin', 'sticky-sessions'].includes(g.strategy) ? { strategy: g.strategy } : {}),
    ...(/^[\d/*-]+$/.test(g['expected-status'] ?? '') ? { 'expected-status': String(g['expected-status']) } : {}),
  };
}

// mihomo groups for everything that the given names reach. A node becomes a group of one with
// its own name: "dialer-proxy" and ordered members can only refer to such names.
function rebuild({ nodes, groups }, names) {
  const result = new Map();
  const providers = {};
  const visit = name => {
    if (result.has(name)) return;
    if (groups.has(name)) {
      const { type, members, payload, options } = groups.get(name);
      const plain = !payload.length && members.every(m => nodes.has(m));
      // Expressions keep the order. Reading the nodes directly lets mihomo check them as soon
      // as they are loaded; groups between them would be checked too early.
      const group = { name, type, ...options };
      result.set(name, group);
      if (plain) Object.assign(group, { use: ['subscription'], filter: members.map(only).join('`') });
      else if (members.length) group.proxies = members;
      if (payload.length) {
        const key = 'inline-' + result.size;
        providers[key] = { type: 'inline', payload };
        group.use = [key];
        for (const p of payload) if (p['dialer-proxy']) visit(p['dialer-proxy']);
      }
      for (const member of members) if (!plain) visit(member); else if (nodes.get(member)) visit(nodes.get(member));
    } else if (nodes.has(name)) {
      result.set(name, { name, type: 'select', use: ['subscription'], filter: only(name) });
      if (nodes.get(name)) visit(nodes.get(name));
    }
    // Anything else stays unknown to mihomo, which then refuses the connection.
  };
  names.forEach(visit);
  return { groups: [...result.values()], providers };
}

module.exports = { NOTICE, LOCAL_TYPES, only, parse, rebuild };
