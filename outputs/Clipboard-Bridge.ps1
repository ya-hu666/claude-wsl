param([Parameter(Mandatory=$true)][string]$Gateway, [ValidateSet('Trial','Remote')][string]$Backend = 'Trial', [ValidateSet('1920x1080','2560x1440')][string]$Resolution = '1920x1080')
$ErrorActionPreference = 'Stop'
if ([Threading.Thread]::CurrentThread.ApartmentState -ne 'STA') { throw 'Clipboard bridge requires STA.' }
[void][Net.IPAddress]::Parse($Gateway)
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName System.Web.Extensions
$source = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Clipboard-Bridge.cs') -Raw
Add-Type -TypeDefinition $source -ReferencedAssemblies System.Windows.Forms,System.Drawing,System.Web.Extensions
. (Join-Path $PSScriptRoot 'Clipboard-Files.ps1')
$filePaste = Start-FilePasteHost $Gateway $Backend
try {
    exit [ClaudeClipboardBridge]::Run($Gateway, (Join-Path $PSScriptRoot ('clipboard-bridge-' + $Backend.ToLowerInvariant() + '-' + $PID + '.log')), $Backend, $Resolution)
} finally {
    if ($filePaste) { $filePaste.Dispose() }
}


