#!/usr/bin/python3
"""Opt-in local Xfce desktop. Never takes ownership of the legacy remote service."""
import ctypes as C
import ctypes.util
import fcntl
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import pwd
import secrets
import shutil
import signal
import socket
import stat
import struct
import subprocess
import sys
import time
from urllib.parse import unquote

SELF = '/usr/local/libexec/claude-local-desktop.py'
WORK = Path('/run/claude-workspace')
STATE = Path('/home/claude/.local/state/claude-local-desktop')
RUNTIME = WORK / 'input-method/local-desktop'
CONFIG = Path('/home/claude/.config/claude-local-desktop')
CONTROL = Path('/run/claude-local-desktop')
FEATURE = Path('/etc/claude-workspace/remote-desktop.enabled')
OWNER = Path('/etc/claude-workspace/local-desktop-owner.json')
GUARD = '/usr/local/sbin/claude-egress-guard'
UID = pwd.getpwnam('claude').pw_uid

def fail(message):
    raise RuntimeError(message)

def read_json(path):
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        s = os.fstat(fd)
        if not stat.S_ISREG(s.st_mode) or s.st_size > 32768:
            fail('Invalid state file')
        return json.loads(os.read(fd, 32769))
    finally:
        os.close(fd)

def write_json(path, data, mode=0o600):
    temp = path.with_name(path.name + '.tmp-' + secrets.token_hex(4))
    fd = os.open(temp, os.O_CREAT | os.O_EXCL | os.O_WRONLY, mode)
    try:
        with os.fdopen(fd, 'w') as f:
            json.dump(data, f); f.flush(); os.fsync(f.fileno())
        os.replace(temp, path)
    finally:
        temp.unlink(missing_ok=True)

def proc_start(pid):
    return (Path('/proc') / str(pid) / 'stat').read_text().rsplit(')', 1)[1].split()[19]

def identity(pid):
    return {'pid': pid, 'start': proc_start(pid)}

def alive(record, expected=None, uid=None):
    try:
        proc = Path('/proc') / str(int(record['pid']))
        if proc_start(record['pid']) != str(record['start']): return False
        if uid is not None and proc.stat().st_uid != uid: return False
        if expected and expected.encode() not in (proc / 'cmdline').read_bytes(): return False
        return True
    except (OSError, ValueError, KeyError, TypeError): return False

def session_record():
    try:
        data = read_json(STATE / 'session.json')
        proc = Path('/proc') / str(data['supervisor']['pid'])
        if not alive(data['supervisor'], SELF, UID): return None
        if os.readlink(proc / 'ns/net') != (WORK / 'netns-id').read_text().strip(): return None
        if not alive(data['server'], 'Xtigervnc', UID): return None
        sock = (STATE / 'desktop.sock').lstat()
        if not stat.S_ISSOCK(sock.st_mode) or sock.st_uid != UID or stat.S_IMODE(sock.st_mode) != 0o600: return None
        return data
    except (OSError, ValueError, KeyError): return None

def run(args, timeout=15, **kwargs):
    return subprocess.run(args, check=True, capture_output=True, timeout=timeout, **kwargs)

def gate():
    try: return read_json(Path('/run/claude-egress-guard/status.json'))
    except (OSError, ValueError): return {}

def routes():
    data = json.loads(run(['/usr/sbin/ip', '-j', 'route']).stdout)
    gateway = next(r['gateway'] for r in data if r.get('dst') == 'default')
    address = next(r['prefsrc'] for r in data if r.get('dev') == 'eth0' and r.get('prefsrc'))
    return str(ipaddress.IPv4Address(gateway)), str(ipaddress.IPv4Address(address))

def certificate_hash():
    out = run(['/usr/bin/openssl', 'x509', '-in', '/etc/claude-remote-desktop/cert.pem', '-outform', 'DER']).stdout
    return hashlib.sha256(out).hexdigest().upper()

def owned_state():
    try: return read_json(CONTROL / 'state.json')
    except (OSError, ValueError): return None

