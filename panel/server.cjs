// Local control panel for the dedicated proxy and the fixed-egress guard.
const fs = require('node:fs');
const http = require('node:http');
const { spawn } = require('node:child_process');
const path = require('node:path');
const { createHash, randomBytes, timingSafeEqual } = require('node:crypto');
const config = require('./config.cjs');
const subscription = require('../runtime/subscription.cjs');

// Windows PowerShell adds the place in the script to an error, which only hides the message.
const plain = text => text.replace(/^(?:At |所在位置 ).*:\d+ .*(?:\r?\n[ +].*)*$/gm, '').trim();
const CHANGED = '保存的订阅已在另一个窗口里改过，没有作任何改动。请重新读取订阅，或刷新页面后再保存。';
const tail = r => (plain(r.err) || r.out || `退出码 ${r.code}`).slice(-800);

// Written by GitHub into its archives. A clone has a placeholder instead.
function readVersion(root) {
  let text = '';
  try { text = fs.readFileSync(path.join(root, 'version.txt'), 'utf8'); } catch {}
  const found = /^([0-9a-f]{40}) (\d{4}-\d\d-\d\d)/.exec(text);
  return found && { sha: found[1], date: found[2] };
}
// Identifies the Linux files, so that the page can tell when the distribution has older ones.
function guestDigest(root) {
  const hash = createHash('sha256');
  for (const folder of ['work/linux', 'work/rebuild/guest'])
    for (const name of fs.readdirSync(path.join(root, folder)).sort()) {
      const file = path.join(root, folder, name);
      if (fs.statSync(file).isFile()) hash.update(name + '\0').update(fs.readFileSync(file));
    }
  return hash.digest('hex');
}

