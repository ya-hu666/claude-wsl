#!/usr/bin/env python3
"""Install or verify the release's custom guest files. No network or service starts."""
import argparse
import grp
import hashlib
import ipaddress
import json
import os
import re
from pathlib import Path
import pwd
import secrets
import shutil
import stat
import subprocess
import sys
import tarfile
import tempfile
import time


HERE = Path(__file__).resolve().parent
SOURCE = HERE.parent.parent / "linux"
MANIFEST = HERE / "files.json"
PIN = Path("/etc/claude-workspace/expected-egress-ip")
COMPONENTS = HERE / "components.json"
MARKER = Path("/var/lib/claude-workstation-rebuild/guest-mode")
SELECTED = MARKER.with_name("components.json")  # Chosen components of this distribution.
INSTALLED = MARKER.with_name("installed.json")  # Digests of the files last written here.
ICONS_PENDING = MARKER.with_name("desktop-icons.pending")
TRIAL_LAUNCHER = Path("/usr/local/bin/claude-trial-desktop")
TRIAL_SHARE = Path("/usr/local/share/claude-trial")
TRIAL_DIRS = (TRIAL_SHARE, TRIAL_SHARE / "applications", TRIAL_SHARE / "defaults")
GUARD = Path("/usr/local/sbin/claude-egress-guard")
WSLCONF = Path("/etc/wsl.conf")
HOME = Path("/home/claude")
RDP = Path("/etc/claude-remote-desktop")
SSH = HOME / ".local/share/cursor-ssh"
# Written last. The first marks a complete installation; before it, an interrupted one still needs its network.
BOOT = (WSLCONF, Path("/etc/resolv.conf"), Path("/etc/apt/apt.conf.d/99claude-workspace-proxy"))
LINKS = {
    "/usr/local/bin/cursor-linux": ("apps", "/usr/local/bin/cursor-desktop-isolated"),
    "/etc/localtime": ("core", "/usr/share/zoneinfo/Etc/UTC"),
}


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def load_components():
    return json.loads(COMPONENTS.read_text(encoding="utf-8"))


def with_requirements(names):
    """Return the names, everything they require and core, in manifest order."""
    known, chosen, queue = load_components(), set(), ["core", *names]
    while queue:
        name = queue.pop()
        require(name in known, f"Unknown component: {name}. Choose from: {', '.join(known)}")
        if name not in chosen:
            chosen.add(name)
            queue += known[name]["requires"]
    return [name for name in known if name in chosen]


def installed_components():
    if SELECTED.exists():
        return json.loads(SELECTED.read_text())
    if not GUARD.exists():
        return []
    # Installed before components existed: recognize them by their files.
    rows = json.loads(MANIFEST.read_text())
    return [name for name in load_components() if any(r["component"] == name and Path(r["path"]).exists() for r in rows)]


def choose_components(requested):
    present = installed_components()
    names = [n for n in (requested or "").split(",") if n]
    if names == ["all"]:
        names = list(load_components())
    # Components are only ever added. Removing one means rebuilding the distribution.
    return with_requirements(names + present if names or present else ["gui"])


def source_files(components=None):
    rows = json.loads(MANIFEST.read_text())
    known = load_components()
    paths = set()
    for row in rows:
        src = SOURCE / row["source"]
        path = Path(row["path"])
        require(src.parent == SOURCE and not src.is_symlink(), "Invalid source path")
        require(path.is_absolute() and ".." not in path.parts and path not in paths, "Invalid manifest path")
        require(row["component"] in known, f"Unknown component in manifest: {row['component']}")
        paths.add(path)
        if components is None or row["component"] in components:
            yield path, row, src.read_bytes()


def read_pin(path):
    info = path.lstat()
    require(stat.S_ISREG(info.st_mode) and info.st_uid == 0 and info.st_mode & 0o077 == 0,
            "Expected root-owned private pin file (mode 0600 or 0400).")
    return str(ipaddress.IPv4Address(path.read_text().strip()))


def current_pin():
    if PIN.is_file():
        return PIN.read_text().strip()
    # The first releases kept the address inside the guard.
    match = re.search(r"(?m)^EXPECTED\s*=\s*'([0-9.]+)'", GUARD.read_text()) if GUARD.is_file() else None
    require(match, "No expected exit address is configured. Pass --expected-ip-file.")
    return match[1]


