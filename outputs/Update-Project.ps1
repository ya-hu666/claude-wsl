# Compare this copy with the published version, or replace its files with that version.
# Settings, passwords and downloads live in runtime/ under names that no archive contains.
param([Parameter(Mandatory)][ValidateSet('Check','Apply')][string]$Action, [string]$Sha,
    [string]$Repository = 'Claude-WSL2/claude-wsl', [string]$Root)
$ErrorActionPreference = 'Stop'
if ($PSVersionTable.PSEdition -eq 'Desktop') {
    # A PS7 parent may expose an incompatible Archive module to PowerShell 5.1.
    $native = Join-Path $PSHOME 'Modules'
    $env:PSModulePath = (@($native) + @($env:PSModulePath -split ';' | Where-Object { $_ -and $_ -ne $native })) -join ';'
}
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
    # Check the archive itself, never leftover files in the destination.
    $features = [ordered]@{
        '剪贴板会话复用' = [ordered]@{
            'outputs/Clipboard-Bridge.cs' = 'CLAUDE_CLIPBOARD_MODE=attach-v1'
            'work/linux/claude-clipboard-bridge' = '--attach'
        }
        '窗口尺寸调整' = @{'outputs/Start-Trial-Desktop.ps1' = 'CLAUDE_TRIAL_SIZE'}
        '密钥环自动解锁' = [ordered]@{
            'outputs/Keyring.ps1' = 'Write-KeyringPassword'
            'outputs/Clipboard-Bridge.cs' = 'keyring-v1'
            'work/linux/claude-trial-desktop' = 'keyring-v1'
            'work/linux/claude-trial-session' = 'claude-unlock-keyring'
        }
        '桌面图标管理' = @{'work/rebuild/guest/deploy.py' = 'prepare_desktop_icons'}
        'Xfce 会话保护' = [ordered]@{
            'work/linux/claude-trial-desktop' = 'xfce-status'
            'work/linux/claude-trial-session' = 'CLAUDE_XFCE_TRIAL'
            'work/linux/claude-browser' = 'CLAUDE_XFCE_TRIAL'
            'work/linux/claude-open-file' = 'CLAUDE_XFCE_TRIAL'
            'work/linux/claude-desktop-isolated' = 'CLAUDE_XFCE_TRIAL'
            'work/linux/claude-files' = 'CLAUDE_XFCE_TRIAL'
        }
        '文件粘贴' = [ordered]@{
            'outputs/Start-Claude-WSL.ps1' = 'Clipboard-Files.ps1'
            'outputs/Clipboard-Files.ps1' = 'Clipboard-Files.cs'
            'outputs/Clipboard-Files.cs' = 'claude-clipboard-files'
        }
    }
    $issues = @()
    foreach ($feature in $features.Keys) {
        foreach ($name in $features[$feature].Keys) {
            $file = Join-Path $source $name
            if (!(Test-Path -LiteralPath $file -PathType Leaf)) {
                $issues += "$feature 缺少文件 $name"
            } elseif (![IO.File]::ReadAllText($file).Contains($features[$feature][$name])) {
                $issues += "$feature 不兼容（$name）"
            }
        }
    }
    foreach ($name in 'work/rebuild/guest/files.json','outputs/program-files.list') {
        if (!(Test-Path -LiteralPath (Join-Path $source $name) -PathType Leaf)) {
            $issues += "缺少安装清单 $name"
        }
    }
    $cancel = "已取消更新至 $($Sha.Substring(0,7))，现有版本保持不变。"
    if ($issues.Count) { throw "$cancel$($issues -join '；')。请等待兼容版本。" }
    try {
        $manifest = [IO.File]::ReadAllText((Join-Path $source 'work/rebuild/guest/files.json')) | ConvertFrom-Json
    } catch { throw "${cancel}无法解析安装清单 work/rebuild/guest/files.json。" }
    $program = [IO.File]::ReadAllLines((Join-Path $source 'outputs/program-files.list'))
    foreach ($name in 'outputs/Clipboard-Files.cs','outputs/Clipboard-Files.ps1','outputs/Keyring.ps1') {
        if ($name -cnotin $program) { $issues += "程序清单缺少 $name" }
    }
    foreach ($name in 'claude-clipboard-files','claude-clipboard-target','claude-clipboard-terminal',
            'claude-trial-desktop','claude-trial-session','claude-clipboard-bridge','claude_trial_launch.py',
            'claude-trial-app','claude-browser','claude-desktop-isolated','claude-unlock-keyring','claude-open-file','claude-files',
            'claude-restore-icons','claude-restore-icons.desktop','icon-trial-terminal.desktop','icon-trial-files.desktop',
            'icon-trial-claude.desktop','icon-trial-firefox.desktop') {
        $rows = @($manifest | Where-Object { $_.source -ceq $name })
        if ($rows.Count -ne 1 -or "work/linux/$name" -cnotin $program -or
            !(Test-Path -LiteralPath (Join-Path $source "work/linux/$name") -PathType Leaf) -or
            ($name.StartsWith('icon-trial-') -and !$rows[0].path.StartsWith('/usr/local/share/claude-trial/defaults/'))) {
            $issues += "安装清单或文件不匹配（work/linux/$name）"
        }
    }
    if ($issues.Count) { throw "$cancel$($issues -join '；')。请等待兼容版本。" }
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
