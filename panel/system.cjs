// The only place that touches Windows and WSL. Arguments are arrays; no shell strings.
const fs = require('node:fs');
const path = require('node:path');
const { spawn, spawnSync } = require('node:child_process');

const DISTRO = 'Claude-WSL';
const GUARD = '/usr/local/sbin/claude-egress-guard';
const system32 = path.join(process.env.SystemRoot || 'C:\\Windows', 'System32');
const WSL = path.join(system32, 'wsl.exe');
const REG = path.join(system32, 'reg.exe');
const POWERSHELL = path.join(system32, 'WindowsPowerShell', 'v1.0', 'powershell.exe');

function run(file, args, { input = '', timeout = 15000, onText, limit = 200000 } = {}) {
  return new Promise(resolve => {
    const child = spawn(file, args, { windowsHide: true, env: { ...process.env, WSL_UTF8: '1' } });
    let out = '', err = '', settled = false;
    const finish = (code, message, timedOut = false) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      child.stdout.destroy();
      child.stderr.destroy();
      const clean = s => s.replace(/\0/g, '').trim();
      resolve({ code, out: clean(out), err: clean(message || err), timedOut });
    };
    const timer = setTimeout(() => { child.kill(); finish(-1, '操作超时。', true); }, timeout);
    child.stdout.setEncoding('utf8').on('data', d => { onText?.(d); if (out.length < limit) out += d; });
    child.stderr.setEncoding('utf8').on('data', d => { onText?.(d); if (err.length < 200000) err += d; });
    child.on('error', e => finish(-1, e.message));
    // Not 'close': mihomo inherits these pipes from the launcher and keeps them open.
    child.on('exit', code => setTimeout(() => finish(code), 200));
    child.stdin.on('error', () => {});
    child.stdin.end(input);
  });
}

const guest = (args, options) => run(WSL, ['-d', DISTRO, '-u', 'root', '--exec', ...args], options);
const names = r => r.out.split(/\r?\n/).map(s => s.trim());
const script = (root, args) => ['-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', path.join(root, 'outputs', 'Setup.ps1'), ...args];
const launcher = (root, mode, timeout) => run(POWERSHELL, ['-NoProfile', '-ExecutionPolicy', 'Bypass',
  '-File', path.join(root, 'outputs', 'Start-Claude-WSL.ps1'), '-Mode', mode], { timeout });

