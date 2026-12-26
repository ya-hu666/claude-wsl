# Export one project to Windows, or delete earlier imports. Nothing in the workspace runs.
param([Parameter(Mandatory)][ValidateSet('Export','Clean')][string]$Action, [string]$Name, [string]$Destination, [switch]$Yes)
$ErrorActionPreference = 'Stop'
$env:WSL_UTF8 = '1'
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
. (Join-Path $PSScriptRoot 'Native-Process.ps1')
$wsl = Join-Path $env:SystemRoot 'System32/wsl.exe'

$sender = @'
import base64, os, sys, zipfile
from pathlib import Path
root = Path.home() / 'projects'
name = base64.b64decode(sys.argv[1]).decode('utf-8')
if name in ('', '.', '..') or '/' in name or (root / name).is_symlink() or not (root / name).is_dir():
    raise SystemExit('没有找到项目：' + name)
generated = {'node_modules', '.venv', 'venv', '__pycache__', '.gradle', '.next', '.nuxt', '.turbo', '.pytest_cache'}
omitted, links = [], []
def scan_error(error):
    raise SystemExit(f'无法读取目录 {error.filename}：{error.strerror}')

with zipfile.ZipFile(sys.stdout.buffer, 'w', zipfile.ZIP_DEFLATED, compresslevel=1, strict_timestamps=False) as archive:
    for folder, folders, files in os.walk(root / name, onerror=scan_error):
        here = Path(folder)
        for entry in list(folders):
            path = here / entry
            if path.is_symlink() or entry in generated:
                folders.remove(entry)
                (links if path.is_symlink() else omitted).append(str(path.relative_to(root)))
        if not folders and not files:
            archive.write(here, here.relative_to(root))
        for entry in files:
            path = here / entry
            if path.is_symlink() or not path.is_file():
                links.append(str(path.relative_to(root)))
            else:
                archive.write(path, path.relative_to(root))
for title, paths in (('没有导出可重新生成的目录', omitted), ('没有导出链接', links)):
    if paths:
        print(f'{title}（{len(paths)} 个）：' + '、'.join(paths[:10]), file=sys.stderr)
'@
# Lists all batches, or deletes the ones that are named.
$imports = @'
import re, shutil, sys
from pathlib import Path
root = Path.home() / 'Downloads/Imports'
chosen = sys.argv[1:]
for batch in sorted(root.iterdir()) if root.is_dir() else []:
    # Only published batches, never a receiver's .<batch>.partial or unrelated folders.
    if not re.fullmatch(r'[0-9]{8}-[0-9]{6}-[0-9a-f]+', batch.name):
        continue
    if batch.is_symlink() or not batch.is_dir():
        continue
    if chosen:
        if batch.name in chosen:
            shutil.rmtree(batch)
        continue
    size = sum(f.lstat().st_size for f in batch.rglob('*') if f.is_file() and not f.is_symlink())
    print(batch.name, f'{size / 1048576:.1f} MB', '、'.join(sorted(p.name for p in batch.iterdir())[:5]), sep='\t')
'@
$list = @'
from pathlib import Path
found = [p for p in (Path.home() / 'projects').iterdir() if p.is_dir() and not p.is_symlink() and not p.name.startswith('.')]
for p in sorted(found, key=lambda p: -p.stat().st_mtime):
    print(p.name)
'@
function Start-Python([string]$Code, [string[]]$Arguments) {
    Start-NativeProcess $wsl (@('-d', 'Claude-WSL', '-u', 'claude', '--exec', '/usr/bin/python3', '-I', '-c', $Code.Replace("`r", '')) + $Arguments)
}
function Invoke-Python([string]$Code, [string[]]$Arguments) {
    $process = Start-Python $Code $Arguments
    $errors = $process.StandardError.ReadToEndAsync()
    $text = $process.StandardOutput.ReadToEnd()
    $process.WaitForExit()
    if ($process.ExitCode -ne 0) { throw $errors.Result.Trim() }
    $text -split "`n" | Where-Object { $_ }
}

$pasteOwned = $false
$pasteLock = $null
try {
    if ($Action -eq 'Clean') {
        $pasteLock = [Threading.Mutex]::new($false, 'Local\ClaudeWSL-FilePaste')
        try { $pasteOwned = $pasteLock.WaitOne(0) }
        catch [Threading.AbandonedMutexException] { $pasteOwned = $true }
        if (!$pasteOwned) { throw '正在粘贴文件或维护环境，请稍后重试。' }
        $batches = @(Invoke-Python $imports @())
        if (!$batches.Count) { Write-Host '没有以前导入的文件。'; exit 0 }
        Write-Host '以前导入的文件（批次、大小、内容）：'
        $batches | ForEach-Object { Write-Host "  $_" }
        Write-Host '会永久删除上面列出的全部内容。projects 里的项目不受影响。' -ForegroundColor Yellow
        if (!$Yes -and (Read-Host '输入 y 确认删除') -ne 'y') { Write-Host '已取消。'; exit 0 }
        $null = Invoke-Python $imports @($batches | ForEach-Object { ($_ -split "`t")[0] })
        Write-Host '已删除。' -ForegroundColor Green
        exit 0
    }

    if (!$Name) {
        $projects = @(Invoke-Python $list @())
        if (!$projects.Count) { throw 'projects 里还没有项目。' }
        for ($i = 0; $i -lt $projects.Count; $i++) { Write-Host "  $($i + 1)  $($projects[$i])" }
        $choice = 0
        if (![int]::TryParse((Read-Host '输入要导出的编号'), [ref]$choice) -or $choice -lt 1 -or $choice -gt $projects.Count) { throw '没有这个编号。' }
        $Name = $projects[$choice - 1]
    }
    if (!$Destination) { $Destination = (New-Object -ComObject Shell.Application).NameSpace('shell:Downloads').Self.Path }
    $safe = $Name
    foreach ($char in [IO.Path]::GetInvalidFileNameChars()) { $safe = $safe.Replace($char, '_') }
    $target = Join-Path $Destination ("$safe-" + [DateTime]::Now.ToString('yyyyMMdd-HHmmss') + '.zip')
    Write-Host '正在导出……'
    $process = Start-Python $sender @([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($Name)))
    $errors = $process.StandardError.ReadToEndAsync()
    $file = [IO.File]::Create("$target.partial")
    try { $process.StandardOutput.BaseStream.CopyTo($file) } finally { $file.Dispose() }
    $process.WaitForExit()
    if ($process.ExitCode -ne 0) { Remove-Item -LiteralPath "$target.partial"; throw "导出失败：$($errors.Result.Trim())" }
    Move-Item -LiteralPath "$target.partial" -Destination $target
    if ($errors.Result.Trim()) { Write-Host $errors.Result.Trim() -ForegroundColor Yellow }
    Write-Host "已导出到 $target" -ForegroundColor Green
    if ($env:CLAUDE_WSL_HOLD) { Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList ('/select,"' + $target + '"') }
} catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
} finally {
    if ($pasteOwned) { $pasteLock.ReleaseMutex() }
    if ($pasteLock) { $pasteLock.Dispose() }
}
