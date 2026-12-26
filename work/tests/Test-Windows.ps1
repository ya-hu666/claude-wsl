# Full test on a DISPOSABLE Windows machine with WSL 2: setup, panel, guard, imports and applications.
# A second mihomo on this machine plays the fixed exit, so the expected address is its own public one.
param(
    [Parameter(Mandatory)][string]$Image,
    [Parameter(Mandatory)][string]$Mihomo,
    # new: a first installation through the panel, then every function. Enough for most changes.
    # update, replace: the same functions after updating or replacing the first public version.
    # components, maintain: only adding components, or updating all packages.
    # reinstall: only the effect on another distribution, then a reinstallation.
    # uninstall: another folder takes over the settings, then removes everything.
    # resume: the first installation fails half-way and the panel continues it.
    [ValidateSet('new', 'update', 'replace', 'components', 'maintain', 'reinstall', 'uninstall', 'resume')][string]$Case = 'new',
    [string]$OldSource,         # Checkout of the first public version, for update and replace
    [string]$OldImage           # Snapshot of its installation. Created when missing
)
$ErrorActionPreference = 'Stop'
$env:WSL_UTF8 = '1'
[Console]::OutputEncoding = New-Object Text.UTF8Encoding($false)
$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath
$powershell = (Get-Process -Id $PID).Path
$functions = $Case -in 'new', 'update', 'replace'
$scratch = Join-Path ([IO.Path]::GetTempPath()) 'claude-wsl-test'
$null = New-Item -ItemType Directory -Force -Path $scratch
function Step($Name) { Write-Host "`n== $Name" }
function Invoke-Script($Script, [string[]]$Arguments) {
    & $powershell -NoProfile -STA -ExecutionPolicy Bypass -File (Join-Path $root "outputs/$Script") @Arguments
    if ($LASTEXITCODE -ne 0) { throw "$Script failed with $LASTEXITCODE" }
}
# In this process, because powershell.exe -File cannot pass arguments that start with a dash.
function Invoke-Launcher($Mode, [string[]]$Command) {
    & (Join-Path $root 'outputs/Start-Claude-WSL.ps1') -Mode $Mode -Command $Command
    # The offline report exits with 1 because the proxy is available; its checks are read instead.
    if ($LASTEXITCODE -ne 0 -and $Command -notcontains '--offline') { throw "$Mode failed with $LASTEXITCODE" }
}
function Test-OtherDistribution {
    & wsl.exe -d Claude-Other -u root --exec /usr/bin/python3 -c "import socket;socket.create_connection(('1.1.1.1',443),5)" | Out-Null
    $LASTEXITCODE -eq 0
}
function Confirm-That($Condition, $Text) {
    if (!$Condition) { throw "FAIL $Text" }
    Write-Host "ok   $Text"
}

$public = (Invoke-RestMethod -UseBasicParsing 'https://api.ipify.org').Trim()
$route = Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' | Sort-Object RouteMetric | Select-Object -First 1
$local = (Get-NetIPAddress -AddressFamily IPv4 -InterfaceIndex $route.InterfaceIndex | Select-Object -First 1).IPAddress
Write-Host "PowerShell $($PSVersionTable.PSVersion)"

if ($Case -eq 'new') {
    Step 'first start without Node.js'
    & $powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $root 'outputs/Assist.ps1') node
    Confirm-That ((& (Join-Path $root 'runtime/node/node.exe') --version) -like 'v22.*') 'a private Node.js is ready'
}

