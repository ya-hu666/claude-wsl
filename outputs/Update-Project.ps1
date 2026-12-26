# Compare this copy with the published version, or replace its files with that version.
# Settings, passwords and downloads live in runtime/ under names that no archive contains.
param([Parameter(Mandatory)][ValidateSet('Check','Apply')][string]$Action, [string]$Sha,
    [string]$Repository = 'Claude-WSL2/claude-wsl', [string]$Root)
$ErrorActionPreference = 'Stop'
# Windows PowerShell does not know $PSScriptRoot yet while it reads the parameters.
if (!$Root) { $Root = Split-Path -Parent $PSScriptRoot }
$ProgressPreference = 'SilentlyContinue'
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$headers = @{'User-Agent'='claude-wsl-setup'}
$work = $null
try {
    if ($Action -eq 'Check') {
        $commit = Invoke-RestMethod -UseBasicParsing -TimeoutSec 20 -Headers $headers -Uri "https://api.github.com/repos/$Repository/commits/main"
        # Windows PowerShell keeps the text, newer versions return a date.
        Write-Output ($commit.sha + ' ' + ([DateTime]$commit.commit.committer.date).ToUniversalTime().ToString('yyyy-MM-dd'))
        exit 0
    }
    if ($Sha -cnotmatch '^[0-9a-f]{40}$') { throw '版本号不正确。' }
    if (Test-Path -LiteralPath (Join-Path $Root '.git')) { throw '这份程序是用 Git 克隆的，请运行 git pull 更新。' }
    $work = Join-Path ([IO.Path]::GetTempPath()) ('claude-wsl-update-' + [Guid]::NewGuid().ToString('N'))
    $null = New-Item -ItemType Directory -Path $work
    $archive = Join-Path $work 'new.zip'
    try { Invoke-WebRequest -UseBasicParsing -TimeoutSec 300 -Headers $headers -Uri "https://codeload.github.com/$Repository/zip/$Sha" -OutFile $archive }
    catch { throw "下载新版失败，程序没有改动：$($_.Exception.Message)" }
    Expand-Archive -LiteralPath $archive -DestinationPath (Join-Path $work 'new')
    $source = (Get-ChildItem -LiteralPath (Join-Path $work 'new') -Directory | Select-Object -First 1).FullName
    # Everything is complete before the first file is replaced.
    foreach ($name in 'Claude-WSL.cmd', 'panel/server.cjs', 'outputs/Setup.ps1') {
        if (!(Test-Path -LiteralPath (Join-Path $source $name) -PathType Leaf)) { throw '下载的新版不完整，程序没有改动。' }
    }
    if (!([IO.File]::ReadAllText((Join-Path $source 'version.txt'))).StartsWith($Sha)) { throw '下载的版本与预期不符，程序没有改动。' }
    # The version comes last, so an interrupted update is offered again.
    $files = @(Get-ChildItem -LiteralPath $source -Recurse -File -Force | Sort-Object { $_.Name -eq 'version.txt' })
    foreach ($file in $files) {
        $target = Join-Path $Root $file.FullName.Substring($source.Length + 1)
        $null = New-Item -ItemType Directory -Force -Path (Split-Path -Parent $target)
        Copy-Item -LiteralPath $file.FullName -Destination $target -Force
    }
    Write-Output "已更新 $($files.Count) 个文件。"
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
} finally { if ($work) { Remove-Item -LiteralPath $work -Recurse -Force -ErrorAction SilentlyContinue } }
