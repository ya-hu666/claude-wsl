#!/usr/bin/python3
"""Keep launches from the nested Xfce desktop on its own display and Fcitx bus."""
import os
from pathlib import Path
import re
import subprocess
import sys

HOME = Path.home()
PROC = Path('/proc')
STATE = Path('/run/claude-workspace')
RUNTIME = STATE / 'input-method/trial-desktop'
CONFIG = HOME / '.config/claude-trial-desktop'
PROFILE = HOME / '.mozilla/claude-workspace'
FIREFOX = '/opt/firefox/firefox'
CLAUDE = '/usr/lib/claude-desktop/claude-desktop'
BROWSER = '/usr/local/bin/claude-browser'
DESKTOP = '/usr/local/bin/claude-desktop'
FILES = '/usr/local/bin/claude-files'
APPS = {BROWSER: 'Firefox', DESKTOP: 'Claude'}


def prepare():
    env = os.environ
    display = env.get('CLAUDE_TRIAL_DISPLAY', '')
    bus = env.get('CLAUDE_TRIAL_BUS') or env.get('DBUS_SESSION_BUS_ADDRESS', '')
    if (os.geteuid() == 0 or env.get('CLAUDE_XFCE_TRIAL') != '1'
            or os.readlink('/proc/self/ns/net') != (STATE / 'netns-id').read_text().strip()
            or not re.fullmatch(r':(?:9[0-9]|10[0-9])', display)
            or env.get('CLAUDE_TRIAL_RUNTIME') != str(RUNTIME)
            or env.get('XAUTHORITY') != str(RUNTIME / 'Xauthority')
            or env.get('XDG_CONFIG_HOME') != str(CONFIG) or not bus.startswith('unix:')
            or bus == 'unix:path=/run/claude-workspace/input-method/bus'):
        raise SystemExit('The original Xfce session is unavailable.')
    env.update(DISPLAY=display, XDG_RUNTIME_DIR=str(RUNTIME), DBUS_SESSION_BUS_ADDRESS=bus,
               GDK_BACKEND='x11', QT_QPA_PLATFORM='xcb', GTK_IM_MODULE='fcitx',
               QT_IM_MODULE='fcitx', XMODIFIERS='@im=fcitx', MOZ_ENABLE_WAYLAND='0',
               ELECTRON_OZONE_PLATFORM_HINT='x11', XDG_CURRENT_DESKTOP='XFCE')
    env.pop('WAYLAND_DISPLAY', None)
    env.pop('SESSION_MANAGER', None)


def conflict(app):
    # Only a main process in this user's isolated namespace and using the
    # requested profile can intercept a launch. Ignore helpers and test profiles.
    binary = FIREFOX if app == BROWSER else CLAUDE
    namespace = os.readlink('/proc/self/ns/net')
    for proc in PROC.glob('[0-9]*'):
        try:
            if proc.stat().st_uid != os.getuid() or os.readlink(proc / 'ns/net') != namespace:
                continue
            if os.readlink(proc / 'exe') not in (binary, binary + '-bin'):
                continue
            start = (proc / 'stat').read_text().rsplit(')', 1)[1].split()[19]
            argv = (proc / 'cmdline').read_bytes().decode().rstrip('\0').split('\0')
            if any(a in ('-headless', '--headless', '-contentproc') or a.startswith('--type=') for a in argv):
                continue
            env = dict(item.split('=', 1) for item in (proc / 'environ').read_bytes().decode().split('\0') if '=' in item)
            if not env.get('DISPLAY') or env['DISPLAY'] == os.environ['DISPLAY']:
                continue
            if app == BROWSER:
                if '--profile' not in argv or argv[argv.index('--profile') + 1] != str(PROFILE):
                    continue
            else:
                # A separate XDG tree alone is not a conflict. Check for an
                # external process actually holding the target Electron profile.
                target = CONFIG / 'Claude'
                override = next((a.split('=', 1)[1] for a in argv if a.startswith('--user-data-dir=')), None)
                profile = Path(override) if override else Path(env.get('XDG_CONFIG_HOME') or HOME / '.config') / 'Claude'
                if profile.resolve() != target.resolve():
                    lock = target / 'SingletonLock'
                    if not lock.is_symlink() or not os.readlink(lock).endswith('-' + proc.name):
                        continue
            if (proc / 'stat').read_text().rsplit(')', 1)[1].split()[19] == start:
                return True
        except (OSError, UnicodeError, ValueError, IndexError, RuntimeError):
            continue
    return False


def retry(app):
    import gi
    gi.require_version('Gtk', '3.0')
    from gi.repository import Gtk
    dialog = Gtk.MessageDialog(buttons=Gtk.ButtonsType.NONE, message_type=Gtk.MessageType.INFO,
                               text=f'{APPS[app]} 已在 Xfce 桌面外运行')
    dialog.format_secondary_text('请先保存工作并完全退出桌面外的 Linux 应用，再点“重试”。取消会保留原窗口。')
    dialog.add_button('取消', Gtk.ResponseType.CANCEL)
    dialog.add_button('重试', Gtk.ResponseType.OK)
    try:
        while dialog.run() == Gtk.ResponseType.OK:
            if not conflict(app):
                return True
            dialog.format_secondary_text(f'{APPS[app]} 仍在运行。请完全退出后再重试。')
        return False
    finally:
        dialog.destroy()


def command(app, args):
    if app == BROWSER:
        return [FIREFOX, '--profile', str(PROFILE), *args]
    if app == DESKTOP:
        if any(not value.startswith(('claude://', 'file://', '/')) for value in args):
            raise SystemExit('Only local files and Claude application links are accepted.')
        return [CLAUDE, '--password-store=basic', '--ozone-platform=x11', '--proxy-server=http://127.0.0.1:3128',
                '--proxy-bypass-list=localhost;127.0.0.1;[::1]', *args]
    if app == FILES:
        if not args:
            (HOME / 'Downloads').mkdir(exist_ok=True)
        return ['/usr/bin/thunar', *(args or [str(HOME / 'Downloads')])]
    return [app, *args]


def launch(commands):
    prepare()
    # Keep unrelated viewers working while the user resolves a conflict.
    pending = {}
    children = []
    cancelled = False
    for app, *args in commands:
        argv = command(app, args)
        if app in APPS and (app in pending or conflict(app)):
            pending.setdefault(app, []).append(argv)
        elif len(commands) == 1:
            os.execv(argv[0], argv)
        else:
            children.append(subprocess.Popen(argv))
    for app, items in pending.items():
        if not retry(app):
            cancelled = True
            continue
        for argv in items:
            children.append(subprocess.Popen(argv))
    statuses = [child.wait() for child in children]
    raise SystemExit(int(cancelled or any(statuses)))


if __name__ == '__main__':
    if len(sys.argv) < 2 or sys.argv[1] not in (*APPS, FILES):
        raise SystemExit('Unknown desktop application.')
    launch([sys.argv[1:]])
