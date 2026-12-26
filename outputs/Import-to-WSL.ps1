# Copy files or one folder into ~/Downloads/Imports of the workspace through WSL stdin.
# -Project puts the folder into ~/projects instead. -Clipboard takes a copied image or copied files.
# Uses no drive mount, network share or root privileges, and runs nothing that it copies.
param([string[]]$Path, [switch]$Folder, [switch]$Project, [switch]$Clipboard)
$ErrorActionPreference = 'Stop'
$env:WSL_UTF8 = '1'
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
. (Join-Path $PSScriptRoot 'Native-Process.ps1')
if ($Project) { $Folder = $true }
# Package managers recreate these, usually with links and programs that only run on Windows.
$generated = 'node_modules', '.venv', 'venv', '__pycache__', '.gradle', '.next', '.nuxt', '.turbo', '.pytest_cache'

# Stream: "D <base64 path>", "F <size> <base64 path>" followed by the bytes, then "E".
# Windows tar.exe is not used because it cannot represent names outside the system code page.
$receiver = @'
import base64, os, shutil, subprocess, sys
from pathlib import Path
batch, mode = sys.argv[1:3]
if not batch or any(c not in '0123456789abcdef-' for c in batch):
    raise SystemExit('Invalid batch')
root = Path.home() / ('projects' if mode == 'project' else 'Downloads/Imports')
if mode == 'project':
    project = base64.b64decode(sys.argv[3], validate=True).decode('utf-8')
    if project in ('', '.', '..') or '/' in project or os.path.lexists(root / project):
        raise SystemExit('projects 里已经有同名项目：' + project + '。请先改名或移走。')
root.mkdir(mode=0o700, parents=True, exist_ok=True)
if root.resolve() != root:
    raise SystemExit('The import directory must not be a symbolic link')
staging = root / ('.' + batch + '.partial')
staging.mkdir(mode=0o700)
stream = sys.stdin.buffer
windows_text, repositories, converted = [], [], []
def after(path):
    # Windows stores no permission to run, and a script with Windows line endings cannot run here.
    inner = path.relative_to(staging).parts
    if '.git' in inner:
        if inner[-2:] == ('.git', 'config'):
            repositories.append(path.parent.parent)
        return
    with path.open('rb') as file:
        head = file.read(8192)
    if head.startswith(b'#!'):
        path.chmod(0o700)
        if mode != 'files' and head.split(b'\n', 1)[0].endswith(b'\r') and path.stat().st_size < 10 << 20:
            path.write_bytes(path.read_bytes().replace(b'\r\n', b'\n'))
            converted.append(path)
            return
    if b'\r\n' in head and b'\0' not in head:
        windows_text.append(path)
def target(encoded):
    parts = base64.b64decode(encoded, validate=True).decode('utf-8').split('/')
    if any(p in ('', '.', '..') or chr(0) in p or chr(92) in p for p in parts):
        raise ValueError('Unsafe path')
    path = staging.joinpath(*parts)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    return path
try:
    while True:
        kind, *fields = stream.readline().decode('ascii').split()
        if kind == 'E':
            break
        if kind == 'D':
            target(fields[0]).mkdir(mode=0o700, exist_ok=True)
            continue
        remaining = int(fields[0])
        path = target(fields[1])
        with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), 'wb') as output:
            while remaining:
                data = stream.read(min(remaining, 1 << 20))
                if not data:
                    raise ValueError('Transfer interrupted')
                output.write(data)
                remaining -= len(data)
        after(path)
    def git(repository, *arguments):
        # A copied repository can name programs in its settings. None of them may start.
        return subprocess.run(['/usr/bin/git', '-c', 'core.fsmonitor=false', '-c', 'core.hooksPath=/dev/null',
                               '-C', str(repository), *arguments], check=True, capture_output=True, text=True).stdout
    crlf = 0
    for repository in repositories:
        # The index holds Unix line endings and permissions, so compare the files that way.
        settings = {'core.fileMode': 'false'}
        if any(repository in path.parents for path in windows_text):
            settings['core.autocrlf'] = 'input'
            crlf += 1
        for name, value in settings.items():
            git(repository, 'config', name, value)
        for path in converted:
            if repository not in path.parents:
                continue
            # git trusts the recorded size, so an unchanged script needs a fresh entry.
            name = str(path.relative_to(repository))
            entry = git(repository, 'ls-files', '-s', '--', ':(literal)' + name).split()
            if entry and entry[1] == git(repository, 'hash-object', '--no-filters', '--', name).strip():
                git(repository, 'update-index', '--cacheinfo', f'{entry[0]},{entry[1]},{name}')
    tops = sorted(path.name for path in staging.iterdir())
    if mode == 'project':
        pointer = staging / project / '.git'
        linked = False
        if pointer.is_file():
            with pointer.open('rb') as file:
                linked = file.read(8) == b'gitdir: '
            if linked:
                pointer.unlink()
        os.rename(staging / project, root / project)
        staging.rmdir()
        print('P', root / project)
        if linked:
            print('N', '项目的 .git 指向外部仓库，只导入了工作区文件，Git 历史和分支不可用。请先导入主仓库，再在 WSL 内用 git worktree add 创建工作树。')
    else:
        os.rename(staging, root / batch)
        for name in tops:
            print('P', root / batch / name)
    if converted:
        print('N', f'{len(converted)} 个脚本已改成 Linux 换行符，可以直接运行。')
    if crlf:
        print('N', '仓库里的文件是 Windows 换行符，已设置 git（core.autocrlf=input），不会显示成修改。')
