#!/bin/bash
# Stops an installation at different points and lets the real Setup.ps1 continue or replace it:
#   work/tests/setup-resume.sh UBUNTU.wsl [SCENARIO...]
# Needs Docker, PowerShell 7 (pwsh) and Node.js. fake-wsl.sh plays wsl.exe, so this cannot show how Windows
# itself behaves; Test-Windows.ps1 -Case resume does.
set -uo pipefail
tests=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
all=(packages reinstall killed deploy mihomo import restore unreadable uninstall)
if [[ "${1:-}" != run ]]; then
    image=${1:?Pass the Ubuntu 24.04 WSL image}
    export FAKE_WSL_IMAGE=${FAKE_WSL_IMAGE:-claude-wsl-test:latest}
    docker image inspect "$FAKE_WSL_IMAGE" >/dev/null 2>&1 || docker import "$image" "$FAKE_WSL_IMAGE" >/dev/null || exit 1
    shift; [[ $# == 0 ]] || all=("$@")
    for name in "${all[@]}"; do bash "$0" run "$name" & done
    failed=0; for name in "${all[@]}"; do wait -n || failed=1; done
    ((failed == 0)) && echo 'All interrupted installations can be continued.'
    exit "$failed"
fi

name=$2
work=$(mktemp -d "/tmp/claude-wsl-$name-XXXX")
export FAKE_WSL=$work/${work##*/} FAKE_ROOT=$work/project SystemRoot=$work/windows LOCALAPPDATA=$work/local USERPROFILE=$work/home
mkdir -p "$FAKE_WSL" "$FAKE_ROOT/runtime" "$SystemRoot/System32" "$LOCALAPPDATA" "$USERPROFILE" "$work/bin" "$work/temp"
export TMPDIR=$work/temp
trap 'docker rm -f "${work##*/}" >/dev/null 2>&1; rm -rf -- "$work"' EXIT
cp -r "$tests/../../outputs" "$tests/../../work" "$FAKE_ROOT/"
install -m 0755 "$tests/fake-wsl.sh" "$SystemRoot/System32/wsl.exe"
for tool in tar curl; do ln -s "$(command -v "$tool")" "$SystemRoot/System32/$tool.exe"; done
ln -s "$SystemRoot/System32/wsl.exe" "$work/bin/wsl.exe"; ln -s "$(command -v node)" "$work/bin/node.exe"
export PATH=$work/bin:$PATH
printf '#!/bin/bash\necho Mihomo Meta v0\n' >"$work/mihomo"; chmod 0755 "$work/mihomo"; touch "$work/ubuntu.wsl"

guest() { wsl.exe -d Claude-WSL -u root --exec "$@"; }
setup() { # EXPECTED_EXIT ARGUMENTS...
    pwsh -NoProfile -File "$tests/Run-Setup.ps1" -Yes "${@:2}" </dev/null >"$work/log" 2>&1
    local code=$?
    [[ "$code" == "$1" ]] || { cat "$work/log"; echo "FAIL $name: exit $code instead of $1 for ${*:2}"; exit 1; }
}
check() { # LABEL COMMAND...
    "${@:2}" >/dev/null 2>&1 || { tail -30 "$work/log"; echo "FAIL $name: $1"; exit 1; }
    echo "ok   $name: $1"
}
said() { grep -q "$1" "$work/log"; }
complete() { guest python3 /var/lib/claude-workstation-rebuild/source/work/rebuild/guest/deploy.py verify; }
record() { grep -qF "$1" "$FAKE_ROOT/runtime/components.json"; }
new=(-ExpectedIp 8.8.8.8 -Components core -Image "$work/ubuntu.wsl" -Mihomo "$work/mihomo")
dead=(-Proxy http://127.0.0.1:9)

case "$name" in
packages)
    setup 1 "${new[@]}" "${dead[@]}"
    check 'no Linux account exists yet' bash -c '! wsl.exe -d Claude-WSL -u root --exec id claude'
    check 'the panel can see that it is unfinished' record '{"unfinished":["core"]}'
    setup 1 -Mihomo "$work/mihomo"
    check 'a missing address is named' said '缺少固定 IP'
    setup 0 "${new[@]}"
    check 'continues' complete
    check 'the panel sees the components' record '["core"]' ;;
reinstall)
    setup 1 "${new[@]}" "${dead[@]}"
    setup 0 "${new[@]}" -Reinstall
    check 'nothing to back up' said '不需要备份'
    check 'a new installation' complete
    check 'no backup is pending' test ! -e "$LOCALAPPDATA/Claude-WSL-Backup/pending.json" ;;
killed)
    (setup 1 "${new[@]}") >/dev/null &
    # Not the first dpkg process: apt also starts it to read settings.
    until guest bash -c 'dpkg --audit | grep -q .' >/dev/null 2>&1; do jobs -r | grep -q . || break; sleep 0.1; done 2>/dev/null
    wsl.exe --terminate Claude-WSL; wait
    # The rarest moment: dpkg demands a reinstallation. Only a package without a newer version stays that way.
    guest sed -i '/^Package: file$/,/^$/s/^Status: .*/Status: install reinstreq unpacked/' /var/lib/dpkg/status
    check 'packages are half installed' bash -c 'wsl.exe -d Claude-WSL -u root --exec dpkg --audit | grep -q .'
    setup 0 "${new[@]}"
    check 'continues after a stop inside dpkg' complete ;;
deploy)
    # A regular file where deploy.py expects a link stops it after the account and most files.
    setup 1 "${new[@]}" "${dead[@]}"
    guest bash -c 'rm /etc/localtime; echo x >/etc/localtime'
    setup 1 "${new[@]}"
    check 'it stopped after the guard was written' guest test -x /usr/local/sbin/claude-egress-guard
    guest bash -c 'rm /etc/localtime; install -d -o claude -g claude /home/claude/projects; echo mine >/home/claude/projects/keep; chown claude: /home/claude/projects/keep'
    setup 0 "${new[@]/#core/core,ssh}"
    check 'continues and can still add a component' complete
    check 'keeps what is in the home directory' guest grep -q mine /home/claude/projects/keep
    guest sed -i 's/claude-egress-guard/x/' /etc/wsl.conf  # Unfinished again, now with a personal file.
    setup 0 "${new[@]}" -Reinstall
    check 'backs up' said '已备份'
    check 'personal files are restored' guest grep -q mine /home/claude/projects/keep ;;
