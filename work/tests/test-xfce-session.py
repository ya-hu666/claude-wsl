"""Run with Linux Python. Exercise real locks without opening a desktop."""
import fcntl
import os
from pathlib import Path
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
    script = root / 'launcher'
    script.write_text(source)
    for name, command in {
        'xauth': 'pass',
        'Xephyr': """import socket, sys, time
sock = socket.socket(socket.AF_UNIX)
sock.bind('\\0' + __file__.rsplit('/', 1)[0] + '/.X11-unix/X' + sys.argv[1][1:])
sock.listen()
time.sleep(20)""",
        'dbus-run-session': 'import time; time.sleep(20)',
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
    for _ in range(2):
        with subprocess.Popen(args, env=env) as child:
            try:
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
                previous = token
            finally:
                if child.poll() is None:
                    child.terminate()
    (root / 'dbus-run-session').write_text('#!/usr/bin/python3\nraise SystemExit(1)\n')
    assert 'Xfce session exited unexpectedly' in attempt().stderr
    assert not ready.exists()
print('Xfce session checks passed')