except BaseException:
    shutil.rmtree(staging, ignore_errors=True)
    raise
'@

function Select-Source {
    Add-Type -AssemblyName System.Windows.Forms
    if ($Folder) {
        $dialog = New-Object Windows.Forms.FolderBrowserDialog
        $dialog.Description = if ($Project) { '选择要放进 projects 的项目文件夹' } else { '选择要复制到 Claude-WSL 的文件夹（包含子目录）' }
        $dialog.ShowNewFolderButton = $false
    } else {
        $dialog = New-Object Windows.Forms.OpenFileDialog
        $dialog.Title = '选择要复制到 Claude-WSL 的文件（可多选）'
        $dialog.Filter = '所有文件 (*.*)|*.*'
        $dialog.Multiselect = $true
    }
    try {
        if ($dialog.ShowDialog() -ne [Windows.Forms.DialogResult]::OK) { Write-Host '已取消，没有导入。'; exit 0 }
        if ($Folder) { $dialog.SelectedPath } else { $dialog.FileNames }
    } finally { $dialog.Dispose() }
}
# A copied image becomes a PNG file. Returns the paths to import.
function Read-Clipboard {
    Add-Type -AssemblyName System.Windows.Forms, System.Drawing
    $board = [Windows.Forms.Clipboard]
    if ($board::ContainsFileDropList()) { return @($board::GetFileDropList()) }
    if (!$board::ContainsImage()) { throw '剪贴板里没有图片或文件。请先截图，或在资源管理器里复制文件。' }
    $script:scratch = Join-Path ([IO.Path]::GetTempPath()) ('claude-wsl-paste-' + [Guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $scratch
    $file = Join-Path $scratch ('screenshot-' + [DateTime]::Now.ToString('yyyyMMdd-HHmmss') + '.png')
    $image = $board::GetImage()
    try { $image.Save($file, [Drawing.Imaging.ImageFormat]::Png) } finally { $image.Dispose() }
    $file
}
# Everything below a folder. Links are listed, never followed: they can point anywhere.
function Get-Tree([string]$Directory) {
    foreach ($child in Get-ChildItem -LiteralPath $Directory -Force) {
        if ($child.Attributes -band [IO.FileAttributes]::ReparsePoint) { $links.Add($child.FullName); continue }
        if ($child.PSIsContainer -and $Project -and $generated -contains $child.Name) { $omitted.Add($child.FullName); continue }
        $child
        if ($child.PSIsContainer) { Get-Tree $child.FullName }
    }
}
function Write-Skipped([string]$Title, $Paths) {
    if (!$Paths.Count) { return }
    Write-Host "$Title（$($Paths.Count) 个）：" -ForegroundColor Yellow
    $Paths | Select-Object -First 10 | ForEach-Object { Write-Host "  $_" }
    if ($Paths.Count -gt 10) { Write-Host '  ……' }
}
function Send-Line($Stream, [string]$Text) {
    $bytes = [Text.Encoding]::ASCII.GetBytes($Text + "`n")
    $Stream.Write($bytes, 0, $bytes.Length)
}
function Send-Item($Stream, $Item, [string]$Base) {
    $relative = $Item.FullName.Substring($Base.Length).TrimStart('\', '/').Replace('\', '/')
    $name = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($relative))
    if ($Item.PSIsContainer) { Send-Line $Stream "D $name"; return }
    $source = [IO.File]::Open($Item.FullName, 'Open', 'Read', 'ReadWrite')
    try {
        # The size is fixed now, so a file that is still being written cannot corrupt the stream.
        $remaining = $source.Length
        Send-Line $Stream "F $remaining $name"
        while ($remaining -gt 0) {
            $count = $source.Read($buffer, 0, [Math]::Min($remaining, $buffer.Length))
            if ($count -eq 0) { throw "复制过程中文件变小了：$($Item.FullName)" }
            $Stream.Write($buffer, 0, $count)
            $remaining -= $count
        }
    } finally { $source.Dispose() }
}

$process = $null
$scratch = $null
$links = New-Object Collections.Generic.List[string]
$omitted = New-Object Collections.Generic.List[string]
try {
    if ($Clipboard) {
        $Path = @(Read-Clipboard)
        if ($Path.Count -eq 1 -and (Test-Path -LiteralPath $Path[0] -PathType Container)) { $Folder = $true }
    }
    if (!$Path) { $Path = @(Select-Source) }
    $items = @(foreach ($entry in $Path) {
        $item = Get-Item -LiteralPath $entry -Force
        if ($item.PSIsContainer -ne $Folder.IsPresent) { throw "文件请用 import-files，文件夹请用 import-folder：$entry" }
        if ($Folder -and !$item.Parent) { throw '请选择普通文件夹，不要选择整个磁盘。' }
        if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw "不能导入链接或云端占位文件，请先下载或换成普通文件：$($item.FullName)" }
        $item
        if ($Folder) { Get-Tree $item.FullName }
    })
    if ($Project -and $Path.Count -ne 1) { throw '一次只能导入一个项目。' }

    Write-Host '正在复制……'
    $batch = [DateTime]::Now.ToString('yyyyMMdd-HHmmss') + '-' + [Guid]::NewGuid().ToString('N').Substring(0, 8)
    $process = Start-NativeProcess (Join-Path $env:SystemRoot 'System32/wsl.exe') -RedirectInput @(
        '-d', 'Claude-WSL', '-u', 'claude', '--exec', '/usr/bin/python3', '-I', '-c', $receiver, $batch,
        $(if ($Project) { 'project' } elseif ($Folder) { 'folder' } else { 'files' }), [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($items[0].Name)))
    $output = $process.StandardOutput.ReadToEndAsync()
    $errors = $process.StandardError.ReadToEndAsync()
    $stream = $process.StandardInput.BaseStream
    $buffer = New-Object byte[] 1048576
    try {
        $base = if ($Folder) { $items[0].Parent.FullName } else { $null }
        foreach ($item in $items) { Send-Item $stream $item $(if ($Folder) { $base } else { $item.DirectoryName }) }
        Send-Line $stream 'E'
    } catch [IO.IOException] {
        # The receiver explains a broken pipe better than this side can.
        if (!$process.WaitForExit(2000)) { throw }
    } finally { try { $stream.Dispose() } catch [IO.IOException] { } }
    $process.WaitForExit()
    if ($process.ExitCode -ne 0) { throw ('导入失败，没有留下不完整的文件：' + $errors.Result) }
    $lines = @($output.Result -split "`n" | Where-Object { $_ })
    $paths = @($lines | Where-Object { $_ -clike 'P *' } | ForEach-Object { $_.Substring(2) })
    Write-Host '已导入到：' -ForegroundColor Green
    $paths | ForEach-Object { Write-Host "  $_" }
    $lines | Where-Object { $_ -clike 'N *' } | ForEach-Object { Write-Host $_.Substring(2) }
    Write-Skipped '没有复制可重新生成的目录，请在 Linux 里重新安装依赖' $omitted
    Write-Skipped '没有复制链接或云端占位文件' $links
    if ($Project) { Write-Host ('在界面点“启动 Claude Code”，就能选择 {0}。' -f $items[0].Name) }
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [Windows.Forms.Clipboard]::SetText($paths -join "`n")
        Write-Host '路径已复制，在 Claude Code 里直接粘贴即可。'
    } catch { Write-Host '文件已导入，路径未能复制到剪贴板。请手动复制上方路径。' -ForegroundColor Yellow }
} catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
} finally {
    if ($process) { $process.Dispose() }
    if ($scratch) { Remove-Item -LiteralPath $scratch -Recurse -Force -ErrorAction SilentlyContinue }
}
