"""Run with Linux Python. Exercise real locks without opening a desktop."""
import fcntl
import json
import os
from pathlib import Path
import select
import socket
import subprocess
import sys
import tempfile
import time

source = Path('work/linux/claude-trial-desktop').read_text()
compile(source, 'claude-trial-desktop', 'exec')
with tempfile.TemporaryDirectory() as folder:
    root = Path(folder)
    base = root / 'input-method'
    base.mkdir()
    (root / 'netns-id').write_text(os.readlink('/proc/self/ns/net'))
    # Keep every test artifact and abstract socket out of the live session.
    source = source.replace('/run/claude-workspace', folder).replace('os.geteuid() == 0 or ', '')
    source = source.replace('/tmp/.X', folder + '/.X')
    source = source.replace('/usr/local/libexec/claude-clipboard-bridge', folder + '/legacy-bridge')
    script = root / 'launcher'
    script.write_text(source)
    for name, command in {
        'xauth': 'pass',
        'legacy-bridge': 'import json; print(json.dumps(dict(kind="ready")), flush=True); raise SystemExit(1)',
        'Xephyr': """import os, pathlib, socket, sys, time
mode = os.getenv('TEST_EXIT')
if mode == 'early':
    sys.exit(17)
sock = socket.socket(socket.AF_UNIX)
sock.bind('\\0' + __file__.rsplit('/', 1)[0] + '/.X11-unix/X' + sys.argv[1][1:])
sock.listen()
if mode:
    ready = pathlib.Path(__file__).parent / 'input-method/trial-desktop/ready'
    deadline = time.monotonic() + 3
    while not ready.exists():
        assert time.monotonic() < deadline
        time.sleep(.02)
    if mode == 'signal':
        os.kill(os.getpid(), 15)
    sys.exit(int(mode))
time.sleep(20)""",
        'dbus-run-session': """import os,time,pathlib,sys
assert os.environ['CLAUDE_XFCE_TRIAL'] == '1'
assert 'CLAUDE_KEYRING_STDIN' not in os.environ
if '--unlock' in sys.argv:
    assert sys.stdin.buffer.read() == b'fixture-secret'
time.sleep(.45)
pathlib.Path(os.environ["XDG_RUNTIME_DIR"], "mapped").touch()
time.sleep(20)""",
    }.items():
        binary = root / name
        binary.write_text('#!/usr/bin/python3\n' + command + '\n')
        binary.chmod(0o700)
    args = [sys.executable, str(script)]
    env = {'HOME': folder, 'PATH': folder}
    def attempt():
        return subprocess.run(args, env=env, capture_output=True, text=True, timeout=4)

    with (base / 'desktop-mode.lock').open('a') as other:
        fcntl.flock(other, fcntl.LOCK_EX)
        result = attempt()
        assert result.returncode == 1 and 'Another desktop mode' in result.stderr, result

    runtime = base / 'trial-desktop'
    ready = runtime / 'ready'
    previous = '0' * 32
    desktop = root / 'Desktop'
    desktop.mkdir()
    (desktop / 'trial-claude.desktop').write_text('custom')
    (desktop / '桌面使用说明.txt').write_text('mine')
    for count in range(3):
        trial = dict(env, CLAUDE_CLIPBOARD_STDIO='1')
        if count:
            trial['CLAUDE_CLIPBOARD_MODE'] = 'attach-v1'
        if count == 2:
            trial['CLAUDE_KEYRING_STDIN'] = '1'
        with subprocess.Popen(args, env=trial, stdin=subprocess.PIPE, stdout=subprocess.PIPE) as child:
            try:
                assert select.select([child.stdout], [], [], 4)[0]
                greeting = json.loads(child.stdout.readline())
                if count == 2:
                    assert greeting == {'kind': 'keyring-v1'}
                    child.stdin.write(b'fixture-secret')
                    child.stdin.close()
                    greeting = json.loads(child.stdout.readline())
                assert not ready.exists()
                if count:
                    assert greeting['kind'] == 'session'
                    endpoint = '\0claude-trial-' + greeting['id']

                    def connect():
                        client = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
                        client.settimeout(3)
                        client.connect(endpoint)
                        return client

                    with connect() as first:
                        display = first.recv(16)
                        assert display.startswith(b':')
                        with connect() as duplicate:
                            assert duplicate.recv(16) == b''
                    # Losing a clipboard process leaves the original server up.
                    with connect() as retry:
                        assert retry.recv(16) == display
                    assert child.poll() is None
                else:
                    assert greeting == {'kind': 'ready'}
                for _ in range(240):
                    if ready.exists() and ready.stat().st_size:
                        break
                    assert child.poll() is None
                    time.sleep(.05)
                token = ready.read_text().strip()
                assert len(token) == 32 and token != previous
                stale = runtime / ('close-' + previous)
                stale.mkdir()
                time.sleep(.3)
                assert attempt().returncode == 73
                assert child.poll() is None
                stale.rmdir()
                (runtime / ('close-' + token)).mkdir()
                assert child.wait(timeout=4) == 0
                assert not ready.exists()
                assert not (runtime / 'xfce-status').exists()
                assert (desktop / 'trial-claude.desktop').read_text() == 'custom'
                assert not (desktop / 'trial-firefox.desktop').exists()
                assert (desktop / '桌面使用说明.txt').read_text() == 'mine'
                if count:
                    assert json.loads(child.stdout.readline()) == {'kind': 'closing'}
                    try:
                        connect()
                    except ConnectionRefusedError:
                        pass
                    else:
                        raise AssertionError('old session still accepts clipboard attachments')
                previous = token
            finally:
                if child.poll() is None:
                    child.terminate()
    trial.pop('CLAUDE_KEYRING_STDIN')
    assert 'fixture-secret' not in (runtime / 'desktop.log').read_text()
    # Force all listener creation attempts to fail. The desktop still maps
    # and accepts a session-specific close request.
    script.write_text(source.replace("candidate.bind(", "raise OSError(); candidate.bind("))
    with subprocess.Popen(args, env=trial, stdout=subprocess.PIPE) as child:
        try:
            assert select.select([child.stdout], [], [], 6)[0]
            assert json.loads(child.stdout.readline()) == {'kind': 'unavailable'}
            for _ in range(40):
                if (runtime / 'xfce-status').exists() and ready.exists():
                    break
                time.sleep(.05)
            assert (runtime / 'xfce-status').read_text() == 'ready offline'
            (runtime / ('close-' + ready.read_text().strip())).mkdir()
            assert child.wait(timeout=4) == 0
        finally:
            if child.poll() is None:
                child.terminate()
    script.write_text(source)
    log = runtime / 'desktop.log'
    for mode, expected, detail in [
        ('early', 1, 'before ready: exit code 17'),
        ('73', 74, 'after ready: exit code 73'),
        ('signal', 74, 'after ready: signal 15 (SIGTERM)'),
        ('0', 0, None),
    ]:
        offset = log.stat().st_size
        result = subprocess.run(args, env=dict(env, TEST_EXIT=mode), capture_output=True, text=True, timeout=6)
        assert result.returncode == expected, result
        assert not ready.exists()
        for output in (result.stderr, log.read_bytes()[offset:].decode()):
            if detail:
                assert 'Xephyr exited unexpectedly ' + detail in output, output
            else:
                assert 'unexpectedly' not in output, output

    script.write_text(source)
    (root / 'dbus-run-session').write_text('#!/usr/bin/python3\nraise SystemExit(1)\n')
    assert 'Xfce session exited unexpectedly' in attempt().stderr
    assert not ready.exists()
print('Xfce session checks passed')
