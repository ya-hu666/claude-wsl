# Small jobs for the control panel and the launcher, so that nobody has to type commands.
param([Parameter(Mandatory)][ValidateSet('node','webview2','wsl','nat','shortcut')][string]$Task)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$env:WSL_UTF8 = '1'
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
$root = Split-Path -Parent $PSScriptRoot
$wsl = Join-Path $env:SystemRoot 'System32/wsl.exe'
. (Join-Path $PSScriptRoot 'Download.ps1')

# A private copy of Node.js: no administrator rights and no change to PATH.
function Install-Node {
    Write-Host '第一次使用，正在准备界面需要的 Node.js（约 30 MB）……'
    $base = 'https://nodejs.org/dist/latest-v22.x/'
    $entry = [regex]::Match((Get-WebText ($base + 'SHASUMS256.txt')), '(?m)^([0-9a-f]{64})\s+(node-v22[0-9.]+-win-x64\.zip)\s*$')
    if (!$entry.Success) { throw '没有找到 Node.js 下载。' }
    $work = Join-Path ([IO.Path]::GetTempPath()) ('claude-wsl-node-' + [Guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $work
    try {
        $archive = Join-Path $work 'node.zip'
        Save-Download ($base + $entry.Groups[2].Value) $archive $entry.Groups[1].Value
        Expand-Archive -LiteralPath $archive -DestinationPath $work
        $target = Join-Path $root 'runtime/node'
        $null = New-Item -ItemType Directory -Force -Path $target
        $folder = [IO.Path]::GetFileNameWithoutExtension($entry.Groups[2].Value)
        foreach ($name in 'node.exe', 'LICENSE') { Copy-Item -LiteralPath (Join-Path $work "$folder/$name") -Destination $target -Force }
    } finally { Remove-Item -LiteralPath $work -Recurse -Force }
}
# Windows 11 and current Windows 10 have it. This installs it for the current user only.
function Install-WebView {
    $file = Join-Path ([IO.Path]::GetTempPath()) ('claude-wsl-webview2-' + [Guid]::NewGuid().ToString('N') + '.exe')
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    try {
        Invoke-WebRequest -UseBasicParsing -TimeoutSec 120 -Uri 'https://go.microsoft.com/fwlink/p/?LinkId=2124703' -OutFile $file
        $signature = Get-AuthenticodeSignature -LiteralPath $file
        if ($signature.Status -ne 'Valid' -or $signature.SignerCertificate.Subject -notmatch 'O=Microsoft Corporation') { throw 'WebView2 的签名不正确，没有安装。' }
        $process = Start-Process -FilePath $file -ArgumentList '/silent', '/install' -Wait -PassThru
        if ($process.ExitCode -ne 0) { throw "WebView2 没有装好（$($process.ExitCode)）。" }
    } finally { Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue }
}
function Install-Wsl {
    # Windows asks for administrator rights. --no-distribution leaves the choice of Linux to setup.
    $command = "& '$wsl' --install --no-distribution; & '$wsl' --update; exit `$LASTEXITCODE"
    $encoded = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($command))
    try {
        $process = Start-Process -FilePath (Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/powershell.exe') -Verb RunAs -Wait -PassThru `
            -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-EncodedCommand', $encoded)
    } catch { throw '没有获得管理员权限，WSL 没有安装。' }
    if ($process.ExitCode -ne 0) { throw 'WSL 没有装好。请先运行 Windows 更新并重启电脑，再试一次。' }
}
function Set-NatMode {
    $file = Join-Path $env:USERPROFILE '.wslconfig'
    $text = [IO.File]::ReadAllText($file)
    Copy-Item -LiteralPath $file -Destination ($file + '.claude-wsl-backup') -Force
    $text = [regex]::Replace($text, '(?im)^(\s*networkingMode\s*=)', '# $1')
    [IO.File]::WriteAllText($file, $text, (New-Object Text.UTF8Encoding($false)))
    & $wsl --shutdown
}
function New-Shortcut {
    $shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path ([Environment]::GetFolderPath('Desktop')) 'Claude-WSL.lnk'))
    $shortcut.TargetPath = Join-Path $root 'Claude-WSL.cmd'
    $shortcut.WorkingDirectory = $root
    $shortcut.WindowStyle = 7
    $shortcut.IconLocation = (Join-Path $root 'panel\logo.ico') + ',0'
    $shortcut.Save()
}
try {
    switch ($Task) {
        'node' { Install-Node }
        'webview2' { Install-WebView }
        'wsl' { Install-Wsl }
        'nat' { Set-NatMode }
        'shortcut' { New-Shortcut }
    }
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
}