def reconcile_owner():
    if not OWNER.exists() or owned_state(): return
    owner=read_json(OWNER)
    if owner.get('owner')!='claude-local-desktop-v1': fail('Unexpected local desktop owner marker')
    if process_exists('/usr/sbin/xrdp'): fail('Stale local ownership and an active RDP transport require inspection.')
    for address,port in [('0.0.0.0',3390),('127.0.0.1',59191)]:
        with socket.socket() as probe:
            probe.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
            try:probe.bind((address,port))
            except OSError:fail('Stale local ownership and an occupied transport port require inspection.')
    run([GUARD,'local-remote-policy','off'],timeout=30)
    OWNER.unlink(missing_ok=True)

def process_exists(executable):
    for proc in Path('/proc').glob('[0-9]*'):
        try:
            argv = (proc / 'cmdline').read_bytes().split(b'\0')
            if executable.encode() in argv: return True
        except OSError: pass
    return False

def preflight():
    current = session_record()
    if process_exists('/usr/local/bin/claude-trial-desktop'):
        fail('Save and normally close the Xephyr desktop before starting the local desktop.')
    if process_exists('/usr/local/bin/claude-remote-session') and not current:
        fail('An existing desktop supervisor is active. It was not changed.')
    if FEATURE.exists() and not owned_state():
        fail('The legacy remote desktop feature is enabled. It was not changed.')
    if not current:
        # Electron/Firefox can reuse a live profile on a different DISPLAY.
        for proc in Path('/proc').glob('[0-9]*'):
            try:
                if proc.stat().st_uid != UID: continue
                name = (proc / 'comm').read_text().strip()
                if name in ('cursor', 'firefox', 'claude-desktop', 'chatgpt'):
                    fail('A Linux desktop application is still running. Save and normally exit it first.')
            except OSError: pass
    g = gate()
    if g and not g.get('open') and g.get('reason') != 'boot_or_policy_change':
        fail('The application network gate is closed. Use its normal recovery workflow before starting this desktop.')
    gateway, address = routes()
    if not owned_state():
        for address_to_bind, port in [('0.0.0.0', 3390), ('127.0.0.1', 59191)]:
            with socket.socket() as probe:
                probe.setsockopt(socket.SOL_SOCKET,socket.SO_REUSEADDR,1)
                try: probe.bind((address_to_bind, port))
                except OSError: fail('A required desktop transport port is already in use.')
    return {'ok': True, 'desktop_ready': bool(current), 'geometry': current.get('geometry') if current else None,
            'gateway': gateway, 'wsl_ip': address}

def status():
    current = session_record(); owned = owned_state()
    try: clipboard_ready = alive(read_json(STATE/'clipboard.json'), '/usr/local/libexec/claude-clipboard-bridge', UID)
    except (OSError, ValueError): clipboard_ready = False
    try: gateway, address = routes()
    except Exception: gateway = address = None
    return {'desktop_ready': bool(current), 'rdp': bool(owned and alive(owned.get('rdp', {}), '/usr/sbin/xrdp')),
            'bridge': bool(owned and alive(owned.get('relay', {}), '/usr/bin/socat')),
            'gateway': gateway, 'wsl_ip': address, 'port': 3390,
            'display': current.get('display') if current else None,
            'session_identity': current.get('supervisor') if current else None,
            'server_identity': current.get('server') if current else None,
            'geometry': current.get('geometry') if current else None,
            'clipboard_attached': clipboard_ready,
            'runtime': str(RUNTIME), 'socket': str(STATE / 'desktop.sock'),
            'frame_rate_limit': 60, 'driver': 'd3d12', 'gate_open': bool(gate().get('open')),
            'certificate_sha256': certificate_hash()}

def des_encrypt(data, key):
    lib = C.CDLL(ctypes.util.find_library('crypto')); p = C.c_void_p; i = C.c_int
    def api(name, rest, args):
        f = getattr(lib, name); f.restype = rest; f.argtypes = args; return f
    api('OSSL_PROVIDER_load', p, [p, C.c_char_p])(None, b'legacy')
    api('OSSL_PROVIDER_load', p, [p, C.c_char_p])(None, b'default')
    cipher = api('EVP_get_cipherbyname', p, [C.c_char_p])(b'DES-ECB')
    ctx = api('EVP_CIPHER_CTX_new', p, [])()
    try:
        assert api('EVP_EncryptInit_ex', i, [p,p,p,p,p])(ctx, cipher, None, C.c_char_p(key), None) == 1
        assert api('EVP_CIPHER_CTX_set_padding', i, [p,i])(ctx, 0) == 1
        out = C.create_string_buffer(len(data) + 16); n = i(); last = i()
        assert api('EVP_EncryptUpdate', i, [p,p,C.POINTER(i),p,i])(ctx, out, C.byref(n), C.c_char_p(data), len(data)) == 1
        assert api('EVP_EncryptFinal_ex', i, [p,p,C.POINTER(i)])(ctx, C.byref(out, n.value), C.byref(last)) == 1
        return out.raw[:n.value + last.value]
    finally: api('EVP_CIPHER_CTX_free', None, [p])(ctx)