Step 'check'
Invoke-Script 'Setup.ps1' @('-CheckOnly')
if ($Case -in 'update', 'replace') {
    $distribution = Join-Path $env:LOCALAPPDATA 'Claude-WSL-Distro'
    if ($OldImage -and (Test-Path -LiteralPath $OldImage)) {
        Step 'restore the installed old version'
        & wsl.exe --import Claude-WSL $distribution $OldImage --version 2
        if ($LASTEXITCODE -ne 0) { throw 'The snapshot could not be imported.' }
    } else {
        Step 'install the old version'
        $OldSource = (Resolve-Path -LiteralPath $OldSource).ProviderPath
        & wsl.exe --import Claude-WSL $distribution $Image --version 2
        [IO.File]::WriteAllText((Join-Path $OldSource 'ip.txt'), $public)
        Push-Location $OldSource
        & wsl.exe -d Claude-WSL -u root --exec /bin/bash work/linux/bootstrap.sh ip.txt
        if ($LASTEXITCODE -ne 0) { throw 'The old version could not be installed.' }
        Pop-Location
        & wsl.exe --terminate Claude-WSL
        if ($OldImage) {
            # It never changes, so later runs start from here.
            Step 'save the installed old version'
            & wsl.exe --export Claude-WSL $OldImage
            if ($LASTEXITCODE -ne 0) { throw 'The snapshot could not be exported.' }
        }
    }
    & wsl.exe -d Claude-WSL -u claude --exec /usr/bin/cp /etc/hostname /home/claude/projects/keep.txt
    if ($Case -eq 'replace') {
        Step 'replace the old version'
        Invoke-Script 'Setup.ps1' @('-Reinstall', '-Yes', '-Components', 'core', '-Image', $Image, '-Mihomo', $Mihomo)
    } else {
        Step 'update the old version'
        # The new case downloads mihomo itself. GitHub limits how often a shared address may ask.
        Invoke-Script 'Setup.ps1' @('-Yes', '-Mihomo', $Mihomo)
    }
    & wsl.exe -d Claude-WSL -u claude --exec /usr/bin/test -s /home/claude/projects/keep.txt
    Confirm-That ($LASTEXITCODE -eq 0) 'projects are kept'
} elseif ($Case -in 'components', 'maintain', 'reinstall', 'uninstall') {
    Step 'install the core'
    Invoke-Script 'Setup.ps1' @('-Yes', '-Components', 'core', '-ExpectedIp', $public, '-Image', $Image, '-Mihomo', $Mihomo)
    # This machine is thrown away, so packages need not reach the disk one by one.
    & wsl.exe -d Claude-WSL -u root --exec /bin/sh -c 'echo force-unsafe-io >/etc/dpkg/dpkg.cfg.d/test'
} elseif ($Case -eq 'resume') {
    # apt reaches nothing through this proxy, so Ubuntu is there but the Linux account is not.
    foreach ($again in @(), @('-Reinstall')) {
        Step "a failed installation $again"
        & $powershell -NoProfile -STA -ExecutionPolicy Bypass -File (Join-Path $root 'outputs/Setup.ps1') -Yes -ExpectedIp $public -Components core -Image $Image -Mihomo $Mihomo -Proxy http://127.0.0.1:9 @again
        Confirm-That ($LASTEXITCODE -eq 1) 'it stops'
        & wsl.exe -d Claude-WSL -u root --exec /usr/bin/test -e /home/claude
        Confirm-That ($LASTEXITCODE -eq 1) 'before the Linux account exists'
        & wsl.exe -d Claude-WSL -u root --exec /usr/bin/test -e /root/first
        Confirm-That ($LASTEXITCODE -eq 1) 'in a new Ubuntu'
        & wsl.exe -d Claude-WSL -u root --exec /usr/bin/touch /root/first
    }
    & wsl.exe --terminate Claude-WSL
}

