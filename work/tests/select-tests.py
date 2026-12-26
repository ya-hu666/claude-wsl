"""Choose the tests for a change: select-tests.py full | select-tests.py FILE...
Prints lines for GITHUB_OUTPUT. The quick tests of the linux job always run."""
import json, re, sys

ALL = ["new", "update", "replace", "components", "maintain", "reinstall", "uninstall", "resume"]
# Text and the page of the panel, which the linux job covers.
LIGHT = r"\.md$|LICENSE$|^\.gitignore$|^panel/index\.html$"
TESTS = r"^\.github/|^work/tests/select-tests\.py$"
GUEST = r"^work/linux/|^work/rebuild/guest/|^work/tests/(guest-e2e\.sh|fake-proxy\.py|vnc-auth\.py|xfce-input\.sh|test-xfce-.*\.py)$"
RESUME = r"^outputs/Setup\.ps1$|^work/linux/bootstrap\.sh$|^work/rebuild/guest/|^work/tests/(setup-resume\.sh|fake-wsl\.sh|Run-Setup\.ps1)$"
# These cases cover code that a new core installation does not reach.
CASES = {
    "components": r"^work/rebuild/guest/(components\.json|deploy\.py)$|^work/linux/(bootstrap\.sh|install-.*|update-desktop)$|^outputs/Setup\.ps1$",
    "maintain": r"^work/linux/(update-apps|install-tools\.sh)$|^outputs/Start-WSL-Maintenance\.ps1$",
    "reinstall": r"^outputs/Setup\.ps1$|^work/linux/(claude-egress-guard|network\.nft)$",
    "resume": r"^outputs/Setup\.ps1$|^work/linux/bootstrap\.sh$",
    "uninstall": r"^outputs/(Setup|Start-Claude-WSL)\.ps1$",
    "update": r"^outputs/Setup\.ps1$|^work/rebuild/guest/deploy\.py$",
}
# Not part of the installed product, or covered by the linux and windows jobs.
NO_WSL = r"^outputs/(Diagnose|Update-Project|Window)\.(ps1|cs)$|^panel/(webview2/|logo\.)|^work/rebuild/(?!guest/)|^work/tests/(?!Test-Windows\.ps1$|panel-live\.cjs$)"


def select(files):
    if files == ["full"]:
        return {"guest": True, "resume": True, "windows": True, "wsl": ALL}
    heavy = [f for f in files if not re.search(LIGHT, f)]
    match = lambda pattern: any(re.search(pattern, f) for f in heavy)
    if match(TESTS) or match(r"^work/tests/Test-Windows\.ps1$"):  # The tests themselves changed.
        return {"guest": match(TESTS) or match(GUEST), "resume": match(TESTS) or match(RESUME), "windows": True, "wsl": ALL}
    cases = ["new"] if any(not re.search(NO_WSL, f) for f in heavy) else []
    cases += [case for case in ALL if case in CASES and match(CASES[case])]
    return {"guest": match(GUEST), "resume": match(RESUME), "windows": bool(heavy), "wsl": cases}


if __name__ == "__main__":
    for name, value in select(sys.argv[1:]).items():
        print(f"{name}={json.dumps(value)}")
