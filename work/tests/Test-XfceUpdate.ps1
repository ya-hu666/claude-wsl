# Windows PowerShell 5.1. Only use temporary copies, never a running desktop.
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath
$work = Join-Path ([IO.Path]::GetTempPath()) ('xfce-update-' + [Guid]::NewGuid().ToString('N'))
$package = Join-Path $work 'release'
$copy = Join-Path $work 'installed'
$script = Join-Path $work 'Update-Project.ps1'
$zip = Join-Path $work 'release.zip'
$sha = 'a' * 40
Add-Type -AssemblyName System.IO.Compression.FileSystem
try {
    # Exercise the actual discovery and sizing functions without moving any window.
    $launcher = [IO.File]::ReadAllText((Join-Path $root 'outputs/Start-Trial-Desktop.ps1'))
    $start = $launcher.IndexOf('function Initialize-TrialWindow')
    . ([scriptblock]::Create($launcher.Substring($start, $launcher.IndexOf('function Get-TrialToken') - $start)))
    Initialize-TrialWindow
    $title = 'Claude-WSL Desktop (Trial)'
    if (![TrialWindow]::Matches('msrdc', $title) -or [TrialWindow]::Matches('notepad', $title)) { throw 'Host identity' }
    if ([TrialWindow]::SizeFor(914,1463) -ne '874x900' -or [TrialWindow]::SizeFor(2560,1440) -ne '1440x900') { throw 'Sizing' }
    $area = [Drawing.Rectangle]::new(2560,-160,914,1463)
    if (![TrialWindow]::Reachable([Drawing.Rectangle]::new(2570,-120,880,900), $area) -or
        [TrialWindow]::Reachable([Drawing.Rectangle]::new(3472,100,880,900), $area) -or
        [TrialWindow]::Reachable([Drawing.Rectangle]::new(2570,-550,880,900), $area)) { throw 'Visibility' }

    $closed = 'Xephyr exited unexpectedly after ready: exit code 1'
    if (!(Test-TrialWindowClose Run 74 "WSLg warning`r`n$closed`r`n")) { throw 'Window close was treated as a crash' }
    if ((Test-TrialWindowClose Init 74 $closed) -or (Test-TrialWindowClose Run 1 $closed) -or
        (Test-TrialWindowClose Run 74 'Xephyr exited unexpectedly before ready: exit code 1') -or
        (Test-TrialWindowClose Run 74 'Xfce session exited unexpectedly after ready: exit code 1') -or
        (Test-TrialWindowClose Run 74 'Xephyr exited unexpectedly after ready: signal 15 (SIGTERM)') -or
        (Test-TrialWindowClose Run 74 "${closed}7") -or (Test-TrialWindowClose Run 74 '')) {
        throw 'Unexpected failure was suppressed'
    }

    [void][IO.Directory]::CreateDirectory($copy)
    $list = Get-Content -LiteralPath (Join-Path $root 'outputs/program-files.list')
    foreach ($file in $list) {
        if ($file -notmatch '^(work/linux/|work/rebuild/guest/|outputs/(Start-Trial-Desktop\.ps1|Start-Claude-WSL\.ps1|Clipboard-Files\.(cs|ps1)|Clipboard-Bridge\.cs|program-files\.list|Setup\.ps1)|Claude-WSL.cmd|panel/server.cjs)') { continue }
        $dest = Join-Path $package $file
        [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($dest))
        [IO.File]::Copy((Join-Path $root $file), $dest)
    }
    [IO.File]::WriteAllText((Join-Path $package 'version.txt'), "$sha 2026-01-01")
    # Replace the download only. Keep the real archive extraction and update logic.
    $source = [IO.File]::ReadAllText((Join-Path $root 'outputs/Update-Project.ps1'))
    $stub = $source -replace 'Invoke-WebRequest [^\r\n]+? -OutFile \$archive', 'Copy-Item -LiteralPath $env:XFCE_UPDATE_FIXTURE -Destination $archive'
    if ($source -eq $stub -or $stub.Contains('Invoke-WebRequest')) { throw 'Download not mocked' }
    [IO.File]::WriteAllText($script, $stub, [Text.Encoding]::UTF8)
    $env:XFCE_UPDATE_FIXTURE = $zip
    foreach ($pass in 1,2,3,4) {
        if ($pass -eq 3) {
            [IO.File]::WriteAllText((Join-Path $package 'outputs/Clipboard-Bridge.cs'), 'legacy')
            [IO.File]::Delete((Join-Path $package 'outputs/Clipboard-Files.cs'))
            [IO.File]::WriteAllText((Join-Path $package 'Claude-WSL.cmd'), 'must not be installed')
        }
        if ($pass -eq 4) {
            foreach ($file in 'outputs/Clipboard-Bridge.cs','outputs/Clipboard-Files.cs') {
                [IO.File]::Copy((Join-Path $root $file), (Join-Path $package $file), $true)
            }
            [IO.File]::Delete((Join-Path $package 'work/linux/claude-clipboard-target'))
        }
        [IO.File]::Delete($zip)
        [IO.Compression.ZipFile]::CreateFromDirectory($package, $zip, 'Optimal', $true)
        $cmd = @('-NoProfile','-ExecutionPolicy','Bypass','-File',$script,'-Action','Apply','-Sha',$sha,'-Root',$copy)
        $ErrorActionPreference = 'Continue'
        $result = (& powershell.exe @cmd 2>&1 | Out-String)
        $ErrorActionPreference = 'Stop'
        if (($pass -lt 3) -ne ($LASTEXITCODE -eq 0)) { throw "Update pass $pass failed: $result" }
        if ($pass -eq 3 -and (!$result.Contains('Clipboard-Bridge.cs') -or !$result.Contains('Clipboard-Files.cs') -or !$result.Contains('aaaaaaa'))) { throw $result }
        if ($pass -eq 4 -and !$result.Contains('claude-clipboard-target')) { throw $result }
        foreach ($file in 'Claude-WSL.cmd','outputs/Clipboard-Bridge.cs','work/linux/claude-trial-desktop','work/linux/claude-restore-icons') {
            $actual = [IO.File]::ReadAllBytes((Join-Path $copy $file))
            $expected = [IO.File]::ReadAllBytes((Join-Path $root $file))
            if (![Linq.Enumerable]::SequenceEqual($actual, $expected)) { throw "Unexpected change: $file" }
        }
    }
    Write-Output 'Xfce window checks, two package updates and downgrade protection passed.'
} finally {
    Remove-Item Env:XFCE_UPDATE_FIXTURE -ErrorAction SilentlyContinue
    if ((Test-Path -LiteralPath $work) -and [IO.Path]::GetDirectoryName([IO.Path]::GetFullPath($work)) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($work) -match '^xfce-update-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $work -Recurse -Force
    }
}