function createPanel({ root, system, token = randomBytes(24).toString('hex'), restart = () => {}, windowed = () => false }) {
  let job = null;
  // Loaded subscriptions that are not saved yet, by the id that their page received. Every window has its own.
  const pending = new Map();
  const choose = input => {
    const id = input?.subscription?.id;
    if (!input?.subscription) return null;
    if (pending.has(id)) return pending.get(id);
    let saved = null;
    try { saved = subscription.readInfo(config.paths(root).dir); } catch {}
    if (!saved || subscription.sourceId(saved) !== id) throw new config.InputError(CHANGED);
    return null; // Keep the saved one.
  };
  // One read of the state serves every open window. Everything that may change it drops the last one.
  const SHARE = 4000;
  let seen = null; // { at, done, state }
  const forget = () => { seen = null; };
  function observe(fresh) {
    if (fresh || !seen || (seen.done && Date.now() - seen.at > SHARE)) {
      const mine = seen = { at: Date.now(), done: false };
      mine.state = (async () => {
        const distro = await system.distro();
        return { distro, guard: distro === 'running' ? await system.guardStatus() : null };
      })();
      mine.state.then(() => { mine.done = true; }, () => { if (seen === mine) seen = null; });
    }
    return seen.state;
  }
  // For changes, which must not guess.
  const settledDistro = async () => {
    const distro = await system.distro();
    if (distro === 'unknown') throw Object.assign(new Error('暂时无法读取 WSL 状态，请稍后再试；一直这样就重启电脑。'), { status: 503 });
    return distro;
  };
  const version = readVersion(root);
  // Phases of Setup.ps1 that begin once the Linux files are in place.
  const DEPLOYED = ['核验固定 IP', '安装应用'];
  const guestFile = path.join(root, 'runtime', 'guest-version');
  let latest = null; // { sha, date, at }

  // Asks GitHub at most once an hour, unless the user wants to know now.
  async function checkUpdate(now) {
    if (now || !latest || Date.now() - latest.at > 3600 * 1000) {
      const r = await system.latestVersion(root);
      const found = /([0-9a-f]{40}) (\d{4}-\d\d-\d\d)/.exec(r.out);
      if (r.code !== 0 || !found) return { version, error: '暂时连不上 GitHub，没有检查到新版本。' };
      latest = { sha: found[1], date: found[2], at: Date.now() };
    }
    return { version, clone: fs.existsSync(path.join(root, '.git')), latest: { sha: latest.sha, date: latest.date }, available: Boolean(version && version.sha !== latest.sha) };
  }

  async function status(fresh = false) {
    const window = windowed();
    // Asking a distribution would start it, possibly while setup is deleting it.
    if (job?.running && job.setup) return { distro: 'busy', proxyBinary: true, protected: false, guard: null, job, window, version: version?.sha };
    const { distro, guard } = await observe(fresh);
    const result = { distro, proxyBinary: system.hasProxyBinary(root), protected: false, guard: null, job, window, version: version?.sha };
    if (distro !== 'running') return result;
    try {
      const s = JSON.parse(guard.out);
      result.guard = {
        open: Boolean(s.open), monitorAlive: Boolean(s.monitor_alive), expectedIp: s.expected_ip ?? null,
        reason: s.reason ?? null, checkedAt: s.checked_at ?? null, probes: s.probes ?? [],
        lastFailure: s.last_failure ?? null, lastRecovery: s.last_auto_recovery_at ?? null,
        automatic: Boolean(s.auto_recovery_eligible),
        recovery: [s.recovery_successes ?? 0, s.auto_recovery_checks ?? 3],
      };
      // The kernel lease is the ground truth; status.json alone can be stale.
      result.protected = Boolean(s.open && s.monitor_alive && /elements\s*=/.test(s.kernel_lease || ''));
    } catch { result.guardError = tail(guard); }
    return result;
  }

  // One change at a time. Each step is visible to the page while it runs.
  async function runJob(title, work, extra = {}) {
    if (job?.running) throw Object.assign(new Error('另一项操作正在进行。'), { status: 409 });
    const current = job = { title, running: true, ok: null, steps: [], ...extra };
    forget();
    const step = async (name, action) => {
      const entry = { name, state: 'running', detail: '' };
      current.steps.push(entry);
      try {
        const r = await action();
        if (r && r.code !== undefined && r.code !== 0) throw new Error(tail(r));
        entry.state = 'done';
        return r;
      } catch (e) { entry.state = 'failed'; entry.detail = e.message; throw e; }
    };
    const note = (name, detail) => current.steps.push({ name, state: 'skipped', detail });
    try { await work(step, note); current.ok = true; }
    catch (e) {
      current.ok = false;
      if (!current.steps.some(s => s.state === 'failed'))
        current.steps.push({ name: title, state: 'failed', detail: e.message });
    } finally { current.running = false; forget(); system.saveJob?.(root, current); }
    return current;
  }

  const requireBinary = () => {
    if (!system.hasProxyBinary(root))
      throw new config.InputError('缺少代理程序 mihomo，请先点“更新”。');
  };
  // Setup.ps1 prints "== step" lines, curl prints percentages, everything else is the log.
  async function runScript(execute) {
    const current = job;
    let rest = '', cutting = null;
    // The script verified the network after the user had closed it, which opened it again.
    const cut = () => {
      current.verified = true; // Nothing after this point opens the network.
      if (!current.cut) return;
      current.cut = false;
      cutting = system.closeGate().then(r => { forget(); if (r.code !== 0) current.log.push('断网没有成功，请再点一次“立即断网”。'); });
    };
    const finish = state => { const s = current.steps.at(-1); if (s?.state === 'running') s.state = state; };
    const line = text => {
      const value = text.replace(/\0|\x1b\[[0-9;]*m/g, '').trim();
      const percent = /(\d{1,3}(?:\.\d)?)%$/.exec(value);
      if (percent && /^[#\s.\d%=O-]+$/.test(value)) { current.percent = Number(percent[1]); return; }
      if (!value || /^[#=O\s-]+$/.test(value)) return;
      current.percent = null;
      if (value.startsWith('== ')) { cut(); finish('done'); current.steps.push({ name: value.slice(3), state: 'running', detail: '' }); }
      current.log.push(value);
      if (current.log.length > 400) current.log.shift();
    };
    const r = await execute(text => {
      const lines = (rest + text).split(/\r\n|\n|\r/);
      rest = lines.pop();
      lines.forEach(line);
    });
    line(rest);
    current.percent = null;
    cut(); // An older Linux side does not print that line.
    await cutting;
    if (r.code !== 0) {
      const detail = current.log.slice(-6).join('\n') || tail(r);
      const last = current.steps.at(-1);
      if (last?.state === 'running') Object.assign(last, { state: 'failed', detail }); else current.steps.push({ name: current.title, state: 'failed', detail });
      throw new Error(detail);
    }
    finish('done');
  }

  const manifest = () => JSON.parse(fs.readFileSync(path.join(root, 'work', 'rebuild', 'guest', 'components.json'), 'utf8'));
  // Neither installed nor unfinished: a stopped distribution without a record, which only starting it can tell.
  // Setup.ps1 records { unfinished: [components] } first and the list of installed components at the end.
  async function installation(distro, start) {
    const known = { installed: null, unfinished: null };
    if (distro === 'missing') return known;
    let record = null;
    try { record = JSON.parse(fs.readFileSync(path.join(root, 'runtime', 'components.json'), 'utf8')); } catch {}
    if (distro === 'running' || start) {
      const [state, list] = (await system.guestState()).out.split(/\r?\n/);
      if (state === 'unfinished') return { ...known, unfinished: record?.unfinished ?? [] };
      if (state === 'complete') { try { return { ...known, installed: JSON.parse(list) }; } catch { return { ...known, old: true }; } }
    }
    return Array.isArray(record) ? { ...known, installed: record } : { ...known, unfinished: record?.unfinished ?? null };
  }
  // Setup.ps1 reads this again and leaves out folders that are gone.
  function noteOldFolders(folders) {
    const file = path.join(root, 'runtime', 'old-folders.json');
    try { if (folders.length) fs.writeFileSync(file, JSON.stringify(folders)); else fs.rmSync(file, { force: true }); } catch {}
    return folders;
  }
  async function xfceStatus(distro) {
    try {
      const windows = fs.readFileSync(path.join(root, 'outputs/Clipboard-Bridge.cs'), 'utf8').includes('CLAUDE_CLIPBOARD_MODE=attach-v1');
      if (distro !== 'running') return { windows, session: 'stopped' };
      const rows = JSON.parse(fs.readFileSync(path.join(root, 'work/rebuild/guest/files.json'), 'utf8'))
        .filter(r => r.path.startsWith('/usr/local/share/claude-trial/') ||
          /^(claude-trial-(desktop|session|app)|claude_trial_launch\.py|claude-restore-icons|claude-clipboard-bridge|claude-browser|claude-files|claude-desktop-isolated|claude-unlock-keyring|claude-open-file)$/.test(r.source));
      if (!rows.length) return { windows, session: 'unknown' };
      const report = await system.xfce(rows.map(r => r.path));
      const [state, ...hashes] = report.out.split(/\r?\n/);
      if (report.code || hashes.length !== rows.length ||
          !/^(closed|legacy|starting|(?:starting|ready|degraded) (?:waiting|connected|offline|legacy))$/.test(state))
        return { windows, session: 'unknown' };
      const matches = rows.every((r, i) => hashes[i] === createHash('sha256').update(fs.readFileSync(path.join(root, 'work/linux', r.source))).digest('hex'));
      const [session, clipboard] = state.split(' ');
      return { windows, matches, session, clipboard };
    } catch { return { session: 'unknown' }; }
  }
  async function environment() {
    const [checks, distro] = await Promise.all([system.checks(root), system.distro()]);
    const { installed, unfinished, old = false } = await installation(distro);
    const xfce = installed?.includes('desktop') ? await xfceStatus(distro) : null;
    let list = [], read = true;
    try { list = JSON.parse(checks.out.slice(checks.out.indexOf('['))); } catch { read = false; list = [{ Name: '环境检查', Ok: false, Later: false, Detail: tail(checks) }]; }
    return {
      oldCopy: list.find(c => c.Name === '旧版设置')?.Detail ?? null,
      oldFolders: read ? noteOldFolders(list.filter(c => c.Name === '旧版文件夹').map(c => c.Detail)) : [],
      configured: fs.existsSync(path.join(config.paths(root).dir, 'exit.json')),
      checks: list.map(c => ({ name: c.Name, ok: c.Ok, later: c.Later, detail: c.Detail })),
      components: Object.entries(manifest()).map(([name, c]) => ({ name, label: c.label, about: c.about, requires: c.requires, offline: Boolean(c.offline) })),
      distro, installed, unfinished, old,
      xfce,
      guestOutdated: !['missing', 'unknown'].includes(distro) && !unfinished && (xfce?.matches === false || !(fs.existsSync(guestFile) && fs.readFileSync(guestFile, 'utf8') === guestDigest(root))),
    };
  }
  async function saveProxy(input) {
    const { dir } = config.paths(root);
    fs.mkdirSync(dir, { recursive: true });
    const acl = await system.protect(dir);
    if (acl.code !== 0) throw new Error('无法收紧私有目录权限：' + tail(acl));
    return config.stage(root, input, true, choose(input));
  }
  async function verifyExit() {
    const s = await status(true);
    if (!s.protected) throw new Error('环境已装好，但固定 IP 没有通过核验。请检查“代理设置”，点“保存并应用”，成功后再点“重新安装应用”。');
  }

  const start = step => step('启动代理并核验出口 IP', async () => {
    const r = await system.start(root);
    if (r.code === 0) return r;
    // The launcher only reports that verification failed; the guard knows what the sites saw.
    const probes = await status(true).then(s => s.guard?.probes ?? [], () => []);
    const seen = [...new Set(probes.map(p => p.ip).filter(Boolean))];
    const hint = '\n如果这就是供应商给你的固定 IP，请把“最终出口 IP”改成它，再点“保存并应用”。如果不认识这个地址，不要改，请检查代理信息。';
    if (r.err) throw new Error(tail(r) + (r.err.includes('网站看到的 IP 是') ? hint : ''));
    if (seen.length) throw new Error(`网站看到的 IP 是 ${seen.join('、')}，与预期不符。${hint}`);
    throw new Error('两个检测站点都没有响应。请检查订阅是否可用，以及固定 IP 代理的地址、端口和密码。如果都正确，点“更新”会重新检查防火墙规则。');
  });

  // The Linux scripts name the next step themselves, once the network is verified.
  const VERIFY = '启动并核验固定 IP';
  // One long script. Answers at once; the page follows it through the status.
  function follow(title, name, execute) {
    if (job?.running) throw Object.assign(new Error('另一项操作正在进行。'), { status: 409 });
    runJob(title, () => { job.steps.push({ name, state: 'running', detail: '' }); return runScript(execute); }, { log: ['== ' + title], percent: null, closable: true }).catch(() => {});
    return job;
  }

  const actions = {
    validate: async input => { requireBinary(); config.stage(root, input, false, choose(input)); return { ok: true }; },
    apply: async input => {
      requireBinary();
      config.stage(root, input, false, choose(input));
      return runJob('保存并应用', async (step, note) => {
        const distro = await settledDistro();
        if (distro === 'running') await step('先断开当前网络', () => system.closeGate());
        let saved;
        await step('写入代理配置', async () => { saved = await saveProxy(input); });
        if (distro === 'missing')
          return note('启动代理并核验出口 IP', '未安装 Claude-WSL 发行版。代理配置已保存，公网出口 IP 需在部署发行版后再设置。');
        if (saved.egressIp) {
          await step('锁定公网出口 IP', async () => {
            const r = await system.setEgressIp(saved.egressIp);
            if (r.code !== 0 && /Expected boot/.test(r.err))
              throw new Error('Linux 端版本过旧，请先点“更新”。');
            if (r.code !== 0 && /No such file/.test(r.err))
              throw new Error('代理设置已保存，但上次安装没有完成。请刷新页面，再点“继续安装”。');
            return r;
          });
        }
        await start(step);
      });
    },
    // Answers at once; the page follows the job through its status.
    install: async input => {
      const { mode, proxy, confirm } = input;
      let { components = [] } = input;
      const known = manifest();
      if (!['install', 'update', 'reinstall'].includes(mode)) throw new config.InputError('请求格式不正确。');
      if (!Array.isArray(components) || components.some(c => !Object.hasOwn(known, c))) throw new config.InputError('有不认识的组件。');
      if (mode === 'reinstall' && confirm !== true) throw new config.InputError('请先确认删除旧环境。');
      if (job?.running) throw Object.assign(new Error('另一项操作正在进行。'), { status: 409 });
      const distro = await settledDistro();
      if (mode !== 'install' && distro === 'missing') throw new config.InputError('还没有安装，请刷新页面。');
      const found = await installation(distro, mode !== 'reinstall');
      const resume = mode !== 'reinstall' && Boolean(found.unfinished);
      if (mode === 'install' && distro !== 'missing' && !resume) throw new config.InputError('已经安装过了，请刷新页面。');
      // Only new components need the network before the update. The first releases installed all of these.
      if (mode === 'update' && !resume) components = components.filter(c => !(found.installed ?? ['core', 'gui']).includes(c));
      const fresh = mode !== 'update' || resume;
      let egressIp;
      if (fresh) {
        if (!proxy?.egressIp?.trim()) throw new config.InputError(resume ? '上次安装没有完成。请核对代理和固定 IP，再点“继续安装”。' : '请填写固定 IP（网站看到的地址）。');
        ({ egressIp } = config.stage(root, proxy, false, choose(proxy)));
      }
      const args = [...(components.length ? ['-Components', components.join(',')] : []), ...(egressIp ? ['-ExpectedIp', egressIp] : []), ...(mode === 'reinstall' ? ['-Reinstall'] : [])];
      const title = resume ? '继续安装' : { install: '安装', update: '更新', reinstall: '重新安装' }[mode];
      const running = runJob(title, async step => {
        if (fresh) await step('保存代理设置', () => saveProxy(proxy));
        const digest = guestDigest(root);
        try { await runScript(onText => system.setup(root, args, onText)); }
        catch (e) {
          // An application that could not be downloaded does not make the Linux files old.
          if (job.steps.some(s => DEPLOYED.includes(s.name))) fs.writeFileSync(guestFile, digest);
          throw e;
        }
        fs.writeFileSync(guestFile, digest);
        job.setup = false;
        await step('确认固定 IP', verifyExit);
      }, { setup: true, log: [], percent: null });
      running.catch(() => {});
      await Promise.race([running, new Promise(resolve => setTimeout(resolve, 50))]);
      return job;
    },
    // The settings of a copy in another folder. Its proxy is replaced when this one starts.
    adopt: () => runJob('沿用旧版设置', async step => {
      const { dir } = config.paths(root);
      await step('复制设置和代理程序', async () => {
        fs.mkdirSync(dir, { recursive: true });
        const acl = await system.protect(dir);
        if (acl.code !== 0) throw new Error('无法收紧私有目录权限：' + tail(acl));
        return system.setup(root, ['-Adopt']);
      });
      // The firewall now admits only the proxy of this folder.
      if (await settledDistro() === 'running') await start(step);
    }),
    // Only the copy in another folder. Both versions share one Linux, so it stays unless linux is true.
    'remove-old': async ({ confirm, folder, linux, backup }) => {
      if (confirm !== true || typeof linux !== 'boolean' || (linux && typeof backup !== 'boolean')) throw new config.InputError('请先确认卸载旧版。');
      const target = typeof folder === 'string' ? folder.trim().replace(/^"(.*)"$/, '$1') : '';
      if (!/^[a-z]:[\\/]./i.test(target)) throw new config.InputError('请填写旧版文件夹的完整位置，例如 D:\\claude-wsl-main。');
      const running = runJob('卸载旧版', async (step, note) => {
        // Without a trailing backslash, which would escape the quote that follows it.
        await runScript(onText => system.setup(root, ['-RemoveOld', target.replace(/[\\/]+$/, ''), ...(linux ? ['-Uninstall'] : []), ...(linux && !backup ? ['-NoBackup'] : [])], onText));
        job.setup = false;
        if (linux) return note('Linux 环境已删除', '要继续用新版，请核对固定 IP，再点“安装”。');
        // The old proxy may have been the one in use.
        if (fs.existsSync(path.join(config.paths(root).dir, 'exit.json')) && await settledDistro() === 'running') await start(step);
      }, { setup: true, log: [], percent: null });
      running.catch(() => {});
      await Promise.race([running, new Promise(resolve => setTimeout(resolve, 50))]);
      return job;
    },
    uninstall: async ({ confirm, backup }) => {
      if (confirm !== true || typeof backup !== 'boolean') throw new config.InputError('请先确认卸载。');
      const running = runJob('卸载', async (step, note) => {
        await runScript(onText => system.setup(root, ['-Uninstall', ...(backup ? [] : ['-NoBackup'])], onText));
        pending.clear();
        note('最后一步', `关掉这个窗口，再删除这个文件夹：${root}\n如果之后其他 WSL 程序不能联网，请重启电脑。`);
      }, { setup: true, log: [], percent: null });
      running.catch(() => {});
      await Promise.race([running, new Promise(resolve => setTimeout(resolve, 50))]);
      return job;
    },
    // With a link or a configuration: load it for the form. Without: list the saved subscription.
    subscription: async ({ url, verge, content: given, name, id }) => {
      const { dir } = config.paths(root);
      const saved = subscription.readInfo(dir);
      const file = verge ? system.clashVergeConfig() : null;
      if (verge && !file) throw new config.InputError('这台电脑上没有找到 Clash Verge 的配置。请改用“选择配置文件”。');
      if (given !== undefined && (typeof given !== 'string' || !given.trim())) throw new config.InputError('这个文件是空的。');
      const source = url ? { url } : file ? { path: file } : given ? { name: String(name || '配置文件').slice(0, 80) } : null;
      if (!source && !saved) throw new config.InputError('请粘贴订阅链接。');
      if (!source && id && id !== subscription.sourceId(saved)) throw new config.InputError(CHANGED);
      if (url) { try { source.url = subscription.parseLink(url); } catch (e) { throw new config.InputError(e.message); } }
      let found, loaded = { id: saved && subscription.sourceId(saved), version: saved?.file };
      const result = await runJob('读取订阅', async step => {
        if (!system.hasProxyBinary(root)) await step('下载代理程序', () => system.fetchProxyProgram(root));
        const content = url ? await step('下载订阅', () => subscription.download(source.url, system.downloadWithSystemProxy))
          : file ? subscription.readFile(file) : given ? Buffer.from(given) : fs.readFileSync(path.join(dir, saved.file));
        found = await step('读取节点和策略组', () => subscription.readContent(system.proxyProgram(root), content));
        if (!source) return;
        loaded = { id: randomBytes(12).toString('hex'), version: subscription.fileName(content) };
        pending.set(loaded.id, { ...source, content, ...found });
        if (pending.size > 4) pending.delete(pending.keys().next().value); // Up to 20 MB each.
      }, { closable: true });
      return { ...result, ...found, ...loaded, host: subscription.label(source || saved) };
    },
    'subscription-update': async () => {
      let found; // The page still lists the old nodes. It needs the new ones even if the start below fails.
      const result = await runJob('更新订阅', async step => {
        const { dir } = config.paths(root);
        await step('下载并检查节点', async () => { if (!(found = await subscription.refresh(dir, system.proxyProgram(root), system.downloadWithSystemProxy))) throw new Error('这份配置是手动导入的，请重新导入。'); });
        if (await settledDistro() === 'running') await start(step);
      });
      return { ...result, ...found };
    },
    open: async ({ name, center }) => {
      if (!['code', 'desktop', 'browser', 'files', 'trial', 'import-files', 'import-folder', 'import-project', 'paste', 'export', 'diagnose', 'keyring'].includes(name)) throw new config.InputError('请求格式不正确。');
      // The result of these is only shown in their window.
      const point = name === 'trial' && Array.isArray(center) && center.length === 2 &&
        center.every(n => Number.isInteger(n) && Math.abs(n) < 100000) ? center.join(',') : null;
      system.open(root, name, name.startsWith('import-') || ['paste', 'export', 'diagnose', 'keyring'].includes(name), point);
      return { ok: true };
    },
    'update-check': () => checkUpdate(true),
    'update-project': async () => {
      const state = await checkUpdate(false);
      if (state.error) throw new config.InputError(state.error);
      if (state.clone) throw new config.InputError('这份程序是用 Git 克隆的，请运行 git pull 更新。');
      if (!state.available) throw new config.InputError('已经是最新版本。');
      const result = await runJob('更新程序', step => step('下载新版并替换程序文件', () => system.updateProject(root, state.latest.sha)), { closable: true });
      // The new files only take effect in a new process. The page reloads when it answers.
      if (result.ok) setTimeout(restart, 500);
      return result;
    },
    repair: ({ what }) => {
      const title = { wsl: '安装 WSL', nat: '修改 WSL 网络模式' }[what];
      if (!title) throw new config.InputError('请求格式不正确。');
      return runJob(title, step => step(title, () => system.assist(root, what)));
    },
    shortcut: () => runJob('创建桌面快捷方式', step => step('创建桌面快捷方式', () => system.assist(root, 'shortcut'))),
    apps: () => follow('安装应用', VERIFY, onText => system.installApps(root, onText)),
    'update-apps': () => follow('更新应用和系统补丁', VERIFY, onText => system.updateApps(root, onText)),
    start: () => { requireBinary(); return runJob('恢复网络', start); },
    // Also while something else runs that does not decide about the network itself.
    close: async () => {
      if (job?.running && job.closable) {
        const current = job;
        current.cut = !current.verified;
        if (await settledDistro() === 'running') {
          const r = await system.closeGate();
          forget();
          if (r.code !== 0) throw Object.assign(new Error('断网没有成功：' + tail(r)), { status: 502 });
        }
        return { ok: true, during: current.title };
      }
      return runJob('立即断网', async (step, note) => {
        if (await settledDistro() !== 'running') return note('关闭出口', '发行版未运行，本来就没有网络。');
        await step('关闭出口', () => system.closeGate());
      });
    },
    stop: () => runJob('停止 WSL', step => step('停止发行版和专用代理', () => system.stop(root))),
  };

  const authorized = req => {
    const given = Buffer.from(String(req.headers['x-panel-token'] || ''));
    const wanted = Buffer.from(token);
    return given.length === wanted.length && timingSafeEqual(given, wanted);
  };

  async function body(req, limit) {
    const chunks = [];
    let size = 0;
    for await (const chunk of req) {
      if ((size += chunk.length) > limit) throw new config.InputError('请求过大。');
      chunks.push(chunk);
    }
    try { return JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}'); }
    catch { throw new config.InputError('请求不是有效的 JSON。'); }
  }

  const server = http.createServer(async (req, res) => {
    const send = (code, data) => {
      res.writeHead(code, { 'Content-Type': 'application/json; charset=utf-8', 'Cache-Control': 'no-store', 'X-Content-Type-Options': 'nosniff' });
      res.end(JSON.stringify(data));
    };
    try {
      const host = `127.0.0.1:${server.address().port}`;
      // Exact Host and Origin checks defeat DNS rebinding and cross-site requests.
      if (req.headers.host !== host || (req.headers.origin && req.headers.origin !== `http://${host}`))
        return send(403, { error: '拒绝访问。' });
      if (req.method === 'GET' && req.url === '/') {
        const nonce = randomBytes(16).toString('base64');
        res.writeHead(200, {
          'Content-Type': 'text/html; charset=utf-8', 'Cache-Control': 'no-store',
          'Referrer-Policy': 'no-referrer', 'X-Content-Type-Options': 'nosniff',
          'Content-Security-Policy': `default-src 'none'; script-src 'nonce-${nonce}'; style-src 'nonce-${nonce}'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'none'`,
        });
        return res.end(fs.readFileSync(path.join(__dirname, 'index.html'), 'utf8').replaceAll('__NONCE__', nonce));
      }
      if (!req.url.startsWith('/api/')) return send(404, { error: '不存在。' });
      if (!authorized(req)) return send(401, { error: '会话已失效，请重新打开 Claude-WSL。' });
      const name = req.url.slice(5);
      if (req.method === 'GET' && (name === 'status' || name === 'status?fresh')) return send(200, await status(name !== 'status'));
      if (req.method === 'GET' && name === 'environment') return send(200, await environment());
      if (req.method === 'GET' && name === 'xfce') return send(200, await xfceStatus(await system.distro()));
      if (req.method === 'GET' && name === 'update') return send(200, await checkUpdate(false));
      if (req.method === 'GET' && name === 'config') return send(200, config.publicView(config.paths(root).dir));
      if (req.method === 'POST' && Object.hasOwn(actions, name)) return send(200, await actions[name](await body(req, name === 'subscription' ? 24 * 1024 * 1024 : 262144)));
      send(404, { error: '不存在。' });
    } catch (e) {
      const known = e instanceof config.InputError ? 400 : e.status;
      if (!known) console.error(e.message);
      if (!res.headersSent) send(known || 500, { error: known ? e.message : '内部错误：' + e.message });
    }
  });
  return { server, token, busy: () => Boolean(job?.running) };
}

function listen(server, port) {
  return new Promise((resolve, reject) => {
    server.once('error', reject);
    server.listen(port, '127.0.0.1', () => { server.off('error', reject); resolve(); });
  });
}

async function main() {
  if (process.platform !== 'win32') throw new Error('请在 Windows 上双击 Claude-WSL.cmd');
  const system = require('./system.cjs');
  const root = path.join(__dirname, '..');
  // Set by the previous version after an update, so that the open page keeps working.
  const [oldPort, oldToken] = (process.env.CLAUDE_WSL_PANEL || '').split(':');
  delete process.env.CLAUDE_WSL_PANEL;
  // The process of the window. The panel ends with it. Without one, the page is in the browser.
  let window = Number(process.env.CLAUDE_WSL_WINDOW) || 0, watch;
  const { server, token, busy } = createPanel({ root, system, windowed: () => window > 0, ...(oldToken ? { token: oldToken } : {}),
    restart() {
      const { port } = server.address();
      clearInterval(watch);
      server.close(() => spawn(process.execPath, [__filename], { stdio: 'inherit', windowsHide: true,
        env: { ...process.env, CLAUDE_WSL_PANEL: `${port}:${token}`, CLAUDE_WSL_WINDOW: String(window || '') } })
        .on('exit', code => process.exit(code ?? 1)));
      server.closeAllConnections?.();
    } });
  const follow = pid => {
    window = pid;
    watch = setInterval(() => {
      try { process.kill(window, 0); } catch {
        clearInterval(watch);
        // A window that failed says so in its exit code, which may arrive a little later.
        setTimeout(() => { if (!window) return; if (busy()) system.endTree(); process.exit(0); }, 500);
      }
    }, 1000);
  };
  if (oldPort) {
    await listen(server, Number(oldPort));
    if (window) return follow(window);
    // Versions before the window kept the page in the browser.
    console.log('\n程序已更新，界面换成了独立窗口。关掉那个窗口后，这个窗口也会关闭。');
    const child = system.openWindow(root, `http://127.0.0.1:${oldPort}/#${token}`);
    const failed = () => { clearInterval(watch); window = 0; console.log('独立窗口没有打开，请继续在浏览器里使用。'); };
    child.on('error', failed).on('exit', code => { if (code) failed(); });
    if (child.pid) follow(child.pid);
    return;
  }
  await listen(server, 17890).catch(() => listen(server, 0));
  const url = `http://127.0.0.1:${server.address().port}/#${token}`;
  if (window) { console.log(url); return follow(window); }  // Window.cs reads this line.
  const reason = process.env.CLAUDE_WSL_WINDOW_ERROR;
  if (reason) console.log(`独立窗口没有打开，先用浏览器代替。原因：${reason}\n`);
  console.log(`界面已在浏览器中打开。使用界面时请保留此窗口，用完可以关闭，不影响正在运行的 Claude。\n\n如果浏览器没有打开，请复制这个地址（只能在本机使用，请勿分享）：\n  ${url}`);
  system.openBrowser(url);
}

module.exports = { createPanel, listen };
if (require.main === module) main().catch(e => { console.error(e.message); process.exitCode = 1; });
