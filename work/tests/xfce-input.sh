#!/bin/bash
set -euo pipefail
session=work/linux/claude-trial-session
bash -n "$session"
bash -n work/linux/claude-trial-app
tmp=$(mktemp -d)
trap 'rm -f "$tmp/Desktop/trial-input.desktop" "$tmp/panel"; rmdir "$tmp/Desktop" "$tmp"' EXIT
export HOME="$tmp" DBUS_SESSION_BUS_ADDRESS=unix:path=/mock/xfce
mkdir "$HOME/Desktop"
xfconf-query() {
    case "$4" in
        /panels/panel-1/plugin-ids)
            if [[ $# == 4 ]]; then printf 'Value is an array with 5 items:\n\n1\n2\n3\n5\n4\n'
            else echo "$*" >>"$tmp/panel"; fi ;;
        /plugins/plugin-1) echo applicationsmenu ;;
        /plugins/plugin-2) echo "${task:-tasklist}" ;;
        /plugins/plugin-3) echo separator ;;
        /plugins/plugin-4) echo clock ;;
        /plugins/plugin-5) echo systray ;;
        *) return 1 ;;
    esac
}
start_input() { source <(sed '/^\/usr\/local\/libexec\/claude-trial-geometry-sync/,$d' "$session"); }
start_input
[[ $GTK_IM_MODULE == fcitx && $QT_IM_MODULE == fcitx && $XMODIFIERS == @im=fcitx ]]
[[ $CLAUDE_TRIAL_BUS == unix:path=/mock/xfce ]]
shortcut=$HOME/Desktop/trial-input.desktop
[[ ! -e $shortcut && ! -e $tmp/panel ]]
legacy() {
    cat >"$shortcut" <<'EOF'
[Desktop Entry]
Type=Application
Name=中英文输入设置
Comment=在输入框按 Ctrl+空格 切换英文与中文拼音
Icon=input-keyboard
Exec=/usr/local/bin/claude-trial-app input-settings
Terminal=false
EOF
}
legacy
start_input
[[ ! -e $shortcut ]]
grep -q 'int -s 3 -t int -s 4' "$tmp/panel"
legacy
task=custom
start_input
[[ ! -e $shortcut ]]
echo custom >"$shortcut"
start_input
[[ $(cat "$shortcut") == custom ]]
[[ $(wc -l <"$tmp/panel") == 1 ]]
check_startup() (
    # Exercise the real startup tail without launching a desktop.
    export XDG_RUNTIME_DIR="$tmp" CLAUDE_XFCE_TRIAL=$1
    sleep() { :; }
    thunar() { printf '%s\n' "$1" >>"$tmp/directories"; }
    source <(sed -n '/^xfdesktop --disable-wm-check /,$p' "$session" | tail -n +2 | sed '/^    \/usr\/bin\/python3 - /,/^PY$/c\    :')
)
check_startup 1
[[ ! -e "$tmp/directories" ]]
check_startup ''
[[ $(cat "$tmp/directories") == "$HOME/Downloads" ]]
rm -f -- "$tmp/directories"
echo 'Xfce input checks passed'