def issue_credential(directory, keep=False):
    """Write a random VNC password and its obfuscated form. The protocol caps it at 8 characters."""
    credential = directory / 'credential'
    password = credential.read_text() if keep and credential.is_file() else ''
    if len(password) != 8:
        password = ''.join(secrets.choice('ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789') for _ in range(8))
    encrypted = des_encrypt(password.encode(), bytes.fromhex('e84ad660c4721ae0'))
    passwd = directory / 'vnc.passwd'
    for path, data in ((credential, password.encode()), (passwd, encrypted)):
        path.unlink(missing_ok=True)
        with os.fdopen(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), 'wb') as f: f.write(data)
    return passwd

def stop_child(child):
    if child.poll() is None:
        os.killpg(child.pid, signal.SIGTERM)
        try: child.wait(timeout=5)
        except subprocess.TimeoutExpired: os.killpg(child.pid, signal.SIGKILL); child.wait()

def session():
    if os.geteuid() != UID or os.readlink('/proc/self/ns/net') != (WORK / 'netns-id').read_text().strip():
        fail('Use the supported isolated local desktop launcher.')
    os.umask(0o077)
    lock = (WORK / 'input-method/desktop-mode.lock').open('a')
    try: fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError: fail('Another desktop is active. Save and close it first.')
    for directory in (STATE, RUNTIME, CONFIG):
        directory.mkdir(parents=True, exist_ok=True, mode=0o700)
        if directory.is_symlink() or directory.stat().st_uid != UID: fail('Unexpected desktop runtime owner')
        directory.chmod(0o700)
    old = STATE / 'session.json'
    if old.exists():
        previous = read_json(old)
        if alive(previous.get('supervisor', {}), SELF, UID): fail('A local supervisor is already running.')
    # A live orphan belongs to the existing desktop. Reject before changing
    # its credentials, authority or records; only an explicit Stop may end it.
    sock=STATE/'desktop.sock'
    if os.path.lexists(sock):
        s = sock.lstat()
        if not stat.S_ISSOCK(s.st_mode) or s.st_uid != UID: fail('Unexpected desktop socket')
        with socket.socket(socket.AF_UNIX) as probe:
            try: probe.connect(str(sock)); fail('A server still owns the existing desktop socket')
            except (ConnectionRefusedError, FileNotFoundError): pass
        sock.unlink()
    display = None
    for n in range(200,210):
        if Path('/tmp/.X'+str(n)+'-lock').exists() or Path('/tmp/.X11-unix/X'+str(n)).exists(): continue
        with socket.socket(socket.AF_UNIX) as probe:
            try: probe.bind(chr(0)+'/tmp/.X11-unix/X'+str(n)); display = ':'+str(n); break
            except OSError: pass
    if not display: fail('No free local test display is available.')
    trial = Path.home() / '.config/claude-trial-desktop'
    if not (CONFIG / 'xfce4').exists() and (trial / 'xfce4').exists():
        shutil.copytree(trial / 'xfce4', CONFIG / 'xfce4')
    for name in ('Claude', 'Codex', 'ChatGPT', 'chatgpt', 'OpenAI'):
        dest = CONFIG / name
        if (trial / name).exists() and not os.path.lexists(dest): dest.symlink_to(trial / name, target_is_directory=True)
    channels = CONFIG / 'xfce4/xfconf/xfce-perchannel-xml'; channels.mkdir(parents=True, exist_ok=True)
    (channels / 'xfwm4.xml').write_text('<?xml version="1.0"?><channel name="xfwm4" version="1.0"><property name="general" type="empty"><property name="use_compositing" type="bool" value="false"/><property name="workspace_count" type="int" value="1"/></property></channel>')
    sock=STATE/'desktop.sock'; credential=STATE/'credential'; passwd=STATE/'vnc.passwd'
    children = []
    def interrupted(signum, frame): raise KeyboardInterrupt()
    signal.signal(signal.SIGTERM, interrupted); signal.signal(signal.SIGINT, interrupted)
    try:
        authority = RUNTIME / 'Xauthority'; authority.touch(mode=0o600, exist_ok=True); authority.chmod(0o600)
        run(['/usr/bin/xauth', '-f', str(authority), 'add', display, '.', secrets.token_hex(16)])
        issue_credential(STATE)
        geometry = os.environ.get('CLAUDE_LOCAL_GEOMETRY', '1920x1080')
        if geometry not in ('1920x1080', '2560x1440'): fail('Unsupported geometry')
        env = os.environ.copy()
        env.update(DISPLAY=display, XAUTHORITY=str(authority), XDG_RUNTIME_DIR=str(RUNTIME),
                   XDG_CONFIG_HOME=str(CONFIG), XDG_CURRENT_DESKTOP='XFCE', XDG_SESSION_TYPE='x11',
                   GALLIUM_DRIVER='d3d12', GDK_BACKEND='x11', QT_QPA_PLATFORM='xcb',
                   CLAUDE_TRIAL_DISPLAY=display, CLAUDE_TRIAL_RUNTIME=str(RUNTIME), CLAUDE_LOCAL_DESKTOP='1')
        for key in ('WAYLAND_DISPLAY', 'SESSION_MANAGER', 'DBUS_SESSION_BUS_ADDRESS'): env.pop(key, None)
        with (STATE / 'desktop.log').open('a') as log:
            server = subprocess.Popen(['/usr/bin/Xtigervnc',display,'-geometry',geometry,'-depth','24',
                '-rfbport','-1','-rfbunixpath',str(sock),'-rfbunixmode','0600',
                '-SecurityTypes','VncAuth','-PasswordFile',str(passwd),'-FrameRate','60',
                '-nolisten','tcp','-auth',str(authority),'-desktop','Claude-WSL Local Desktop',
                '-MaxDisconnectionTime','0','-MaxIdleTime','0','-MaxConnectionTime','0',
                '-AcceptCutText=0','-SendCutText=0','-SetPrimary=0'],env=env,stdout=log,stderr=log,start_new_session=True)
            children.append(server)
            for _ in range(100):
                if server.poll() is not None: fail('Xvnc exited; inspect the local desktop log.')
                if sock.is_socket(): break
                time.sleep(.1)
            else: fail('Xvnc socket did not become ready.')
            xfce = subprocess.Popen(['/usr/bin/dbus-run-session','--','/usr/local/libexec/claude-trial-session'],env=env,stdout=log,stderr=log,start_new_session=True)
            children.append(xfce)
            write_json(STATE / 'session.json', {'supervisor':identity(os.getpid()),'server':identity(server.pid),
                       'xfce':identity(xfce.pid),'display':display,'geometry':geometry,'runtime':str(RUNTIME),
                       'created_at':time.time()})
            while server.poll() is None and xfce.poll() is None:
                time.sleep(.2)
    finally:
        signal.signal(signal.SIGTERM,signal.SIG_IGN); signal.signal(signal.SIGINT,signal.SIG_IGN)
        for child in reversed(children):
            try: stop_child(child)
            except ProcessLookupError: pass
        # Only this runtime's unprivileged helpers, not all processes of the user.
        tag = ('XDG_RUNTIME_DIR='+str(RUNTIME)).encode()
        for proc in Path('/proc').glob('[0-9]*'):
            try:
                if int(proc.name) != os.getpid() and proc.stat().st_uid == UID and tag in (proc / 'environ').read_bytes().split(b'\0'):
                    os.kill(int(proc.name), signal.SIGTERM)
            except OSError: pass
        for path in (sock, credential, passwd, STATE / 'session.json'): path.unlink(missing_ok=True)