module.exports = {
  // Called only for a running distribution. Never evaluate session-owned
  // files as root or send the session token to the panel.
  xfce: files => run(WSL, ['-d', DISTRO, '-u', 'claude', '--exec', '/bin/bash', '-c', `
    dir=/run/claude-workspace/input-method/trial-desktop
    if [[ ! -f "$dir/session.lock" ]] || flock -sn "$dir/session.lock" true; then
      echo closed
    elif [[ -f "$dir/xfce-status" && ! -L "$dir/xfce-status" ]]; then
      head -c 40 "$dir/xfce-status"; echo
    elif [[ -s "$dir/ready" ]]; then echo legacy
    else echo starting; fi
    for file in "$@"; do
      if [[ -f "$file" && -r "$file" ]]; then sha256sum "$file" | cut -d ' ' -f1
      else echo missing; fi
    done
  `, 'xfce-check', ...files], { timeout: 5000 }),
  // Listing does not boot the distribution; a guard query would.
  // "unknown" when WSL does not answer, for example right after the computer wakes up.
  async distro(ask = run) {
    const running = await ask(WSL, ['--list', '--running', '--quiet']);
    if (names(running).includes(DISTRO)) return 'running';
    if (running.timedOut) return 'unknown';
    const all = await ask(WSL, ['--list', '--quiet']);
    if (names(all).includes(DISTRO)) return 'stopped';
    if (all.code === 0) return 'missing';
    if (all.timedOut) return 'unknown';
    // It also fails without any distribution and without WSL. The registry tells these apart.
    const key = await ask(REG, ['query', 'HKCU\\Software\\Microsoft\\Windows\\CurrentVersion\\Lxss', '/s', '/v', 'DistributionName']);
    return key.timedOut || names(key).some(line => /\sREG_SZ\s+Claude-WSL$/.test(line)) ? 'unknown' : 'missing';
  },
  guardStatus: () => guest([GUARD, 'status']),
  closeGate: () => guest([GUARD, 'close', 'manual_close']),
  setEgressIp: ip => guest([GUARD, 'set-exit', ip], { timeout: 30000 }),
  start: root => launcher(root, 'Init', 180000),
  stop: root => launcher(root, 'Stop', 60000),
  checks: root => run(POWERSHELL, script(root, ['-CheckOnly', '-Json']), { timeout: 60000 }),
  setup: (root, args, onText) => run(POWERSHELL, script(root, ['-Yes', ...args]), { timeout: 2 * 3600 * 1000, onText }),
  installApps: (root, onText) => run(POWERSHELL, ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
    path.join(root, 'outputs', 'Start-Claude-WSL.ps1'), '-Mode', 'InstallApps'], { timeout: 3600 * 1000, onText }),
  updateApps: (root, onText) => run(POWERSHELL, ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
    path.join(root, 'outputs', 'Start-WSL-Maintenance.ps1'), '-Mode', 'UpdateApps'], { timeout: 3600 * 1000, onText }),
  open(root, name, hold = false, point = null, launch = spawn) {
    // "start cmd.exe" creates a second, visible console even with windowsHide.
    // Xfce has its own launcher and reports failures in a dialog.
    if (name === 'trial') {
      return launch(POWERSHELL, ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
        path.join(root, 'outputs', 'Start-Trial-Desktop.ps1'), '-Detach'],
        { stdio: 'ignore', windowsHide: true, env: { ...process.env, CLAUDE_TRIAL_POINT: point || '' } })
        .on('error', () => {});
    }
    // Interactive commands keep their own console to display results or accept input.
    return launch(path.join(system32, 'cmd.exe'), ['/d', '/s', '/c', `"start "Claude-WSL" cmd.exe /d /s /c ""${path.join(root, 'Claude-WSL.cmd')}" ${name}""`],
      { stdio: 'ignore', windowsHide: true, windowsVerbatimArguments: true,
        env: { ...process.env, ...(hold ? { CLAUDE_WSL_HOLD: '1' } : {}) } }).on('error', () => {});
  },
  assist: (root, what) => run(POWERSHELL, ['-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', path.join(root, 'outputs', 'Assist.ps1'), what], { timeout: 1800 * 1000 }),
  // Starts the distribution. "complete" as in Test-Installed of Setup.ps1, then the components.
  guestState: () => guest(['/bin/bash', '-c', 'if test -x ' + GUARD + ' && grep -q claude-egress-guard /etc/wsl.conf; then echo complete; cat /var/lib/claude-workstation-rebuild/components.json 2>/dev/null; else echo unfinished; fi; exit 0'], { timeout: 60000 }),
  hasProxyBinary: root => fs.existsSync(path.join(root, 'runtime', 'proxy', 'mihomo.exe')),
  proxyProgram: root => path.join(root, 'runtime', 'proxy', 'mihomo.exe'),
  fetchProxyProgram: root => run(POWERSHELL, script(root, ['-ProxyOnly']), { timeout: 600000 }),
  latestVersion: root => run(POWERSHELL, ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', path.join(root, 'outputs', 'Update-Project.ps1'), '-Action', 'Check'], { timeout: 30000 }),
  updateProject: (root, sha) => run(POWERSHELL, ['-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', path.join(root, 'outputs', 'Update-Project.ps1'), '-Action', 'Apply', '-Sha', sha], { timeout: 600000 }),
  // For outputs/Diagnose.ps1. Otherwise the error is gone when this window closes.
  saveJob(root, { title, ok, steps, log = [] }) {
    const file = path.join(root, 'runtime', 'panel-jobs.json');
    let jobs = [];
    try { jobs = JSON.parse(fs.readFileSync(file, 'utf8')); } catch {}
    jobs.push({ at: new Date().toLocaleString('sv'), title, ok, steps, log: ok ? [] : log.slice(-60) });
    try { fs.writeFileSync(file, JSON.stringify(jobs.slice(-5), null, 1)); } catch {}
  },
  // What Clash Verge runs right now, including groups added by its own scripts.
  clashVergeConfig: () => ['io.github.clash-verge-rev.clash-verge-rev', 'io.github.clash-verge-rev.clash-verge-rev.dev', 'clash-verge']
    .map(name => path.join(process.env.APPDATA || '', name, 'clash-verge.yaml')).find(file => fs.existsSync(file)) ?? null,
  // The link is an account token, so it travels through stdin and never appears in a command line.
  async downloadWithSystemProxy(url) {
    const r = await run(POWERSHELL, ['-NoProfile', '-Command', `$ProgressPreference='SilentlyContinue'
      [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
      $client = New-Object Net.WebClient; $client.Headers.Add('User-Agent', 'clash.meta')
      [Console]::Out.Write([Convert]::ToBase64String($client.DownloadData([Console]::In.ReadLine())))`], { input: url + '\n', timeout: 40000, limit: 40 * 1024 * 1024 });
    if (r.code !== 0) throw new Error('system proxy');
    return Buffer.from(r.out, 'base64');
  },
  // Same ACL as Initialize-ProxyInputs.ps1: SYSTEM, Administrators and the current user.
  async protect(dir) {
    const who = await run(path.join(system32, 'whoami.exe'), ['/user', '/fo', 'csv', '/nh']);
    const sid = /S-1-[\d-]+/.exec(who.out)?.[0];
    if (!sid) return { code: 1, err: '无法识别当前用户。' };
    return run(path.join(system32, 'icacls.exe'), [dir, '/inheritance:r', '/grant:r',
      '*S-1-5-18:(OI)(CI)F', '*S-1-5-32-544:(OI)(CI)F', `*${sid}:(OI)(CI)F`]);
  },
  // For a panel that already runs. Ends when the window is closed, with 1 when there was none.
  openWindow: (root, url) => spawn(POWERSHELL, ['-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', path.join(root, 'outputs', 'Window.ps1'), '-Url', url],
    { stdio: 'ignore', windowsHide: true }),
  // Also what the running job started, or it would go on without anybody seeing it.
  endTree: () => spawnSync(path.join(system32, 'taskkill.exe'), ['/PID', String(process.pid), '/T', '/F'], { windowsHide: true }),
  openBrowser: url => spawn(path.join(system32, 'rundll32.exe'), ['url.dll,FileProtocolHandler', url],
    { stdio: 'ignore', windowsHide: true }).on('error', () => {}),
};
