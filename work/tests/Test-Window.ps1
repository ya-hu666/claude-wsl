# The window of the control panel on a desktop: open, open again, close, take over from the browser, fall back.
param([string]$Screenshot)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath
# Exercise the launcher's title filter without activating a real desktop.
& {
    $launcher = [IO.File]::ReadAllText((Join-Path $root 'outputs/Start-Trial-Desktop.ps1'))
    $start = $launcher.IndexOf('function Initialize-TrialWindow')
    $end = $launcher.IndexOf('function Enter-TrialMutex')
    $functions = $launcher.Substring($start, $end - $start)
    $functions = $functions.Replace('return [TrialWindow]::Restore($Initial.IsPresent)', 'return [TrialWindow]::MatchesTitle($title)')
    . ([scriptblock]::Create($functions))
    function Get-TrialToken { throw 'Unexpected restart prompt' }
    $title = 'Claude-WSL Desktop (Trial)'
    if (!(Show-TrialWindow)) { throw 'Missing plain desktop title' }
    $title = "[WARN:COPY MODE] $title (Claude-WSL)"
    if (!(Show-TrialWindow) -or (Resolve-TrialSession)) { throw 'Expected reuse in COPY MODE' }
    foreach ($title in '[WARN:COPY MODE] Firefox', '[WARN:OTHER] Claude-WSL Desktop (Trial)', 'Terminal') {
        if (Show-TrialWindow) { throw "Unexpected match for $title" }
    }
}
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
Add-Type -Namespace Test -Name Native -MemberDefinition '[DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr window);'
function Confirm-That($Condition, $Text) {
    if (!$Condition) { Save-Screen 'failed'; Get-Servers | Format-List ProcessId, CommandLine | Out-String | Write-Host; throw "FAIL $Text" }
    Write-Host "ok   $Text"
}
function Get-Windows { @(Get-Process -Name powershell | Where-Object { $_.MainWindowTitle -like 'Claude-WSL*' }) }
function Get-Servers { @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" | Where-Object { $_.CommandLine -like '*server.cjs*' }) }
function Wait-Until([scriptblock]$Test, [int]$Seconds = 90) {
    $watch = [Diagnostics.Stopwatch]::StartNew()
    while ($watch.Elapsed.TotalSeconds -lt $Seconds) { if (& $Test) { return $true }; Start-Sleep -Milliseconds 300 }
    $false
}
function Save-Screen([string]$Name) {
    if (!$Screenshot) { return }
    $area = [Windows.Forms.SystemInformation]::VirtualScreen
    $bitmap = New-Object Drawing.Bitmap $area.Width, $area.Height
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    try {
        $graphics.CopyFromScreen($area.Location, [Drawing.Point]::Empty, $area.Size)
        $bitmap.Save(($Screenshot -replace '\.png$', "-$Name.png"))
    } catch { Write-Host "No screenshot: $_" } finally { $graphics.Dispose(); $bitmap.Dispose() }
}
# The title is complete once the page is shown.
$shown = { @(Get-Windows | Where-Object { $_.MainWindowTitle -eq 'Claude-WSL' }).Count -eq 1 }
function Close-Window { $null = @(Get-Windows)[0].CloseMainWindow() }

# A shortcut from before the program had its own icon.
$link = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Claude-WSL.lnk'
$shell = New-Object -ComObject WScript.Shell
$old = $shell.CreateShortcut($link)
$old.TargetPath = Join-Path $root 'Claude-WSL.cmd'
$old.IconLocation = (Join-Path $env:SystemRoot 'System32\wsl.exe') + ',0'
$old.Save()

$watch = [Diagnostics.Stopwatch]::StartNew()
$start = Start-Process -FilePath (Join-Path $root 'Claude-WSL.cmd') -PassThru
Confirm-That (Wait-Until $shown) "the window shows the page after $([Math]::Round($watch.Elapsed.TotalSeconds, 1)) s"
$window = @(Get-Windows)[0]
Confirm-That ([Test.Native]::IsWindowVisible($window.MainWindowHandle)) 'it is visible'
Confirm-That (Wait-Until { $start.HasExited } 10) 'the console is closed'
Confirm-That (@(Get-Servers).Count -eq 1) 'one panel runs'
Confirm-That ($shell.CreateShortcut($link).IconLocation -eq (Join-Path $root 'panel\logo.ico') + ',0') 'the shortcut has the new icon'
Start-Sleep -Seconds 8  # The checks of this computer appear.
Save-Screen 'open'
foreach ($file in Get-ChildItem -LiteralPath (Join-Path $root 'panel'), (Join-Path $root 'outputs') -Recurse -File) { [IO.File]::Open($file.FullName, 'Open', 'ReadWrite', 'None').Dispose() }
Write-Host 'ok   an update can replace every file while the window is open'

Start-Process -FilePath (Join-Path $root 'Claude-WSL.cmd') -Wait
Start-Sleep -Seconds 6
Confirm-That (@(Get-Windows).Count -eq 1 -and @(Get-Windows)[0].Id -eq $window.Id -and @(Get-Servers).Count -eq 1) 'a second start uses the same window'

$data = Join-Path ([IO.Path]::GetTempPath()) "claude-wsl-window-$($window.Id)"
Confirm-That (Test-Path -LiteralPath $data) 'its data is in the temporary folder'
Close-Window
Confirm-That (Wait-Until { !@(Get-Windows).Count -and !@(Get-Servers).Count -and $window.HasExited } 20) 'closing it ends the panel'
Confirm-That (!(Test-Path -LiteralPath $data)) 'and removes its data'

# What a version without a window does after it replaced its files.
$env:CLAUDE_WSL_PANEL = '17999:' + 'a' * 48
$panel = Start-Process -FilePath node.exe -ArgumentList ('"' + (Join-Path $root 'panel/server.cjs') + '"') -PassThru -WindowStyle Hidden
Remove-Item Env:CLAUDE_WSL_PANEL
Confirm-That (Wait-Until $shown) 'an update from a version in the browser opens the window'
$status = Invoke-RestMethod -UseBasicParsing -Uri 'http://127.0.0.1:17999/api/status' -Headers @{'X-Panel-Token'='a' * 48}
Confirm-That $status.window 'the old browser tab learns about it'
Close-Window
Confirm-That (Wait-Until { $panel.HasExited } 20) 'closing it ends that panel too'

$libraries = Join-Path $root 'panel/webview2'
Rename-Item -LiteralPath $libraries -NewName 'webview2-away'
try {
    & (Join-Path $root 'Claude-WSL.cmd') | Out-Null
    Confirm-That (Wait-Until { @(Get-Servers).Count -eq 1 } 30) 'without WebView2 the panel opens in the browser'
    Start-Sleep -Seconds 3
    Confirm-That (@(Get-Servers).Count -eq 1 -and !@(Get-Windows).Count) 'and stays there'
} finally {
    Rename-Item -LiteralPath "$libraries-away" -NewName 'webview2'
    Get-Servers | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }
}
Write-Host 'All window tests passed.'