Step 'local exit'
$exitExe = Join-Path $scratch 'exit-proxy.exe'
Copy-Item -LiteralPath $Mihomo -Destination $exitExe -Force
# Two processes, as in reality: a subscription node and the fixed exit behind it.
function Start-TestProxy($Name, $Settings) {
    $folder = Join-Path $scratch $Name
    $null = New-Item -ItemType Directory -Force -Path $folder
    $file = Join-Path $folder 'config.yaml'
    [IO.File]::WriteAllText($file, (($Settings + @{'allow-lan'=$true; mode='direct'; ipv6=$false}) | ConvertTo-Json -Depth 5))
    Start-Process -FilePath $exitExe -ArgumentList @('-d', ('"' + $folder + '"'), '-f', ('"' + $file + '"')) -PassThru -WindowStyle Hidden -RedirectStandardOutput (Join-Path $scratch "$Name.log")
}
$exit = Start-TestProxy 'exit' @{'socks-port'=11080; 'bind-address'=$local; authentication=@('tester:test-password')}
$node = Start-TestProxy 'node' @{listeners=@(@{name='node'; type='shadowsocks'; port=19001; listen=$local; cipher='aes-128-gcm'; password='node-password'})}
try {
    Start-Sleep -Seconds 4
    Confirm-That (!$exit.HasExited -and !$node.HasExited) 'the local node and exit run'

    Step 'apply the configuration through the panel'
    # A new installation also goes through the panel, which downloads Ubuntu and mihomo.
    $mode = if ($Case -eq 'new') { 'install' } elseif ($Case -eq 'resume') { 'resume' } elseif (!$functions) { 'connect' }
    & node.exe (Join-Path $PSScriptRoot 'panel-live.cjs') $local $public $mode
    if ($LASTEXITCODE -ne 0) { throw 'Panel test failed.' }

    Step 'isolation'
    # Isolation, blocked direct connections, DNS and git through the exit. npm needs Node, installed later.
    $report = (Invoke-Launcher 'Run' @('/usr/local/bin/claude-verify-network', '--offline')) -join "`n" | ConvertFrom-Json
    Write-Host ($report.checks | Format-List | Out-String).Trim()
    Confirm-That ($report.egress_ipv4 -eq $public) 'the workspace leaves through the exit'
    $failed = @($report.checks.PSObject.Properties | Where-Object { !$_.Value -and $_.Name -ne 'proxy_fails_when_unavailable' })
    Confirm-That (!$failed.Count) "isolation checks $($failed.Name)"

    if ($functions) {
        Step 'import files and folders'
        $folder = Join-Path $scratch ('Folder ' + [char]0x4E2D + [char]0x6587)
        $null = New-Item -ItemType Directory -Force -Path (Join-Path $folder 'sub')
        $file = Join-Path $folder ('sub/file ' + [char]0x6587 + '.bin')
        $bytes = New-Object byte[] 3000000
        (New-Object Random 1).NextBytes($bytes)
        [IO.File]::WriteAllBytes($file, $bytes)
        $hash = (Get-FileHash -LiteralPath $file).Hash.ToLowerInvariant()
        Invoke-Script 'Import-to-WSL.ps1' @('-Path', $file)
        Invoke-Script 'Import-to-WSL.ps1' @('-Folder', '-Path', $folder)
        $sums = @(& wsl.exe -d Claude-WSL -u claude --exec /usr/bin/find /home/claude/Downloads/Imports -name '*.bin' -exec /usr/bin/sha256sum '{}' '+')
        Confirm-That (@($sums | Where-Object { $_ -like "*$hash*" }).Count -eq 2) 'both copies are identical'

        Step 'projects'
        $project = Join-Path $scratch 'demo app'
        if (Test-Path -LiteralPath $project) { Remove-Item -LiteralPath $project -Recurse -Force }
        & git.exe init --quiet $project
        [IO.File]::WriteAllText((Join-Path $project 'run.sh'), "#!/bin/sh`r`necho it runs`r`n")
        [IO.File]::WriteAllText((Join-Path $project 'notes.txt'), "a`r`nb`r`n")
        & git.exe -C $project -c core.autocrlf=true add -A
        & git.exe -C $project -c user.name=t -c user.email=t@t commit --quiet -m x
        $null = New-Item -ItemType Directory -Path (Join-Path $project 'node_modules/x'), (Join-Path $project 'real')
        [IO.File]::WriteAllText((Join-Path $project 'node_modules/x/y.js'), 'y')
        $null = New-Item -ItemType Junction -Path (Join-Path $project 'linked') -Target (Join-Path $project 'real')
        Invoke-Script 'Import-to-WSL.ps1' @('-Project', '-Path', $project)
        # Windows PowerShell drops double quotes inside arguments, so there are none.
        Invoke-Launcher 'Run' @('/bin/bash', '-c',
            'cd ~/projects/demo\ app && ./run.sh | grep -qx ''it runs'' && git status --porcelain | wc -l | grep -qx 0 && test ! -e node_modules && test ! -e linked')
        Write-Host 'ok   a project with a junction and node_modules arrives ready to use'
        Invoke-Script 'Manage-Projects.ps1' @('-Action', 'Export', '-Name', 'demo app', '-Destination', $scratch)
        $zip = Get-ChildItem -LiteralPath $scratch -Filter 'demo app-*.zip' | Select-Object -Last 1
        Expand-Archive -LiteralPath $zip.FullName -DestinationPath (Join-Path $scratch 'exported') -Force
        Confirm-That (Test-Path -LiteralPath (Join-Path $scratch 'exported/demo app/notes.txt')) 'export writes a readable ZIP file'

        Step 'paste'
        Add-Type -AssemblyName System.Windows.Forms, System.Drawing
        $bitmap = New-Object Drawing.Bitmap 40, 30
        [Windows.Forms.Clipboard]::SetImage($bitmap)
        Invoke-Script 'Import-to-WSL.ps1' @('-Clipboard')
        $pasted = [Windows.Forms.Clipboard]::GetText()
        Confirm-That ($pasted -match '^/home/claude/Downloads/Imports/\S+/screenshot-\S+\.png$') "the clipboard holds the new path: $pasted"
        $kind = (& wsl.exe -d Claude-WSL -u claude --exec /usr/bin/file $pasted) -join ''
        Confirm-That ($kind -like '*PNG image data, 40 x 30*') 'the image is readable'
        Invoke-Script 'Manage-Projects.ps1' @('-Action', 'Clean', '-Yes')

        Step 'forward a development server'
        $serve = Start-Process -FilePath wsl.exe -PassThru -WindowStyle Hidden -ArgumentList '-d Claude-WSL -u root --exec /usr/sbin/ip netns exec claude-work /usr/bin/python3 -m http.server 5173 --bind 127.0.0.1 --directory /etc/claude-workspace'
        $forward = Start-Process -FilePath node.exe -PassThru -WindowStyle Hidden -ArgumentList ('"' + (Join-Path $root 'outputs/Forward-Port.cjs') + '" 5173')
        try {
            Start-Sleep -Seconds 4
            $page = (Invoke-WebRequest -UseBasicParsing -Uri 'http://localhost:5173/' -TimeoutSec 20).Content
            Confirm-That ($page -match 'network.nft') 'Windows opens the page'
            $listening = @(Get-NetTCPConnection -State Listen -LocalPort 5173).LocalAddress
            Confirm-That ("$listening" -eq '127.0.0.1') 'only this computer can reach it'
        } finally { $forward, $serve | Stop-Process -Force -ErrorAction SilentlyContinue }

        Step 'applications'
        Invoke-Launcher 'InstallApps'
        Invoke-Launcher 'Claude' @('--version')
        $status = (& cmd.exe /d /c "`"$(Join-Path $root 'Claude-WSL.cmd')`" status") -join ''
        Confirm-That ($status -match [regex]::Escape($public)) "status: $status"
        $version = (& cmd.exe /d /c "`"$(Join-Path $root 'Claude-WSL.cmd')`" code `"demo app`" --version") -join ''
        Confirm-That ($version -match 'Claude Code') "code PROJECT --version: $version"
    }

    if (!$functions) {
        Step 'applications'
        Invoke-Launcher 'InstallApps'
    }

    if ($Case -eq 'components') {
        Step 'add components to the running installation'
        & wsl.exe -d Claude-WSL -u claude --exec /usr/bin/sed -i '1i# mine' /home/claude/.bashrc
        Invoke-Script 'Setup.ps1' @('-Components', 'desktop,ssh,devtools', '-Yes')
        & wsl.exe -d Claude-WSL -u claude --exec /usr/bin/grep -q '^# mine' /home/claude/.bashrc
        Confirm-That ($LASTEXITCODE -eq 0) 'edits in the home directory survive an update'
        Invoke-Launcher 'InstallApps'
        Invoke-Launcher 'Run' @('/opt/firefox/firefox', '--version')
        Invoke-Launcher 'Run' @('/usr/bin/dpkg-query', '-W', 'claude-desktop', 'xfce4-session', 'xrdp')
    }

    if ($Case -eq 'maintain') {
        Step 'update everything'
        Invoke-Script 'Start-WSL-Maintenance.ps1' @('-Mode', 'UpdateApps')
        $left = (& wsl.exe -d Claude-WSL -u root --exec /usr/bin/apt-get -s upgrade) -match '^Inst .*-security'
        Confirm-That (!$left) "no security update is left $left"
    } else {
        Step 'online verification'
        Invoke-Launcher 'Run' @('/usr/local/bin/claude-verify-network')
    }

    if ($Case -eq 'reinstall') {
        Step 'another distribution shares the network'
        & wsl.exe --import Claude-Other (Join-Path $scratch 'other') $Image --version 2
        Write-Host "other distribution online while Claude-WSL runs: $(Test-OtherDistribution)"
    }

    Step 'stop'
    Invoke-Launcher 'Stop'
    Confirm-That (!(Get-NetTCPConnection -State Listen -LocalPort 17897 -ErrorAction SilentlyContinue)) 'the dedicated proxy stopped'
    if ($Case -eq 'reinstall') {
        Confirm-That (Test-OtherDistribution) 'the other distribution is online again after stop'
        & wsl.exe --unregister Claude-Other

        Step 'one-command reinstallation'
        & wsl.exe -d Claude-WSL -u claude --exec /usr/bin/cp /etc/hostname /home/claude/projects/keep.txt
        & wsl.exe -d Claude-WSL -u claude --exec /usr/bin/mkdir -p /home/claude/ClipboardFiles
        & wsl.exe -d Claude-WSL -u claude --exec /usr/bin/cp /etc/hostname /home/claude/ClipboardFiles/keep.txt
        & wsl.exe -d Claude-WSL -u claude --exec /usr/bin/cp /etc/hostname /home/claude/.claude/keep.txt
        Set-NetFirewallRule -Name Claude-WSL-Proxy -Program 'C:\old\mihomo.exe'
        Invoke-Script 'Setup.ps1' @('-Reinstall', '-Yes', '-Components', 'core')
        $program = (Get-NetFirewallRule -Name Claude-WSL-Proxy | Get-NetFirewallApplicationFilter).Program
        Confirm-That ($program -eq (Join-Path $root 'runtime\proxy\mihomo.exe')) 'the firewall rule follows the project'
        Invoke-Launcher 'Run' @('/bin/bash', '-c', 'test -s ~/projects/keep.txt && test -s ~/ClipboardFiles/keep.txt && test -s ~/.claude/keep.txt && test ! -e /usr/bin/xfce4-session')
        Write-Host 'ok   personal files are restored into a new system'
        Invoke-Launcher 'Claude' @('--version')
        Invoke-Launcher 'Stop'
    }
    if ($Case -eq 'uninstall') {
        Step 'a new version in another folder takes over'
        Invoke-Launcher 'Init'
        $copy = Join-Path $scratch 'new folder'
        $null = New-Item -ItemType Directory -Path (Join-Path $copy 'runtime')
        foreach ($item in 'outputs', 'panel', 'work', 'Claude-WSL.cmd') { Copy-Item -LiteralPath (Join-Path $root $item) -Destination $copy -Recurse }
        foreach ($item in 'prepare-proxy.cjs', 'subscription.cjs', 'clash-groups.cjs', 'vendor') { Copy-Item -LiteralPath (Join-Path $root "runtime/$item") -Destination (Join-Path $copy 'runtime') -Recurse }
        $newProxy = Join-Path $copy 'runtime\proxy\mihomo.exe'
        & (Join-Path $copy 'outputs/Setup.ps1') -Adopt
        Confirm-That ($LASTEXITCODE -eq 0 -and (Get-NetFirewallRule -Name Claude-WSL-Proxy | Get-NetFirewallApplicationFilter).Program -eq $newProxy) 'settings and firewall rule moved'
        & (Join-Path $copy 'outputs/Start-Claude-WSL.ps1') -Mode Init
        Confirm-That ($LASTEXITCODE -eq 0) 'the new folder opens the verified exit'
        $owner = (Get-Process -Id (Get-NetTCPConnection -State Listen -LocalPort 17897).OwningProcess).Path
        Confirm-That ($owner -eq $newProxy) "its proxy replaced the old one: $owner"

        Step 'remove only an old copy'
        $older = Join-Path $scratch 'old folder'
        Copy-Item -LiteralPath $copy -Destination $older -Recurse
        $aliasPath = Join-Path $scratch 'linked copy'
        $null = New-Item -ItemType Junction -Path $aliasPath -Target $older
        & (Join-Path $copy 'outputs/Setup.ps1') -RemoveOld $aliasPath -Yes
        Confirm-That ($LASTEXITCODE -eq 1 -and (Test-Path -LiteralPath (Join-Path $older 'Claude-WSL.cmd'))) 'a junction is refused'
        [IO.Directory]::Delete($aliasPath, $false)
        $personalFiles = 'mine.txt','README.md','work/mine.txt','outputs/mine.txt','panel/mine.txt','runtime/mine.txt','runtime/proxy/mine.txt'
        foreach ($relative in $personalFiles) { [IO.File]::WriteAllText((Join-Path $older $relative), 'mine') }
        & (Join-Path $copy 'outputs/Setup.ps1') -RemoveOld $older -Yes
        Confirm-That ($LASTEXITCODE -eq 0 -and !(Test-Path -LiteralPath (Join-Path $older 'Claude-WSL.cmd')) -and !(Test-Path -LiteralPath (Join-Path $older 'runtime/proxy/exit.json'))) 'only the old program and proxy settings are removed'
        foreach ($relative in $personalFiles) {
            Confirm-That ([IO.File]::ReadAllText((Join-Path $older $relative)) -eq 'mine') "personal file kept: $relative"
        }
        & (Join-Path $copy 'outputs/Setup.ps1') -RemoveOld $root -Yes
        Confirm-That ($LASTEXITCODE -eq 1 -and (Test-Path -LiteralPath (Join-Path $root 'runtime/proxy/exit.json'))) 'a clone is refused and kept'
        & (Join-Path $copy 'outputs/Start-Claude-WSL.ps1') -Mode Init
        Confirm-That ($LASTEXITCODE -eq 0) 'the version in use still opens the verified exit'
        & (Join-Path $copy 'outputs/Assist.ps1') shortcut

        Step 'remove an old copy with the distribution that this version uses too'
        $older = Join-Path $scratch 'old folder 2'
        Copy-Item -LiteralPath $copy -Destination $older -Recurse
        & wsl.exe -d Claude-WSL -u claude --exec /usr/bin/cp /etc/hostname /home/claude/projects/shared.txt
        & (Join-Path $copy 'outputs/Setup.ps1') -RemoveOld $older -Uninstall -Yes
        Confirm-That ($LASTEXITCODE -eq 0 -and !(Test-Path -LiteralPath $older)) 'the old copy is gone'
        Confirm-That (@(& wsl.exe --list --quiet | ForEach-Object { $_.Trim() }) -notcontains 'Claude-WSL') 'the distribution is gone too'
        Confirm-That ((Test-Path -LiteralPath (Join-Path $copy 'runtime/proxy/exit.json')) -and !(Test-Path -LiteralPath (Join-Path $copy 'runtime/components.json'))) 'the settings of this version stay'
        & (Join-Path $copy 'outputs/Setup.ps1') -Yes -Components core -ExpectedIp $public -Image $Image -Mihomo $Mihomo
        Confirm-That ($LASTEXITCODE -eq 0) 'it can be installed again'
        & wsl.exe -d Claude-WSL -u claude --exec /usr/bin/test -s /home/claude/projects/shared.txt
        Confirm-That ($LASTEXITCODE -eq 0) 'with the personal files'
        & (Join-Path $copy 'outputs/Start-Claude-WSL.ps1') -Mode Init
        Confirm-That ($LASTEXITCODE -eq 0) 'and with its verified exit'

        Step 'uninstall the old version with its distribution'
        $fresh = Join-Path $scratch 'fresh folder'
        $null = New-Item -ItemType Directory -Path (Join-Path $fresh 'runtime')
        foreach ($item in 'outputs', 'work', 'Claude-WSL.cmd') { Copy-Item -LiteralPath (Join-Path $root $item) -Destination $fresh -Recurse }
        $sentinel = Join-Path $fresh 'runtime/proxy/mine.txt'
        $null = New-Item -ItemType File -Path $sentinel -Force
        $found = (& (Join-Path $fresh 'outputs/Setup.ps1') -CheckOnly -Json | ConvertFrom-Json | ForEach-Object { $_ } | Where-Object Name -eq '旧版文件夹').Detail
        Confirm-That ($found -contains $copy) "a new folder finds it: $found"
        & wsl.exe -d Claude-WSL -u claude --exec /usr/bin/cp /etc/hostname /home/claude/projects/keep.txt
        & wsl.exe -d Claude-WSL -u claude --exec /usr/bin/mkdir -p /home/claude/ClipboardFiles
        & wsl.exe -d Claude-WSL -u claude --exec /usr/bin/cp /etc/hostname /home/claude/ClipboardFiles/keep.txt
        & (Join-Path $fresh 'outputs/Setup.ps1') -RemoveOld $copy -Uninstall -Yes
        Confirm-That ($LASTEXITCODE -eq 0) 'it ends without an error'
        Confirm-That (Test-Path -LiteralPath $sentinel) 'the new folder stays intact even before configuration'
        Confirm-That (@(& wsl.exe --list --quiet | ForEach-Object { $_.Trim() }) -notcontains 'Claude-WSL') 'the distribution is gone'
        Confirm-That (!(Get-NetFirewallRule -Name Claude-WSL-Proxy -ErrorAction SilentlyContinue)) 'the firewall rule is gone'
        Confirm-That (!(Test-Path -LiteralPath $copy)) 'the old folder with the proxy and its settings is gone'
        $target = (New-Object -ComObject WScript.Shell).CreateShortcut((Join-Path ([Environment]::GetFolderPath('Desktop')) 'Claude-WSL.lnk')).TargetPath
        Confirm-That ($target -eq (Join-Path $fresh 'Claude-WSL.cmd')) "the shortcut opens the new version: $target"
        $archive = (Get-Content -LiteralPath (Join-Path $env:LOCALAPPDATA 'Claude-WSL-Backup/pending.json') -Raw | ConvertFrom-Json).archive
        Confirm-That ((& tar.exe -tzf $archive) -contains 'ClipboardFiles/keep.txt') 'moved attachments are in the backup'
        Confirm-That ((& tar.exe -tzf $archive) -contains 'projects/keep.txt') 'personal files are in the backup'
    }
    Write-Host "`nAll Windows tests passed."
} finally {
    $exit, $node | Where-Object { !$_.HasExited } | Stop-Process -Force
}
