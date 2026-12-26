#!/bin/bash
# End-to-end test of the Linux side in a DISPOSABLE Ubuntu 24.04, as root:
#   docker run --rm --privileged -v "$PWD:/src:ro" ubuntu:24.04 bash /src/work/tests/guest-e2e.sh [guard|tools]
# Without an argument it runs both parts.
# It installs packages, users and a test certificate, and simulates the Windows proxy.
set -euo pipefail
src=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)
guard=/usr/local/sbin/claude-egress-guard
gateway=172.31.9.1
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

part=${1:-all}
[[ "$part" =~ ^(all|guard|tools|inside)$ ]] || { echo 'Use guard, tools or no argument.' >&2; exit 2; }

if [[ "$part" != inside ]]; then
    [[ "$EUID" == 0 && ! -e "$guard" ]] || { echo 'Use a fresh disposable Ubuntu 24.04 as root.' >&2; exit 1; }
    work=$(mktemp -d); chmod 0755 "$work"
    # Containers mount this file; a distribution owns it.
    cp /etc/resolv.conf "$work/resolv.conf"
    umount /etc/resolv.conf 2>/dev/null || true
    cat "$work/resolv.conf" >/etc/resolv.conf
    userdel -r ubuntu 2>/dev/null || true  # Container images ship this user; WSL images do not.
    echo '== install core only'
    bash "$src/work/linux/bootstrap.sh" --ip 8.8.8.8 --try-proxy http://127.0.0.1:9 >"$work/apt.log" 2>&1 --with core || { tail -40 "$work/apt.log"; exit 1; }
    grep -q 'Connecting directly' "$work/apt.log" && echo 'ok   an unreachable proxy does not stop the installation'
    tail -2 "$work/apt.log"
    grep -q claude-workspace /home/claude/.bashrc
    [[ -x "$guard" && ! -e /usr/local/bin/claude-browser && ! -e /etc/claude-remote-desktop ]]
    ! dpkg -s xrdp >/dev/null 2>&1

    if [[ "$part" != guard ]]; then
        (cd "$src" && bash work/tests/xfce-input.sh && python3 work/tests/test-xfce-session.py)
        echo '== add components, keep user edits'
        echo '# mine' >>/home/claude/.bashrc
        cat "$work/resolv.conf" >/etc/resolv.conf  # Outside the workspace only for this test.
        bash "$src/work/linux/bootstrap.sh" --packages-only --proxy DIRECT --with desktop,ssh,devtools >"$work/apt.log" 2>&1 || { tail -40 "$work/apt.log"; exit 1; }
        python3 "$src/work/rebuild/guest/deploy.py" install --with desktop,ssh,devtools 2>/dev/null
        grep -q '^# mine' /home/claude/.bashrc
        desktop=/home/claude/Desktop
        runuser -u claude -- test -r /usr/local/share/claude-trial/applications/claude-restore-icons.desktop
        for item in files terminal firefox claude; do
            runuser -u claude -- test -r "/usr/local/share/claude-trial/defaults/trial-$item.desktop"
            test -x "$desktop/trial-$item.desktop"
            cmp "$desktop/trial-$item.desktop" "/usr/local/share/claude-trial/defaults/trial-$item.desktop"
        done
        runuser -u claude -- rm "$desktop/trial-firefox.desktop"
        echo '# mine' >>"$desktop/trial-claude.desktop"
        runuser -u claude -- python3 -B "$src/work/tests/test-xfce-desktop.py"
        for pass in 1 2; do
            sleep 1  # The installer names backup archives with second resolution.
            python3 "$src/work/rebuild/guest/deploy.py" install
            test ! -e "$desktop/trial-firefox.desktop"
            grep -q '^# mine' "$desktop/trial-claude.desktop"
            python3 "$src/work/rebuild/guest/deploy.py" verify
        done
        runuser -u claude -- python3 -B "$src/work/tests/test-xfce-file-paste.py"
    fi

    openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=test-ca -keyout "$work/ca.key" -out "$work/ca.crt" 2>/dev/null
    openssl req -newkey rsa:2048 -nodes -subj /CN=test -keyout "$work/tls.key" -out "$work/tls.csr" 2>/dev/null
    openssl x509 -req -in "$work/tls.csr" -CA "$work/ca.crt" -CAkey "$work/ca.key" -CAcreateserial -days 2 -out "$work/tls.crt" \
        -extfile <(echo 'subjectAltName=DNS:api.ipify.org,DNS:ipv4.icanhazip.com,DNS:checkip.amazonaws.com') 2>/dev/null
    cp "$work/ca.crt" /usr/local/share/ca-certificates/claude-e2e.crt
    update-ca-certificates >/dev/null 2>&1

    # The outer namespace plays Windows, the inner one plays the distribution.
    ip netns add e2e
    ip link add e2e-host type veth peer name eth0 netns e2e
    ip address add "$gateway/24" dev e2e-host
    ip link set e2e-host up
    ip -n e2e address add 172.31.9.2/24 dev eth0
    ip -n e2e link set eth0 up
    ip -n e2e link set lo up
    ip -n e2e route add default via "$gateway"
    echo 8.8.8.8 >"$work/reply"
    python3 "$src/work/tests/fake-proxy.py" "$gateway" "$work" &
    trap 'kill %1 2>/dev/null || true; ip netns delete e2e' EXIT
    sleep 1
    ip netns exec e2e bash "$0" inside "$work" "$part"
    exit