def get_pin(args):
    if args.live:
        # Reference only. Keep the actual site address out of logs and release sources.
        return str(ipaddress.IPv4Address(PIN.read_text().strip()))
    if args.rehearsal:
        return "192.0.2.1"
    value = read_pin(args.expected_ip_file) if args.expected_ip_file else current_pin()
    ip = ipaddress.IPv4Address(value)
    require(ip.is_global and not ip.is_multicast, "The production pin must be a public unicast IPv4 address.")
    return value


def secure_parent(path):
    for parent in reversed(path.parents):
        require(not parent.is_symlink(), f"Unexpected symlink in target path: {parent}")
        if parent.exists():
            require(parent.is_dir(), f"Non-directory target parent: {parent}")
            continue
        private = parent == HOME or HOME in parent.parents
        parent.mkdir(mode=0o700 if private else 0o755)
        if private:
            os.chown(parent, pwd.getpwnam("claude").pw_uid, grp.getgrnam("claude").gr_gid)


def write(path, data, owner="root", group="root", mode=0o644):
    secure_parent(path)
    uid, gid = pwd.getpwnam(owner).pw_uid, grp.getgrnam(group).gr_gid
    fd, temp = tempfile.mkstemp(prefix=".rebuild-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as f:
            f.write(data)
            os.fchown(f.fileno(), uid, gid)
            os.fchmod(f.fileno(), mode)
        os.replace(temp, path)
    finally:
        Path(temp).unlink(missing_ok=True)


def call(*command):
    return subprocess.run(command, check=True, stdout=subprocess.PIPE).stdout


def ensure_accounts():
    try:
        user = pwd.getpwnam("claude")
    except KeyError:
        taken = next((u.pw_name for u in pwd.getpwall() if u.pw_uid == 1000), None)
        require(taken is None, f"UID 1000 already belongs to {taken}. Import a fresh Ubuntu 24.04 image instead.")
        call("useradd", "-m", "-U", "-u", "1000", "-s", "/usr/local/bin/workspace-login", "claude")
        call("passwd", "--lock", "claude")
        user = pwd.getpwnam("claude")
    require(user.pw_uid == 1000 and user.pw_gid == grp.getgrnam("claude").gr_gid == 1000
            and user.pw_dir == str(HOME), "Unexpected claude account identity")
    if user.pw_shell != "/usr/local/bin/workspace-login":
        call("usermod", "-s", "/usr/local/bin/workspace-login", "claude")
    try:
        pwd.getpwnam("claude-egress")
    except KeyError:
        call("useradd", "--system", "-U", "-M", "-d", "/nonexistent", "-s", "/usr/sbin/nologin", "claude-egress")


def ssh_identity():
    # New installations get fresh host identities. Retries keep their existing identity.
    key = SSH / "host_ed25519"
    if not key.exists():
        call("runuser", "-u", "claude", "--", "ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", str(key))
    authorized = SSH / "authorized_keys"
    if not authorized.exists():
        write(authorized, b"", "claude", "claude", 0o600)


def rdp_identity():
    key, cert = RDP / "key.pem", RDP / "cert.pem"
    require(key.exists() or not cert.exists(), "The RDP certificate has no key; supply its matching identity before retrying.")
    if not key.exists():
        with tempfile.TemporaryDirectory(dir=RDP) as temp:
            t = Path(temp)
            call("openssl", "req", "-x509", "-newkey", "rsa:3072", "-nodes", "-days", "825",
                 "-subj", "/CN=Claude-WSL", "-keyout", str(t / "key"), "-out", str(t / "cert"))
            write(key, (t / "key").read_bytes(), group="xrdp", mode=0o640)
            write(cert, (t / "cert").read_bytes())
    elif not cert.exists():
        # Recovery from interruption between publishing the new key and its certificate.
        certificate = call("openssl", "req", "-x509", "-key", str(key), "-days", "825", "-subj", "/CN=Claude-WSL")
        write(cert, certificate)
    der = call("openssl", "x509", "-in", str(cert), "-outform", "DER")
    fingerprint = hashlib.sha256(der).hexdigest().upper()
    write(RDP / "certificate-sha256.txt", (":".join(fingerprint[i:i+2] for i in range(0, 64, 2))+"\n").encode())


def site_inputs(directory):
    """Accept only the optional access features explicitly supplied by the target owner."""
    if directory is None:
        return {}
    st = directory.lstat()
    require(stat.S_ISDIR(st.st_mode) and st.st_uid == 0 and not st.st_mode & 0o077,
            "Site input directory must be a root-owned private directory.")
    known = {"cursor-authorized-keys", "android-server.conf", "android-bridge.enabled"}
    blobs = {}
    for path in directory.iterdir():
        if path.name not in known:
            continue
        st = path.lstat()
        require(stat.S_ISREG(st.st_mode) and st.st_uid == 0 and not st.st_mode & 0o077
                and st.st_size <= 1048576, f"Unsafe site input: {path.name}")
        blobs[path.name] = path.read_bytes()
    if "android-server.conf" in blobs:
        require(b"[Interface]" in blobs["android-server.conf"] and b"PrivateKey" in blobs["android-server.conf"]
                and b"[Peer]" in blobs["android-server.conf"], "Incomplete WireGuard server configuration.")
    return blobs


def apply_site(blobs):
    if "cursor-authorized-keys" in blobs:
        write(SSH / "authorized_keys", blobs["cursor-authorized-keys"], "claude", "claude", 0o600)
    config = PIN.parent
    if "android-server.conf" in blobs:
        dest = config / "android-vpn/server.conf"
        secure_parent(dest)
        os.chmod(dest.parent, 0o700)
        write(dest, blobs["android-server.conf"], mode=0o600)
        write(config / "android-vpn.enabled", b"", mode=0o600)
    if "android-bridge.enabled" in blobs or "android-server.conf" in blobs:
        write(config / "android-bridge.enabled", b"")


def initialize_dev_data():
    local = HOME / ".local"
    mysql = local / "var/mysql"
    secure_parent(mysql / "log/.keep")
    data = mysql / "data"
    if not data.exists():
        # Initialize a new data directory without listening or touching a restored database.
        staging = Path(tempfile.mkdtemp(prefix=".initialize-", dir=mysql))
        try:
            os.chown(staging, pwd.getpwnam("claude").pw_uid, grp.getgrnam("claude").gr_gid)
            call("runuser", "-u", "claude", "--", "env",
                 f"LD_LIBRARY_PATH={local}/opt/pkgroot/usr/lib/x86_64-linux-gnu",
                 str(local / "opt/mysql/bin/mysqld"), f"--defaults-file={local}/etc/my.cnf",
                 "--initialize", "--skip-networking", f"--datadir={staging}")
            staging.rename(data)
        finally:
            if staging.exists():
                shutil.rmtree(staging)
    require(not data.is_symlink() and (data / "mysql").is_dir(), "Existing MySQL data directory is incomplete.")
    env = local / "etc/devservices.env"
    if not env.exists():
        content = ("export MINIO_ENDPOINT=http://127.0.0.1:9000\n"
                   "export MINIO_PUBLIC_BASE_URL=http://127.0.0.1:9000\n"
                   "export MINIO_BUCKET=workspace\n"
                   f"export MINIO_ACCESS_KEY={secrets.token_hex(12)}\n"
                   f"export MINIO_SECRET_KEY={secrets.token_hex(24)}\n")
        write(env, content.encode(), "claude", "claude", 0o600)


def target(path, rehearsal):
    return Path("/etc/wsl.conf.release") if rehearsal and path == WSLCONF else path


def digest(data):
    return hashlib.sha256(data).hexdigest()


def personal(row):
    return row["owner"] == "claude"


def skeleton_digest(path):
    """useradd copies these defaults, so an identical file was never edited."""
    source = Path("/etc/skel") / path.relative_to(HOME)
    return digest(source.read_bytes()) if source.is_file() else None


def read_installed():
    return json.loads(INSTALLED.read_text()) if INSTALLED.exists() else {}


def prepare_desktop_icons(components, written):
    # SELECTED is committed early. Record first-time setup before that write
    # so an interrupted component addition can resume without reseeding upgrades.
    if "desktop" not in components or ICONS_PENDING.exists():
        return
    if ("desktop" in installed_components() or TRIAL_LAUNCHER.exists() or str(TRIAL_LAUNCHER) in written
            or any(str(HOME / "Desktop" / f"trial-{key}.desktop") in written
                   for key in ("files", "terminal", "firefox", "claude"))):
        return
    write(ICONS_PENDING, b"initial\n", mode=0o600)


def back_up(rows):
    """Keep the current version of everything that this installation is about to replace."""
    paths = [path for path, _, _ in rows if path.is_file()] + [p for p in (PIN, SELECTED, INSTALLED) if p.is_file()]
    folder = Path("/var/backups/claude-wsl")
    folder.mkdir(mode=0o700, parents=True, exist_ok=True)
    archive = folder / (time.strftime("%Y%m%d-%H%M%S") + ".tar.gz")
    with tarfile.open(archive, "x:gz") as tar:
        for path in paths:
            tar.add(path, recursive=False)
    archive.chmod(0o600)
    print(f"Previous version saved in {archive}")


def install(rows, pin, args):
    mode = "rehearsal" if args.rehearsal else "production"
    require(not args.rehearsal or args.site_dir is None, "Do not import site inputs in a rehearsal.")
    blobs = site_inputs(args.site_dir)
    require("cursor-authorized-keys" not in blobs or "ssh" in args.components, "SSH keys need the ssh component.")
    require(not blobs.keys() & {"android-server.conf", "android-bridge.enabled"} or "android" in args.components,
            "Android settings need the android component.")
    if GUARD.exists():
        back_up(rows)
    if MARKER.exists():
        require(MARKER.read_text().strip() == mode, "Installation mode differs from the existing build")
    else:
        require(args.adopt or not GUARD.exists() and not Path("/usr/local/sbin/claude-workspace").exists(),
                "This workstation was not installed by this tool. Use --adopt to back it up and take it over.")
        write(MARKER, (mode+"\n").encode(), mode=0o600)
    ensure_accounts()
    written = read_installed()
    prepare_desktop_icons(args.components, written)
    write(SELECTED, json.dumps(args.components).encode())
    # Public by nature: every site sees it, and the unprivileged probe must read it.
    write(PIN, (pin+"\n").encode())
    kept = []
    for path, row, data in rows:
        # Files in the home directory belong to the user after the first installation.
        if personal(row) and path.is_file() and digest(path.read_bytes()) not in (
                written.get(str(path)), digest(data), skeleton_digest(path)):
            kept.append(str(path))
            continue
        written[str(path)] = digest(data)
        # Commit the boot and network configuration only after the whole customization and key setup succeeded.
        if path not in BOOT:
            write(path, data, row["owner"], row["group"], int(row["mode"], 8))
    for name, (component, destination) in LINKS.items():
        if component not in args.components:
            continue
        path = Path(name)
        if path.is_symlink() and str(path.readlink()) == destination:
            continue
        require(not path.exists() or path.is_symlink(), f"Expected a symlink at {path}")
        path.unlink(missing_ok=True)
        path.symlink_to(destination)
    for directory in ("projects", "Downloads"):
        secure_parent(HOME / directory / ".unused")
    gitconfig = HOME / ".gitconfig"
    if not gitconfig.exists():
        write(gitconfig, b'[http]\n\tproxy = http://127.0.0.1:3128\n[url "https://github.com/"]\n'
              b'\tinsteadOf = git@github.com:\n\tinsteadOf = ssh://git@github.com/\n', "claude", "claude", 0o600)
    if "ssh" in args.components:
        ssh_identity()
    if "desktop" in args.components:
        # A restrictive installer umask must not hide the menu or templates.
        for directory in TRIAL_DIRS:
            require(not directory.is_symlink() and directory.is_dir() and directory.stat().st_uid == 0,
                    f"Unexpected desktop directory: {directory}")
            directory.chmod(0o755)
        rdp_identity()
        if ICONS_PENDING.exists():
            call("runuser", "-u", "claude", "--", "/usr/local/libexec/claude-restore-icons", "--initialize")
            ICONS_PENDING.unlink()
    apply_site(blobs)
    if args.fresh_dev_data:
        initialize_dev_data()
    if "gui" in args.components and Path("/usr/bin/update-desktop-database").is_file():
        call("runuser", "-u", "claude", "--", "update-desktop-database", str(HOME / ".local/share/applications"))
    write(INSTALLED, json.dumps(written, indent=1).encode(), mode=0o600)
    if args.rehearsal:
        data = next(data for path, _, data in rows if path == WSLCONF)
        safe = b"\n".join(line for line in data.split(b"\n") if not line.startswith(b"command="))
        write(WSLCONF, safe)
    for path in reversed(BOOT):
        write(target(path, args.rehearsal), next(data for p, _, data in rows if p == path))
    if kept:
        print("Kept your own version of: " + ", ".join(kept))


def verify(rows, pin, args):
    errors = []
    if "desktop" in args.components:
        for directory in TRIAL_DIRS:
            if (directory.is_symlink() or not directory.is_dir() or directory.stat().st_uid != 0
                    or stat.S_IMODE(directory.stat().st_mode) != 0o755):
                errors.append(str(directory))
    mutable_differences = []
    edited = 0
    for path, row, data in rows:
        path = target(path, args.rehearsal)
        try:
            st = path.lstat()
            metadata_matches = (stat.S_ISREG(st.st_mode) and stat.S_IMODE(st.st_mode) == int(row["mode"], 8)
                    and st.st_uid == pwd.getpwnam(row["owner"]).pw_uid
                    and st.st_gid == grp.getgrnam(row["group"]).gr_gid)
            expected = data
            actual = path.read_bytes() if metadata_matches else None
            good = metadata_matches and actual == expected
            if not good and metadata_matches and args.live and path == HOME / ".claude/settings.json":
                # The CLI updates this preference as models and effort levels are selected.
                current, baseline = json.loads(actual), json.loads(expected)
                current.pop("modelSettings", None)
                baseline.pop("modelSettings", None)
                if current == baseline:
                    mutable_differences.append("Claude per-model preferences")
                    good = True
            if not good and not args.live and personal(row) and path.is_file():
                good = True  # Edited by its owner.
                edited += 1
        except (OSError, KeyError):
            good = False
        if not good:
            errors.append(str(path))
    links = {name: dest for name, (component, dest) in LINKS.items() if component in args.components}
    for name, dest in links.items():
        path = Path(name)
        if not path.is_symlink() or str(path.readlink()) != dest:
            errors.append(name)
    if args.rehearsal:
        safe = b"\n".join(line for line in target(WSLCONF, True).read_bytes().split(b"\n") if not line.startswith(b"command="))
        require(WSLCONF.read_bytes() == safe, "Unexpected boot configuration for side-by-side rehearsal")
    require(not errors, "File verification failed: "+"; ".join(errors))
    user = pwd.getpwnam("claude")
    probe = pwd.getpwnam("claude-egress")
    require(user.pw_uid == user.pw_gid == 1000 and user.pw_shell == "/usr/local/bin/workspace-login"
            and set(os.getgrouplist("claude", user.pw_gid)) == {user.pw_gid}
            and probe.pw_uid not in (0, user.pw_uid) and probe.pw_shell == "/usr/sbin/nologin",
            "Guest account verification failed")
    if not args.live:
        require(PIN.read_text().strip() == pin, "Installed site pin mismatch")
        require(MARKER.read_text().strip() == ("rehearsal" if args.rehearsal else "production"), "Deployment marker mismatch")
        if "ssh" in args.components:
            require((SSH / "authorized_keys").is_file(), "Missing SSH authorization file")
            key_info = (SSH / "host_ed25519").lstat()
            require(stat.S_ISREG(key_info.st_mode) and key_info.st_uid == user.pw_uid and not key_info.st_mode & 0o077,
                    "SSH host identity permissions differ")
            pub = call("ssh-keygen", "-y", "-P", "", "-f", str(SSH / "host_ed25519")).split()[:2]
            require(pub == (SSH / "host_ed25519.pub").read_bytes().split()[:2], "SSH host identity pair differs")
        if "desktop" in args.components:
            key_info = (RDP / "key.pem").lstat()
            require(stat.S_ISREG(key_info.st_mode) and stat.S_IMODE(key_info.st_mode) == 0o640
                    and key_info.st_uid == 0 and key_info.st_gid == grp.getgrnam("xrdp").gr_gid,
                    "RDP private identity permissions differ")
            cert_pub = call("openssl", "x509", "-in", str(RDP / "cert.pem"), "-pubkey", "-noout")
            key_pub = call("openssl", "pkey", "-in", str(RDP / "key.pem"), "-pubout")
            require(cert_pub == key_pub, "RDP certificate/key mismatch")
            expected = hashlib.sha256(call("openssl", "x509", "-in", str(RDP / "cert.pem"), "-outform", "DER")).hexdigest()
            require((RDP / "certificate-sha256.txt").read_text().strip().replace(":", "").lower() == expected,
                    "RDP certificate fingerprint mismatch")
        if args.site_dir is not None:
            blobs = site_inputs(args.site_dir)
            for name, destination in (("android-server.conf", PIN.parent / "android-vpn/server.conf"),
                                      ("cursor-authorized-keys", SSH / "authorized_keys")):
                if name in blobs:
                    require(destination.read_bytes() == blobs[name], f"Site input differs: {name}")
            if blobs.keys() & {"android-bridge.enabled", "android-server.conf"}:
                require((PIN.parent / "android-bridge.enabled").is_file(), "Android bridge not enabled")
            if "android-server.conf" in blobs:
                require((PIN.parent / "android-vpn.enabled").is_file(), "Android VPN not enabled")
        if args.fresh_dev_data:
            require((HOME / ".local/var/mysql/data/mysql").is_dir(), "Missing initialized MySQL system directory")
            env_stat = (HOME / ".local/etc/devservices.env").lstat()
            require(stat.S_ISREG(env_stat.st_mode) and env_stat.st_uid == user.pw_uid and env_stat.st_mode & 0o077 == 0,
                    "Missing private service environment")
    print(f"Verified {len(rows)} managed files, {len(links)} links and both workspace accounts. Components: {', '.join(args.components)}.")
    if edited:
        print(f"{edited} files in the home directory were edited and left alone.")
    for item in mutable_differences:
        print("Live preference differs from installation default: " + item)


if __name__ == "__main__":
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("operation", choices=["install", "verify", "check-sources", "packages"])
    group = p.add_mutually_exclusive_group()
    group.add_argument("--rehearsal", action="store_true", help="Use a documentation-only pin and leave the boot guard dormant")
    group.add_argument("--live", action="store_true", help="Read-only comparison against the original deployed workstation")
    group.add_argument("--expected-ip-file", type=Path, help="Root-owned private file containing the expected public egress IPv4")
    p.add_argument("--site-dir", type=Path, help="Root-owned private directory for optional SSH client authorization and Android sharing")
    p.add_argument("--with", dest="with_", metavar="NAMES", help="Comma-separated components to add, or all. A new installation defaults to gui")
    p.add_argument("--adopt", action="store_true", help="Take over a workstation that was deployed by hand")
    p.add_argument("--fresh-dev-data", action="store_true", help="Initialize an empty local MySQL data directory and fresh MinIO credentials")
    args = p.parse_args()
    if args.operation == "check-sources":
        packages = [name for part in load_components().values() for name in part["packages"]]
        require(len(packages) == len(set(packages)), "A package is listed twice")
        print(f"Found sources for {len(list(source_files()))} guest destinations.")
        sys.exit(0)
    args.components = choose_components(args.with_)
    if args.operation == "packages":
        for name in args.components:
            print(*load_components()[name]["packages"], sep="\n")
        sys.exit(0)
    rows = list(source_files(args.components))
    require(os.geteuid() == 0, "Run inside the target guest as root.")
    if args.operation == "install":
        require(not args.live, "--live is strictly read-only")
    require(not (args.live or args.rehearsal) or args.site_dir is None, "Private site data applies to new production installations only.")
    require(not args.fresh_dev_data or "devdata" in args.components, "--fresh-dev-data needs the devdata component.")
    pin = get_pin(args)
    if args.operation == "install":
        install(rows, pin, args)
    verify(rows, pin, args)
