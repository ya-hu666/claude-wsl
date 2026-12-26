"""Interactive paste tests use a private tmux socket, X server, bus and home."""
import ctypes as C
import os
from pathlib import Path
import pty
import runpy
import secrets
import subprocess as sp
import sys
import tempfile
import time

LINUX = Path(__file__).resolve().parents[1] / 'linux'


def wait(check):
    for _ in range(120):
        if check():
            return
        time.sleep(.05)
    raise AssertionError('Timed out waiting for test window or pane')


def terminal():
    module = runpy.run_path(str(LINUX / 'claude-clipboard-files'))
    token = secrets.token_hex(16)
    tmux = ['tmux', '-L', 'cw-' + token]
    Path('.bashrc').write_text("PS1='claude-wsl:\\w\\$ '\n")
    pid, fd = pty.fork()
    if not pid:
        os.environ['TERM'] = 'xterm-256color'
        os.execvp('bash', ['bash', str(LINUX / 'claude-clipboard-terminal'), token, '/bin/bash', '-i'])
    def pane():
        return sp.run(tmux + ['capture-pane', '-p'], capture_output=True).stdout.strip()
    try:
        wait(lambda: pane().endswith(b'claude-wsl:~$'))
        os.set_blocking(fd, False)
        title_bytes = bytearray()
        def title_ready():
            try:
                title_bytes.extend(os.read(fd, 65536))
            except BlockingIOError:
                pass
            return f'Claude-WSL [{token}]'.encode() in title_bytes
        wait(title_ready)
        state = module['terminal_state'](token)
        module['paste_terminal'](state, ["/tmp/a b'$", '/tmp/sample'])
        wait(lambda: pane().endswith(b'/tmp/sample'))
        assert b'/tmp/a b' in pane() and b'command not found' not in pane()
        os.write(fd, b'\x15read -rs -p "Password: " x\n')
        wait(lambda: pane().endswith(b'Password:'))
        try:
            module['paste_terminal'](state, ['/tmp/rejected'])
        except ValueError:
            pass
        else:
            raise AssertionError('password input accepted a file')
    finally:
        sp.run(tmux + ['kill-server'], stderr=sp.DEVNULL)
        os.close(fd)
        os.waitpid(pid, 0)


def graphical():
    target = runpy.run_path(str(LINUX / 'claude-clipboard-target'))
    display = target['Display']()
    x = display.x
    folder = Path.home() / 'paste-target'
    folder.mkdir()
    file = Path.home() / '测试 sample.txt'
    file.write_bytes(b'abc')
    directory = Path.home() / 'folder'
    directory.mkdir()
    (directory / 'child').write_bytes(b'x')
    def focus_manager():
        root, parent, children, count = C.c_ulong(), C.c_ulong(), C.POINTER(C.c_ulong)(), C.c_uint()
        x.XQueryTree(display.d, display.root, C.byref(root), C.byref(parent), C.byref(children), C.byref(count))
        try:
            for window in children[:count.value]:
                if 'paste-target' in (display.prop(window, '_NET_WM_NAME') or ''):
                    x.XSetInputFocus(display.d, window, 2, 0)
                    x.XSync(display.d, 0)
                    return True
        finally:
            if children:
                x.XFree(children)
    with sp.Popen(['thunar', '--daemon']) as manager:
        try:
            time.sleep(.4)
            sp.run(['thunar', str(folder)], timeout=5, check=True)
            wait(focus_manager)
            before = display.focus()
            assert before[3].lower() == 'thunar'
            def active():
                return display.focus() == before
            def address():
                return target['manager_folder'](display, active)
            assert address() == folder
            import io
            record = runpy.run_path(str(Path(__file__).with_name('test-clipboard-files.py')))['record']
            data = record(0, file.name, file.read_bytes()) + record(1, 'folder') + record(1, 'folder/child', b'x')
            module = runpy.run_path(str(LINUX / 'claude-clipboard-files'))
            module['store'](io.BytesIO(data + b'E\n'), Path.home(), folder,
                            '20261226-100000-' + 'a'*32, 2, lambda: address() == folder)
            assert (folder / file.name).read_bytes() == b'abc'
            assert (folder / 'folder/child').read_bytes() == b'x'
            assert file.exists() and directory.exists()
            try:
                target['manager_folder'](display, lambda: False)
            except ValueError:
                pass
            else:
                raise AssertionError('accepted a paste after focus changed')
        finally:
            manager.terminate()


