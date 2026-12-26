#!/bin/bash
# Install into a fresh Ubuntu 24.04 WSL distribution, straight from a git clone.
# Claude-WSL.cmd setup runs this for you. Rerunning it is safe.
set -euo pipefail
usage() {
    printf 'Usage: bootstrap.sh --ip EXPECTED_EGRESS_IPV4 [--with COMPONENTS] [--proxy URL | --try-proxy URL]\n' >&2
    printf '       bootstrap.sh --packages-only [--with COMPONENTS]\n' >&2
    exit 2
}
[[ "$EUID" == 0 ]] || { printf 'Run as root.\n' >&2; exit 1; }
expected_ip='' components='' proxy_url='' proxy_optional=false packages_only=false
while (($#)); do
    case "$1" in
        --packages-only) packages_only=true; shift; continue ;;
        --ip|--with|--proxy|--try-proxy) (($# >= 2)) || usage ;;
        *) usage ;;
    esac
    case "$1" in
        --ip) expected_ip=$2 ;;
        --with) components=$2 ;;
        --proxy) proxy_url=$2 ;;
        --try-proxy) proxy_url=$2 proxy_optional=true ;;
    esac
    shift 2
done
[[ "$packages_only" == true || -n "$expected_ip" ]] || usage
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
deploy=$here/../rebuild/guest/deploy.py
[[ "$(. /etc/os-release; printf '%s' "$ID-$VERSION_ID")" == ubuntu-24.04 ]] ||
    { printf 'Ubuntu 24.04 is required.\n' >&2; exit 1; }

# Packages must not start services during installation.
install -m 0755 "$here/policy-rc.d" /usr/sbin/policy-rc.d
export DEBIAN_FRONTEND=noninteractive
apt_options=(-o Acquire::Languages=none -o Acquire::Retries=3 -o APT::Update::Error-Mode=any)
# Windows Firewall can drop connections silently, and apt would wait for each of them.
if [[ "$proxy_optional" == true && "$proxy_url" =~ ^http://([0-9.]+):([0-9]+)$ ]] &&
    ! timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" 2>/dev/null; then
    printf 'The proxy cannot be reached from here. Connecting directly.\n'
    proxy_url=''
fi
run_apt() {
    if [[ -n "$proxy_url" ]]; then
        apt-get "${apt_options[@]}" -o "Acquire::http::Proxy=$proxy_url" -o "Acquire::https::Proxy=$proxy_url" "$@" && return
        [[ "$proxy_optional" == true ]] || return 1
        printf 'This did not work through the proxy. Trying again directly.\n'
        proxy_url=''
    fi
    apt-get "${apt_options[@]}" "$@"
}
# An earlier run can have stopped inside dpkg, or after deploy.py sent apt through the workspace proxy.
dpkg --configure -a || true
[[ "$packages_only" == true ]] || rm -f /etc/apt/apt.conf.d/99claude-workspace-proxy
command -v python3 >/dev/null || { run_apt update; run_apt install -y --no-install-recommends python3; }
package_list=$(python3 "$deploy" packages ${components:+--with "$components"})
mapfile -t packages <<<"$package_list"
states=$(dpkg-query -W -f '${db:Status-Abbrev}\n' "${packages[@]}" 2>/dev/null) && ! grep -qv '^ii' <<<"$states" || {
    run_apt update
    # A stop while dpkg replaced a package can leave it marked "reinstallation required", which apt cannot repair.
    mapfile -t damaged < <(dpkg-query -W -f '${db:Status-Abbrev} ${binary:Package}\n' | sed -n 's/^..R //p')
    if ((${#damaged[@]})); then
        archives=$(mktemp -d)
        cd -- "$archives"
        run_apt download "${damaged[@]}"
        dpkg --unpack ./*.deb
        cd /
        rm -rf -- "$archives"
    fi
    run_apt install -y --no-install-recommends --fix-broken
    run_apt install -y --no-install-recommends "${packages[@]}"
}
[[ "$packages_only" == false ]] || exit 0

pin=$(mktemp)
trap 'rm -f -- "$pin"' EXIT
printf '%s\n' "$expected_ip" >"$pin"
python3 "$deploy" install --expected-ip-file "$pin" ${components:+--with "$components"}
printf 'Installed. The new boot settings apply after this distribution restarts.\n'