mihomo)
    setup 1 -ExpectedIp 8.8.8.8 -Components core -Image "$work/ubuntu.wsl" -Mihomo /bin/true
    check 'stops before Ubuntu without mihomo' test ! -e "$FAKE_ROOT/runtime/proxy/mihomo.exe"
    setup 0 "${new[@]}"
    check 'continues' complete
    rm "$FAKE_ROOT/runtime/proxy/mihomo.exe"
    setup 0 -Mihomo "$work/mihomo"
    check 'an update adds mihomo' test -e "$FAKE_ROOT/runtime/proxy/mihomo.exe" ;;
import)
    touch "$FAKE_WSL/break-import"; setup 1 "${new[@]}"
    rm "$FAKE_WSL/break-import"; setup 0 "${new[@]}"
    check 'installs next to the leftover disk' complete
    check 'the leftover disk is untouched' grep -q disk "$LOCALAPPDATA/Claude-WSL-Distro/ext4.vhdx" ;;
restore)
    setup 0 "${new[@]}"
    guest bash -c 'install -d -o claude -g claude /home/claude/projects; echo mine >/home/claude/projects/keep; chown claude: /home/claude/projects/keep'
    setup 1 "${new[@]}" "${dead[@]}" -Reinstall
    setup 1 "${new[@]}" "${dead[@]}" -Reinstall
    setup 0 "${new[@]}"
    check 'two failed reinstallations keep the backup' guest grep -q mine /home/claude/projects/keep
    echo '{"archive":"/gone.tar.gz","ip":"8.8.8.8"}' >"$LOCALAPPDATA/Claude-WSL-Backup/pending.json"
    setup 0 -Mihomo "$work/mihomo"
    check 'a deleted backup does not block an update' said '找不到了' ;;
unreadable)
    setup 0 "${new[@]}"
    guest bash -c 'install -d -o claude -g claude /home/claude/projects; echo mine >/home/claude/projects/keep; sed -i s/claude-egress-guard/x/ /etc/wsl.conf; mv /usr/bin/tar /usr/bin/tar.off'
    touch "$FAKE_WSL/break-start"; wsl.exe --terminate Claude-WSL; setup 1 "${new[@]}" -Reinstall
    check 'a distribution that does not start is kept' said '没有改动它'
    rm "$FAKE_WSL/break-start"; setup 1 "${new[@]}" -Reinstall
    check 'a failed backup stops the reinstallation' said '备份失败'
    check 'and deletes nothing' guest grep -q mine /home/claude/projects/keep ;;
uninstall)
    export HOME=$USERPROFILE; mkdir -p "$HOME/Desktop"
    setup 0 "${new[@]}"
    guest bash -c 'install -d -o claude -g claude /home/claude/projects; echo mine >/home/claude/projects/keep; chown claude: /home/claude/projects/keep'
    touch "$FAKE_WSL/break-start"; wsl.exe --terminate Claude-WSL; FAKE_NO_FIREWALL=1 setup 1 -Uninstall
    check 'a distribution that cannot be backed up is kept' said '没有改动它'
    rm "$FAKE_WSL/break-start"; FAKE_NO_FIREWALL=1 setup 0 -Uninstall
    check 'the distribution is gone' bash -c '! wsl.exe --list --quiet | grep -q Claude-WSL'
    check 'the proxy and its settings are gone' test ! -e "$FAKE_ROOT/runtime/proxy" -a ! -e "$FAKE_ROOT/runtime/components.json"
    setup 0 "${new[@]}"
    check 'a later installation restores the backup' guest grep -q mine /home/claude/projects/keep
    touch "$FAKE_WSL/break-start"; wsl.exe --terminate Claude-WSL; FAKE_NO_FIREWALL=1 setup 0 -Uninstall -NoBackup
    check 'a broken one can be removed without a backup' bash -c '! wsl.exe --list --quiet | grep -q Claude-WSL'
    FAKE_NO_FIREWALL=1 setup 0 -Uninstall
    check 'uninstalling twice does no harm' test ! -e "$FAKE_ROOT/runtime/proxy" ;;
*) echo "Unknown scenario: $name" >&2; exit 1 ;;
esac