def remote_desktop():
    """Resolve the active Xtigervnc desktop via its private Xauthority."""
    import shutil
    module = runpy.run_path(str(LINUX / 'claude-clipboard-target'))
    runtime = Path.home() / 'local-desktop'
    runtime.mkdir(mode=0o700)
    authority = runtime / 'Xauthority'
    shutil.copyfile(os.environ['XAUTHORITY'], authority)
    module['configure'].__globals__['RUNTIME'] = Path.home()
    env = dict(os.environ, XDG_RUNTIME_DIR=str(runtime), XAUTHORITY=str(authority))
    display = module['Display']()
    saved = os.environ.copy()
    with sp.Popen(['xfwm4', '--compositor=off'], env=env) as wm, sp.Popen(
            ['xfdesktop', '--disable-wm-check'], env=env) as desktop:
        try:
            xt = C.CDLL('libXtst.so.6')
            def ready():
                xt.XTestFakeMotionEvent(display.d, -1, 800, 600, 0)
                for state in (1, 0):
                    xt.XTestFakeButtonEvent(display.d, 1, state, 0)
                display.x.XSync(display.d, 0)
                time.sleep(.08)
                try:
                    return display.focus()[3] == 'xfdesktop'
                except (ValueError, OSError):
                    return False
            time.sleep(.6)
            wait(ready)
            active = module['Target']('remote')
            assert active.kind == 'desktop' and active.current()
            assert os.environ['XAUTHORITY'] == str(authority)
            assert os.environ['DISPLAY'] == saved['DISPLAY']
        finally:
            wm.terminate()
            desktop.terminate()
            os.environ.update(saved)


def attachment():
    import gi
    gi.require_version('Gtk', '3.0')
    gi.require_version('Gdk', '3.0')
    from gi.repository import Gtk, Gdk
    target = runpy.run_path(str(LINUX / 'claude-clipboard-target'))
    display = target['Display']()
    window = Gtk.Window(title='Local attachments')
    received = []
    def on_key(widget, event):
        if event.keyval == Gdk.KEY_v and event.state & Gdk.ModifierType.CONTROL_MASK:
            clipboard = Gtk.Clipboard.get(Gdk.SELECTION_CLIPBOARD)
            clipboard.request_uris(lambda clip, uris, data: received.extend(uris), None)
            return True
        return False
    window.connect('key-press-event', on_key)
    window.show_all()
    Gdk.Display.get_default().sync()
    from gi.repository import GdkX11
    xid = GdkX11.X11Window.get_xid(window.get_window())
    display.x.XSetInputFocus(display.d, xid, 2, 0)
    display.x.XSync(display.d, 0)
    before = display.focus()
    assert before[-1] == 'Local attachments'
    paths = [Path.home() / '测试 sample.txt', Path.home() / 'folder']
    target['serve_files'](display, lambda: display.focus() == before, paths)
    assert received == [p.as_uri() for p in paths]
    window.destroy()


def main():
    if os.geteuid() == 0:
        raise SystemExit('Use an unprivileged test account')
    with tempfile.TemporaryDirectory() as tmp:
        name = ':' + str(2000 + secrets.randbelow(20000))
        env = dict(HOME=tmp, PATH='/usr/bin:/bin', XDG_RUNTIME_DIR=tmp, LANG='C.UTF-8', DISPLAY=name,
                   XAUTHORITY=tmp + '/auth', NO_AT_BRIDGE='1', GDK_BACKEND='x11')
        Path(env['XAUTHORITY']).touch(mode=0o600)
        sp.run(['xauth', '-f', env['XAUTHORITY'], 'add', name, '.', secrets.token_hex(16)], check=True, env=env)
        with sp.Popen(['Xtigervnc', name, '-geometry', '1024x768', '-depth', '24', '-rfbport', '-1',
                       '-rfbunixpath', tmp + '/vnc', '-rfbunixmode', '0600', '-nolisten', 'tcp',
                       '-auth', env['XAUTHORITY'], '-AcceptCutText=0', '-SendCutText=0'],
                      env=env, stdout=sp.DEVNULL, stderr=sp.DEVNULL) as server:
            try:
                wait(lambda: Path(tmp, 'vnc').is_socket() and server.poll() is None)
                sp.run(['dbus-run-session', '--', sys.executable, '-B', str(Path(__file__).resolve()), '--inside'],
                       cwd=tmp, env=env, timeout=30, check=True)
            finally:
                server.terminate()


if __name__ == '__main__':
    if sys.argv[1:] == ['--inside']:
        if (Path.cwd() != Path.home() or not (Path.home() / 'vnc').is_socket()
                or Path(os.environ['XAUTHORITY']) != Path.home() / 'auth'
                or not os.environ['DISPLAY'][1:].isdigit() or int(os.environ['DISPLAY'][1:]) < 2000):
            raise SystemExit('Use the private test display')
        terminal()
        graphical()
        remote_desktop()
        attachment()
        print('Private terminal, password rejection, remote desktop selection, Thunar and GTK passed')
    else:
        main()
