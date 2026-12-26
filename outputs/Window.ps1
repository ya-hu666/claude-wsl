# Opens the control panel in a window of its own.
param(
    [switch]$Detach,  # Continue without a console and return at once
    [string]$Url      # A panel that already runs, from panel/server.cjs. Otherwise the window starts one
)
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
if ($Detach) {
    # -WindowStyle Hidden would still show a console for a moment, or leave it minimized in Windows Terminal.
    $info = New-Object Diagnostics.ProcessStartInfo (Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/powershell.exe'),
        ('-NoProfile -STA -ExecutionPolicy Bypass -File "' + $PSCommandPath + '"')
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $null = [Diagnostics.Process]::Start($info)
    exit 0
}
try {
    # Used from a copy: an update can then replace the originals while the window is open. The copy also
    # loses the mark of a downloaded file, which .NET refuses to load.
    $source = Join-Path $root 'panel/webview2'
    $folder = Join-Path $root 'runtime/window'
    $null = New-Item -ItemType Directory -Force -Path $folder
    foreach ($file in Get-ChildItem -LiteralPath $source -Filter '*.dll') {
        $copy = Join-Path $folder $file.Name
        if (!(Test-Path -LiteralPath $copy) -or (Get-FileHash -LiteralPath $copy).Hash -ne (Get-FileHash -LiteralPath $file.FullName).Hash) {
            [IO.File]::WriteAllBytes($copy, [IO.File]::ReadAllBytes($file.FullName))
        }
    }
    $libraries = 'Microsoft.Web.WebView2.Core.dll', 'Microsoft.Web.WebView2.WinForms.dll' | ForEach-Object { Join-Path $folder $_ }
    foreach ($library in $libraries) { $null = [Reflection.Assembly]::LoadFrom($library) }
    [Microsoft.Web.WebView2.Core.CoreWebView2Environment]::SetLoaderDllFolderPath($folder)
    Add-Type -Path (Join-Path $PSScriptRoot 'Window.cs') -ReferencedAssemblies (@('System.Core', 'System.Drawing', 'System.Windows.Forms') + $libraries)
    # An icon on the desktop from before the program had its own.
    try {
        $link = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Claude-WSL.lnk'
        if (Test-Path -LiteralPath $link) {
            $shortcut = (New-Object -ComObject WScript.Shell).CreateShortcut($link)
            if ($shortcut.TargetPath -eq (Join-Path $root 'Claude-WSL.cmd') -and $shortcut.IconLocation -like '*wsl.exe,0') { & (Join-Path $PSScriptRoot 'Assist.ps1') shortcut }
        }
    } catch { }
    $theme = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize' -Name AppsUseLightTheme -ErrorAction SilentlyContinue
    [ClaudeWsl.PanelWindow]::Open($root, $Url, ($theme -and $theme.AppsUseLightTheme -eq 0))
} catch {
    $reason = $_.Exception.GetBaseException().Message
    if ($Url) { [Console]::Error.WriteLine($reason); exit 1 }  # The running panel stays in the browser.
    # Better in the browser than not at all.
    $env:CLAUDE_WSL_WINDOW_ERROR = $reason
    Start-Process -FilePath node.exe -ArgumentList ('"' + (Join-Path $root 'panel/server.cjs') + '"')
}