def start_or_attach():
    if os.geteuid()!=UID or os.readlink('/proc/self/ns/net')!=(WORK/'netns-id').read_text().strip():
        fail('Use the supported isolated local desktop launcher.')
    os.umask(0o077)
    STATE.mkdir(mode=0o700,parents=True,exist_ok=True)
    starter_lock=(STATE/'start.lock').open('a')
    try:fcntl.flock(starter_lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    except BlockingIOError:fail('The local desktop is already starting or attaching.')
    current=session_record()
    if not current:
        with (STATE/'supervisor.log').open('ab') as log:
            child=subprocess.Popen(['/usr/bin/python3',SELF,'session-worker'],stdin=subprocess.DEVNULL,stdout=log,stderr=log,start_new_session=True,close_fds=True)
        write_json(STATE/'starting.json',identity(child.pid))
        for _ in range(100):
            current=session_record()
            if current:break
            if child.poll() is not None:fail('Desktop supervisor exited; inspect supervisor.log.')
            time.sleep(.1)
        if not current:fail('Desktop supervisor did not become ready.')
        (STATE/'starting.json').unlink(missing_ok=True)
    if os.environ.get('CLAUDE_CLIPBOARD_STDIO')!='1':
        fail('The local clipboard attachment requires its supported Windows bridge.')
    lock=(RUNTIME/'clipboard.lock').open('a')
    try:fcntl.flock(lock,fcntl.LOCK_EX|fcntl.LOCK_NB)
    except BlockingIOError:fail('A clipboard peer is already attached to the local desktop.')
    os.set_inheritable(lock.fileno(),True)
    env=os.environ.copy()
    env.update(DISPLAY=current['display'],XAUTHORITY=str(RUNTIME/'Xauthority'),XDG_RUNTIME_DIR=str(RUNTIME),GDK_BACKEND='x11')
    env.pop('WAYLAND_DISPLAY',None)
    write_json(STATE/'clipboard.json',identity(os.getpid()))
    os.execve('/usr/local/libexec/claude-clipboard-bridge',['/usr/local/libexec/claude-clipboard-bridge'],env)

def application_environment():
    if os.geteuid()!=UID or os.readlink('/proc/self/ns/net')!=(WORK/'netns-id').read_text().strip():
        fail('An isolated ordinary desktop user is required.')
    current=session_record()
    if not current:
        if os.environ.get('CLAUDE_LOCAL_DESKTOP')=='1':fail('The local desktop is not ready; refusing to open outside it.')
        for name,key in [('starting.json',None),('session.json','supervisor')]:
            try:
                record=read_json(STATE/name)
                if key:record=record[key]
                if alive(record,SELF,UID):fail('The local desktop is starting or needs recovery; retry shortly.')
            except (OSError,ValueError,KeyError):pass
        raise SystemExit(20)
    candidates=[]
    for proc in Path('/proc').glob('[0-9]*'):
        try:
            if proc.stat().st_uid!=UID:continue
            if (proc/'cmdline').read_bytes().split(b'\0')[:2]!=[b'/bin/bash',b'/usr/local/libexec/claude-trial-session']:continue
            before=proc_start(int(proc.name))
            values=dict(x.split('=',1) for x in (proc/'environ').read_bytes().decode().split('\0') if '=' in x)
            if values.get('DISPLAY')!=current['display'] or values.get('XDG_RUNTIME_DIR')!=str(RUNTIME):continue
            if values.get('XAUTHORITY')!=str(RUNTIME/'Xauthority') or values.get('XDG_CONFIG_HOME')!=str(CONFIG):continue
            if os.readlink(proc/'ns/net')!=(WORK/'netns-id').read_text().strip():continue
            address=values.get('DBUS_SESSION_BUS_ADDRESS','')
            if not address.startswith('unix:'):continue
            location=dict(x.split('=',1) for x in address[5:].split(',') if '=' in x)
            endpoint=unquote(location['path']) if 'path' in location else chr(0)+unquote(location['abstract'])
            with socket.socket(socket.AF_UNIX) as peer:
                peer.settimeout(1);peer.connect(endpoint)
                if struct.unpack('3i',peer.getsockopt(socket.SOL_SOCKET,socket.SO_PEERCRED,12))[1]!=UID:continue
            if proc_start(int(proc.name))!=before:continue
            keys=('DISPLAY','XAUTHORITY','XDG_RUNTIME_DIR','XDG_CONFIG_HOME','DBUS_SESSION_BUS_ADDRESS','CLAUDE_TRIAL_DISPLAY','CLAUDE_TRIAL_RUNTIME','CLAUDE_TRIAL_BUS')
            candidates.append({k:values[k] for k in keys if k in values})
        except (OSError,ValueError,KeyError,UnicodeError):continue
    if len(candidates)!=1:fail('The local desktop application target could not be verified.')
    return candidates[0]

def app_exec(arguments):
    if not arguments or arguments[0] not in ('claude','codex'):fail('Unknown desktop application.')
    role,*extra=arguments
    for argument in extra:
        if not (argument.startswith('/') or argument.startswith('file://') or argument.startswith(role+'://')):
            fail('Only local paths and application links are accepted.')
    env=os.environ.copy();env.update(application_environment())
    env.update(GALLIUM_DRIVER='d3d12',GDK_BACKEND='x11',XDG_CURRENT_DESKTOP='XFCE',XDG_SESSION_TYPE='x11',ELECTRON_OZONE_PLATFORM_HINT='x11')
    env.pop('WAYLAND_DISPLAY',None);env.pop('SESSION_MANAGER',None)
    executable='/usr/lib/claude-desktop/claude-desktop' if role=='claude' else '/usr/bin/chatgpt'
    storage = ['--password-store=basic'] if role == 'claude' else []
    os.execve(executable,[executable,*storage,'--ozone-platform=x11','--proxy-server=http://127.0.0.1:3128','--proxy-bypass-list=localhost;127.0.0.1;[::1]',*extra],env)

def root_log(name):
    if name not in ('relay-worker.log','rdp-worker.log','watchdog.log'):fail('Unexpected worker log name')
    fd=os.open(CONTROL/name,os.O_WRONLY|os.O_CREAT|os.O_APPEND|os.O_NOFOLLOW,0o600)
    info=os.fstat(fd)
    if info.st_uid!=0 or not stat.S_ISREG(info.st_mode):
        os.close(fd);fail('Unexpected root worker log owner or type')
    os.fchmod(fd,0o600)
    return os.fdopen(fd,'ab')

def worker(name, user, args):
    log = root_log(name+'-worker.log')
    account=pwd.getpwnam(user)
    env=os.environ.copy();env.update(HOME=account.pw_dir,USER=user,LOGNAME=user)
    child = subprocess.Popen(['/usr/bin/setpriv','--reuid='+user,'--regid='+user,'--init-groups',
        '--no-new-privs','--bounding-set=-all','--inh-caps=-all','--ambient-caps=-all',*args],
        stdin=subprocess.DEVNULL,stdout=log,stderr=log,start_new_session=True,close_fds=True,env=env)
    time.sleep(.5)
    if child.poll() is not None: fail(name+' transport worker exited. Inspect its local log.')
    result = identity(child.pid); result.update(expected=args[0],uid=account.pw_uid)
    return result

def worker_alive(record):
    return alive(record,record.get('expected','/usr/sbin/runuser'),record.get('uid'))

def stop_worker(record):
    if not worker_alive(record): return
    pid = record['pid']; os.killpg(pid, signal.SIGTERM)
    for _ in range(30):
        if not worker_alive(record): return
        time.sleep(.1)
    if worker_alive(record): os.killpg(pid,signal.SIGKILL)

def local_stop(stop_session=True):
    owned = owned_state()
    failure=None
    try:
        if owned:
            watcher = owned.get('watchdog', {})
            if alive(watcher, 'local-watchdog', 0) and watcher['pid'] != os.getppid():
                os.kill(watcher['pid'], signal.SIGTERM)
            for name in ('rdp','relay'): stop_worker(owned.get(name,{}))
            if not owned.get('feature_was_enabled'):
                run([GUARD,'local-remote-policy','off'], timeout=30)
                OWNER.unlink(missing_ok=True)
            (CONTROL / 'state.json').unlink(missing_ok=True)
    except Exception as error:
        failure=error
    finally:
        if stop_session: stop_desktop_processes()
    if failure:raise failure
    return status()

def stop_desktop_processes():
    records=[]
    try:records.append(read_json(STATE/'session.json'))
    except (OSError,ValueError):pass
    try:records.append({'supervisor':read_json(STATE/'starting.json')})
    except (OSError,ValueError):pass
    netns=(WORK/'netns-id').read_text().strip()
    for record in records:
        supervisor=record.get('supervisor',{})
        if alive(supervisor,SELF,UID) and os.readlink(Path('/proc')/str(supervisor['pid'])/'ns/net')==netns:
            os.kill(supervisor['pid'],signal.SIGTERM)
            for _ in range(60):
                if not alive(supervisor,SELF,UID):break
                time.sleep(.1)
        for key,executable,marker in [('xfce','/usr/bin/dbus-run-session','/usr/local/libexec/claude-trial-session'),('server','/usr/bin/Xtigervnc',str(STATE/'desktop.sock'))]:
            child=record.get(key,{})
            if not alive(child,executable,UID):continue
            proc=Path('/proc')/str(child['pid'])
            try:
                if os.readlink(proc/'ns/net')==netns and marker.encode() in (proc/'cmdline').read_bytes():
                    os.killpg(child['pid'],signal.SIGTERM)
                    for _ in range(30):
                        if not alive(child,executable,UID):break
                        time.sleep(.1)
                    if alive(child,executable,UID):os.killpg(child['pid'],signal.SIGKILL)
            except (OSError,ProcessLookupError):pass
    # Clean only surviving helpers of this exact private runtime, even after supervisor failure.
    tag=('XDG_RUNTIME_DIR='+str(RUNTIME)).encode()
    for proc in Path('/proc').glob('[0-9]*'):
        try:
            if proc.stat().st_uid!=UID or os.readlink(proc/'ns/net')!=netns:continue
            before=proc_start(int(proc.name))
            if tag in (proc/'environ').read_bytes().split(b'\0') and proc_start(int(proc.name))==before:
                os.kill(int(proc.name),signal.SIGTERM)
        except (OSError,ValueError):pass
    for name in ('credential','vnc.passwd','desktop.sock','session.json','starting.json','clipboard.json'):
        path=STATE/name
        try:
            if path.lstat().st_uid==UID:path.unlink()
        except FileNotFoundError:pass

def ensure_watchdog(owned):
    if alive(owned.get('watchdog',{}), 'local-watchdog', 0): return
    with root_log('watchdog.log') as log:
        watcher = subprocess.Popen(['/usr/bin/python3',SELF,'local-watchdog'],stdin=subprocess.DEVNULL,stdout=log,stderr=log,start_new_session=True,close_fds=True)
    owned['watchdog'] = identity(watcher.pid)
    write_json(CONTROL/'state.json',owned)

def local_start():
    preflight(); current = session_record()
    if not current: fail('Start the isolated local desktop session first.')
    previous = owned_state()
    if previous:
        if worker_alive(previous.get('rdp',{})) and worker_alive(previous.get('relay',{})):
            if not OWNER.exists():
                write_json(OWNER,{'owner':'claude-local-desktop-v1','boot_id':Path('/proc/sys/kernel/random/boot_id').read_text().strip(),'feature_was_enabled':previous['feature_was_enabled']})
            ensure_watchdog(previous)
            return status()
        fail('A stale transport transaction exists. Use local-stop before restarting.')
    if not gate().get('open'): fail('The network gate is closed; no transport was opened.')
    gateway,address = routes()
    owned = {'feature_was_enabled': FEATURE.exists(), 'session':current['supervisor'], 'gateway':gateway, 'wsl_ip':address}
    write_json(CONTROL / 'state.json',owned)
    try:
        write_json(OWNER,{'owner':'claude-local-desktop-v1','boot_id':Path('/proc/sys/kernel/random/boot_id').read_text().strip(),'feature_was_enabled':owned['feature_was_enabled']})
        run([GUARD,'local-remote-policy','on'], timeout=30)
        if not gate().get('open'): fail('Fixed egress verification failed after the narrow desktop policy update.')
        runtime = Path('/run/xrdp'); runtime.mkdir(exist_ok=True)
        account = pwd.getpwnam('xrdp'); os.chown(runtime,account.pw_uid,account.pw_gid); runtime.chmod(0o750)
        CONTROL.chmod(0o750); os.chown(CONTROL,0,account.pw_gid)
        logdir = Path('/var/log/claude-local-desktop'); logdir.mkdir(mode=0o750,exist_ok=True); os.chown(logdir,account.pw_uid,account.pw_gid)
        ini = CONTROL / 'xrdp.ini'
        ini.write_text(f'''[Globals]
ini_version=1
fork=true
port=tcp://{address}:3390
use_vsock=false
tcp_nodelay=true
tcp_keepalive=true
security_layer=tls
crypt_level=high
certificate=/etc/claude-remote-desktop/cert.pem
key_file=/etc/claude-remote-desktop/key.pem
ssl_protocols=TLSv1.2, TLSv1.3
autorun=Desktop
allow_channels=true
allow_multimon=false
bitmap_cache=true
bitmap_compression=true
bulk_compression=true
max_bpp=24
new_cursors=true
use_fastpath=both
require_credentials=false
[Logging]
LogFile=/var/log/claude-local-desktop/xrdp.log
LogLevel=WARNING
EnableSyslog=false
[Channels]
rdpdr=false
rdpsnd=false
drdynvc=false
cliprdr=false
rail=false
xrdpvr=false
[Desktop]
name=Claude-WSL Local Desktop
lib=libvnc.so
ip=127.0.0.1
port=59191
username=ask
password=ask
''')
        ini.chmod(0o640); os.chown(ini,0,account.pw_gid)
        owned['relay'] = worker('relay','claude',['/usr/bin/socat','TCP4-LISTEN:59191,bind=127.0.0.1,reuseaddr,fork','UNIX-CONNECT:'+str(STATE/'desktop.sock')]); write_json(CONTROL/'state.json',owned)
        owned['rdp'] = worker('rdp','xrdp',['/usr/sbin/xrdp','--nodaemon','--config',str(ini)]); write_json(CONTROL/'state.json',owned)
        ensure_watchdog(owned)
        # Verify the child executable in each worker group, not the runuser parent's argv alone.
        return status()
    except BaseException:
        local_stop(stop_session=False)
        raise

def main():
    operation = sys.argv[1] if len(sys.argv)>1 else 'local-status'
    if operation == 'session': return start_or_attach()
    if operation == 'session-worker': return session()
    if operation == 'app-env': print(json.dumps(application_environment())); return
    if operation == 'app-check': application_environment(); return
    if operation == 'app-exec': return app_exec(sys.argv[2:])
    if os.geteuid() != 0: fail('Local desktop management requires root.')
    if operation == 'local-watchdog':
        while True:
            time.sleep(2)
            owned = owned_state()
            if not owned: return
            if not session_record() or any(not worker_alive(owned.get(name,{})) for name in ('rdp','relay')):
                # Loss of health metadata must never terminate user applications.
                subprocess.run(['/usr/bin/python3',SELF,'local-transport-stop'],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL,timeout=40)
                return
    CONTROL.mkdir(mode=0o750, exist_ok=True)
    lock = (CONTROL / 'control.lock').open('a'); fcntl.flock(lock, fcntl.LOCK_EX)
    if operation in ('local-preflight','local-start','local-stop'): reconcile_owner()
    if operation == 'local-preflight': data=preflight()
    elif operation == 'local-status': data=status()
    elif operation == 'local-start': data=local_start()
    elif operation == 'local-stop': data=local_stop()
    elif operation == 'local-transport-stop': data=local_stop(stop_session=False)
    elif operation == 'local-credential':
        if not session_record(): fail('No local desktop session is active.')
        secret = STATE/'credential'
        fd = os.open(secret, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        try:
            s = os.fstat(fd)
            if not stat.S_ISREG(s.st_mode) or s.st_uid != UID or stat.S_IMODE(s.st_mode)!=0o600 or s.st_size!=8: fail('Invalid credential file')
            value = os.read(fd,9).decode('ascii')
            if len(value)!=8 or not value.isalnum(): fail('Invalid credential encoding')
            data={'password':value}
        finally: os.close(fd)
    else: fail('Unsupported local desktop operation.')
    print(json.dumps(data))

if __name__ == '__main__':
    try: main()
    except KeyboardInterrupt: pass
    except Exception as error:
        print(str(error),file=sys.stderr);sys.exit(1)