fi

work=$2 part=$3
reply() { echo "$1" >"$work/reply"; }
expect() { # LABEL OPEN REASON LEASE
    local actual
    actual=$($guard status | python3 -c 'import json,sys; s=json.load(sys.stdin); print(s.get("open"), s.get("reason"), "elements" in s["kernel_lease"])')
    if [[ "$actual" == "$2 $3 $4" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$actual', expected '$2 $3 $4'"; exit 1; fi
}
workspace() { claude-workspace "$1" "$gateway" "${@:2}"; }

if [[ "$part" == tools ]]; then workspace init >/dev/null; else
echo '== guard'
$guard boot
expect 'closed after boot' False boot_or_policy_change False
if claude-workspace offline -c true 2>/dev/null; then echo 'FAIL an offline shell without a workspace'; exit 1; fi
workspace init >/dev/null
expect 'opens after verification' True verified True
workspace run tmux new-session -d -s job 'sleep 9999'
workspace run claude-verify-network --offline >"$work/network.json" || true
python3 - "$work/network.json" <<'PY'
import json, sys
checks = json.load(open(sys.argv[1]))['checks']
checks.pop('proxy_fails_when_unavailable')  # The simulated proxy is available.
failed = [name for name, ok in checks.items() if not ok]
print('FAIL' if failed else 'ok  ', len(checks), 'isolation checks', failed or '')
sys.exit(bool(failed))
PY
ip netns exec claude-work python3 - <<'PY' &
import socket, time
s = socket.create_connection(('127.0.0.1', 3128)); s.settimeout(1); end = time.time() + 11
while time.time() < end:
    try:
        if s.recv(1) == b'': raise SystemExit('FAIL a single missed check closed the connection')
    except socket.timeout: pass
print('ok   connection survives a single missed check', flush=True)
PY
held=$!
sleep 1; reply hang
for _ in {1..60}; do sleep 0.2; if $guard status | grep -q check_unanswered; then break; fi; done
expect 'one missed check' True check_unanswered True
reply 8.8.8.8; sleep 6
expect 'recovers after one missed check' True verified True
wait "$held"
echo hang >"$work/reply-api.ipify.org"; sleep 20
expect 'stays open while one site is down' True verified True
echo 9.9.9.9 >"$work/reply-ipv4.icanhazip.com"; sleep 7
expect 'closes when a single site sees another address' False egress_check_failed False
rm "$work"/reply-*; sleep 18
expect 'reopens after the site is right again' True verified True
echo 2001:4860:4860::8888 >"$work/reply-ipv4.icanhazip.com"; sleep 7
expect 'closes when a site sees an IPv6 address' False egress_check_failed False
rm "$work"/reply-*; sleep 18
expect 'reopens after that' True verified True
reply busy  # An answer without an address, at once.
for _ in {1..60}; do sleep 0.2; if $guard status | grep -q check_unanswered; then break; fi; done
workspace init >/dev/null &
start=$!
sleep 2
kill -0 "$start"; expect 'another start during a missed check waits for the next one' True check_unanswered True
reply 8.8.8.8
wait "$start"
expect 'and then succeeds without closing the gate' True verified True
reply busy; sleep 11
expect 'quick failures within the lease keep the gate open' True check_unanswered True
sleep 7
expect 'closes on an outage' False egress_check_failed False
reply 8.8.8.8; sleep 18
expect 'reopens after three good checks' True verified True
reply 9.9.9.9; sleep 6
expect 'closes on a wrong address' False egress_check_failed False
reply 8.8.8.8
$guard close manual_close; sleep 12
$guard explain | grep -q 手动断网; echo 'ok   the reason is explained'
runuser -u claude -- claude-egress-line | grep -q 手动断网; echo 'ok   the status line explains it inside'
expect 'stays closed after a manual close' False manual_close False
$guard close manual_close
workspace_session() { claude-workspace offline -c "$1"; }
[[ "$(workspace_session 'readlink /proc/self/ns/net; id -un')" == "$(cat /run/claude-workspace/netns-id)"$'\nclaude' ]]
if workspace_session 'curl -sS --max-time 8 https://api.ipify.org' >"$work/offline" 2>&1 && grep -q 8.8.8.8 "$work/offline"; then echo 'FAIL the offline shell has network'; exit 1; fi
[[ "$(workspace_session 'tmux ls')" == job:* ]]; echo 'ok   a session can be reached without network'
workspace_session 'tmux kill-session -t job'
expect 'an offline shell leaves the network closed' False manual_close False
echo 2.5 >"$work/delay"
workspace init >/dev/null
expect 'resumes on request through a slow exit' True verified True
rm "$work/delay"

echo '== the network goes away'
route_away() { ip route del default; sleep 7; }
route_back() { ip route add default via "$gateway"; }
route_away
expect 'closes without a default route' False route_missing False
$guard explain | grep -q 默认路由
runuser -u claude -- claude-egress-line | grep -q 默认路由
route_back
for _ in {1..60}; do sleep 0.2; if $guard status | grep -q recovery_checks_pending; then break; fi; done
$guard explain | grep -q '不用操作'; echo 'ok   the recovery is announced'
sleep 14
expect 'reopens after the route is back' True verified True
$guard close manual_close
route_away; route_back; sleep 18
expect 'a manual close survives a missing route' False manual_close False
workspace init >/dev/null
monitor=$(cat /run/claude-egress-guard/monitor.pid)
sleep 1; kill -STOP "$monitor"; sleep 21  # Like a computer that sleeps.
$guard explain | grep -q 正在重新核验
runuser -u claude -- claude-egress-line | grep -q 正在重新核验; echo 'ok   a late check is not called a missing guard'
kill -CONT "$monitor"; sleep 20
expect 'reopens after sleeping' True verified True
# A new monitor: the cases above use up the lines that one may write in an hour.
kill "$monitor"
workspace init >/dev/null
log=/run/claude-egress-guard/monitor.log
before=$(wc -l <"$log")
written() { tail -n "+$((before + 1))" "$log"; }
reply busy; sleep 30
[[ "$(written | wc -l)" == 1 ]] || { echo 'FAIL the same failure is written again'; written; exit 1; }
echo 'ok   the same failure is written once'
reply 8.8.8.8; sleep 18
expect 'reopens after the outage' True verified True
[[ "$(written | grep -c '"repeated": ')" == 1 ]] || { echo 'FAIL repeats are not counted'; written; exit 1; }
echo 'ok   repeats are counted'

echo '== change the exit'
$guard set-exit 9.9.9.9
expect 'closed while unverified' False exit_changed False
if workspace init >/dev/null 2>"$work/error"; then echo 'FAIL the old address was accepted'; exit 1; fi
grep -q '8.8.8.8，预期是 9.9.9.9' "$work/error"; echo 'ok   a failed start names both addresses'
reply busy
if workspace init >/dev/null 2>"$work/error"; then echo 'FAIL an exit without answers was accepted'; exit 1; fi
grep -q '检测站点没有响应' "$work/error"
if grep -q 自动联网 "$work/error"; then echo 'FAIL promises a recovery that needs the user'; exit 1; fi
echo 'ok   a failed first start says that the user must retry'
reply 9.9.9.9
workspace init >/dev/null
sleep 11
expect 'monitor follows the new address' True verified True
if $guard set-exit 10.0.0.1 2>/dev/null; then echo 'FAIL a private address was accepted'; exit 1; fi
fi
if [[ "$part" == guard ]]; then echo 'All guard tests passed.'; exit; fi

echo '== projects and tools'
if workspace run /usr/local/bin/claude-code 2>"$work/error"; then echo 'FAIL Claude Code is not installed yet'; exit 1; fi
grep -q install-apps "$work/error"; echo 'ok   a missing application is explained'
install -d -o claude -g claude /home/claude/.local/bin /home/claude/projects/demo
printf '#!/bin/bash\npwd; printf "<%%s>" "$@"\n' >/home/claude/.local/bin/claude; chmod 755 /home/claude/.local/bin/claude
[[ "$(workspace run /usr/local/bin/claude-code demo --continue 'a b')" == $'/home/claude/projects/demo\n<--continue><a b>' ]]; echo 'ok   code opens a project and passes arguments'
[[ "$(workspace run /usr/local/bin/claude-code --version)" == $'/home/claude/projects\n<--version>' ]]
if workspace run /usr/local/bin/claude-code ../demo 2>/dev/null; then echo 'FAIL a path was accepted'; exit 1; fi
workspace run /bin/bash -c 'cc --version >/dev/null && make --version >/dev/null && pip --version >/dev/null'; echo 'ok   devtools'
workspace run /bin/bash -c 'ssh -G git@gitlab.example | grep -q "proxycommand /usr/bin/socat" && ! ssh -G localhost | grep -q proxycommand'; echo 'ok   SSH uses the exit'
grep -q 3128 /home/claude/.m2/settings.xml /home/claude/.gradle/gradle.properties
ip netns exec claude-work setpriv --reuid=claude --regid=claude --clear-groups python3 -m http.server 5173 --bind 127.0.0.1 >/dev/null 2>&1 &
sleep 1
printf 'GET / HTTP/1.0\r\n\r\n' | claude-port-bridge 5173 | grep -q '200 OK'; echo 'ok   the port bridge reaches a development server'
for port in 3128 80 70000 'x'; do if claude-port-bridge "$port" </dev/null 2>/dev/null; then echo "FAIL port $port"; exit 1; fi; done
pkill -f 'http.server 5173'

echo '== remote desktop'
workspace run claude-remote-session >"$work/session.log" 2>&1 &
sleep 9
password=$(claude-remote-control credential)
runuser -u claude -- env HOME=/home/claude python3 "$src/work/tests/vnc-auth.py" "$password"
claude-remote-control ensure >/dev/null
claude-remote-control status | grep -q '"rdp": true' && echo 'ok   RDP transport starts'
claude-remote-control stop >/dev/null
runuser -u claude -- python3 -c 'import gi; gi.require_version("Gtk", "3.0"); print("ok   clipboard bridge dependencies")'

echo '== no proxy on Windows'
$guard close manual_close
pkill -f fake-proxy.py
if workspace init >/dev/null 2>"$work/error"; then echo 'FAIL started without a proxy'; exit 1; fi
grep -q 17897 "$work/error"; echo 'ok   a missing Windows proxy is named'

echo '== remove'
$guard remove
if nft list table inet claude_egress >/dev/null 2>&1; then echo 'FAIL the rules are still loaded'; exit 1; fi
sleep 6
if nft list table inet claude_egress >/dev/null 2>&1; then echo 'FAIL the monitor restored the rules'; exit 1; fi
echo 'ok   rules are gone before the distribution stops'

echo '== a broken pin keeps the network closed'
echo broken >/etc/claude-workspace/expected-egress-ip
$guard boot; sleep 6
expect 'unreadable pin' False boot_or_policy_change False
echo 'All guest tests passed.'
