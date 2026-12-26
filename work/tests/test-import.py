"""python3 work/tests/test-import.py: the Linux halves of importing and exporting, without WSL."""
import base64, io, os, re, subprocess, sys, tempfile, time, zipfile
from pathlib import Path

outputs = Path(__file__).resolve().parents[2] / 'outputs'


def embedded(file, name):
    return re.search(rf"^\${name} = @'\n(.*?)\n'@", (outputs / file).read_text('utf-8-sig'), re.S | re.M)[1]


def python(code, home, *arguments, data=b''):
    return subprocess.run([sys.executable, '-I', '-c', code, *arguments], input=data, capture_output=True, env={**os.environ, 'HOME': str(home)})


def stream(files):
    result = b''
    for name, data in files.items():
        encoded = base64.b64encode(name.encode()).decode()
        result += f'D {encoded}\n'.encode() if data is None else f'F {len(data)} {encoded}\n'.encode() + data
    return result + b'E\n'


receive, send, imports = embedded('Import-to-WSL.ps1', 'receiver'), embedded('Manage-Projects.ps1', 'sender'), embedded('Manage-Projects.ps1', 'imports')
b64 = lambda s: base64.b64encode(s.encode()).decode()
with tempfile.TemporaryDirectory() as temp:
    home = Path(temp) / 'home'
    source = Path(temp) / 'source'
    source.mkdir()
    home.mkdir()
    git = lambda where, *a: subprocess.run(['git', '-C', str(where), '-c', 'user.name=t', '-c', 'user.email=t@t', *a], check=True, capture_output=True, text=True).stdout
    git(source, 'init', '-q')
    (source / 'gradlew').write_bytes(b'#!/bin/sh\necho built\n')
    (source / 'gradlew').chmod(0o755)
    (source / 'readme.txt').write_bytes(b'a\nb\n')
    (source / 'image.bin').write_bytes(b'\0\r\n\1')
    git(source, 'add', '-A')
    git(source, 'commit', '-qm', 'x')
    # The same repository as Git for Windows checks it out.
    git(source, 'config', 'core.autocrlf', 'true')
    for name in ('gradlew', 'readme.txt'):
        (source / name).unlink()
    git(source, 'checkout', '--', '.')
    files = {'项目 a': None}
    for path in sorted(source.rglob('*')):
        files['项目 a/' + str(path.relative_to(source))] = None if path.is_dir() else path.read_bytes()
    assert files['项目 a/readme.txt'] == b'a\r\nb\r\n'
    r = python(receive, home, '20260101-000000-abcd', 'project', b64('项目 a'), data=stream(files))
    assert r.returncode == 0, r.stderr.decode()
    project = home / 'projects/项目 a'
    assert r.stdout.decode().splitlines()[0] == f'P {project}'
    assert subprocess.run([str(project / 'gradlew')], capture_output=True, text=True).stdout == 'built\n'
    assert git(project, 'status', '--porcelain') == '', git(project, 'status', '--porcelain')
    assert os.listdir(home / 'projects') == ['项目 a']
    r = python(receive, home, '20260101-000001-abcd', 'project', b64('项目 a'), data=stream(files))
    assert r.returncode and '同名项目' in r.stderr.decode()
    print('ok   a Windows repository runs its scripts and shows no changes')

    linked = {'task/.git': b'gitdir: C:/repo/.git/worktrees/task\n', 'task/edit': b'new'}
    r = python(receive, home, '20260101-000005-abcd', 'project', b64('task'), data=stream(linked))
    task = home / 'projects/task'
    assert r.returncode == 0 and 'N ' in r.stdout.decode() and 'git worktree add' in r.stdout.decode()
    assert not (task / '.git').exists() and (task / 'edit').read_bytes() == b'new'
    print('ok   linked worktree imports files with a warning')

    r = python(receive, home, '20260101-000002-abcd', 'files', b64('x'), data=stream({'a b.sh': b'#!/bin/sh\r\n', 'z.txt': b'x\r\n'}))
    batch = home / 'Downloads/Imports/20260101-000002-abcd'
    assert r.stdout.decode().splitlines() == [f'P {batch}/a b.sh', f'P {batch}/z.txt']
    assert (batch / 'a b.sh').read_bytes() == b'#!/bin/sh\r\n', 'single files stay as they are'
    for bad in ('../x', '/x', 'a/../../x'):
        assert python(receive, home, '20260101-000003-abcd', 'files', b64('x'), data=stream({bad: b''})).returncode
    assert python(receive, home, '20260101-000004-abcd', 'files', b64('x'), data=stream({'a': b'1234'})[:-4]).returncode
    assert os.listdir(home / 'Downloads/Imports') == [batch.name], 'nothing incomplete is left'
    print('ok   plain imports')

    (project / 'node_modules/x').mkdir(parents=True)
    (project / 'node_modules/x/y').write_text('y')
    (project / 'link').symlink_to('/etc/passwd')
    r = python(send, home, b64('项目 a'))
    archive = zipfile.ZipFile(io.BytesIO(r.stdout))
    assert archive.testzip() is None and archive.read('项目 a/readme.txt') == (project / 'readme.txt').read_bytes()
    assert not [n for n in archive.namelist() if 'node_modules' in n or n.endswith('link')]
    assert 'node_modules' in r.stderr.decode() and 'link' in r.stderr.decode()
    for bad in ('..', '../home', '', 'missing'):
        assert python(send, home, b64(bad)).returncode
    print('ok   export')

    if os.geteuid() != 0:
        private = project / 'private'
        private.mkdir()
        (private / 'important').write_bytes(b'data')
        private.chmod(0)
        try:
            r = python(send, home, b64(project.name))
            assert r.returncode and str(private) in r.stderr.decode(), r.stderr
        finally:
            private.chmod(0o700)
        print('ok   unreadable directory fails export')

    assert python(imports, home).stdout.decode().startswith(batch.name + '\t0.0 MB\ta b.sh')
    active = '20260101-000006-abcd1234'
    staging = batch.parent / f'.{active}.partial'
    other = batch.parent / 'personal'
    other.mkdir()
    with subprocess.Popen([sys.executable, '-I', '-c', receive, active, 'folder', b64('assets')],
                          stdin=subprocess.PIPE, stdout=subprocess.PIPE, env={**os.environ, 'HOME': str(home)}) as proc:
        proc.stdin.write(stream({'assets/one': b'first'})[:-2])
        proc.stdin.flush()
        for _ in range(500):
            if (staging / 'assets/one').exists():
                break
            time.sleep(0.01)
        assert (staging / 'assets/one').exists()
        listed = python(imports, home).stdout.decode().splitlines()
        assert [line.split('\t')[0] for line in listed] == [batch.name]
        assert python(imports, home, batch.name, staging.name, other.name).returncode == 0
        proc.communicate(stream({'assets/two': b'second'}), timeout=10)
        assert proc.returncode == 0
    assets = batch.parent / active / 'assets'
    assert other.exists() and (assets / 'one').read_bytes() == b'first' and (assets / 'two').read_bytes() == b'second'
    assert not batch.exists() and project.exists()
    print('ok   clean up')
