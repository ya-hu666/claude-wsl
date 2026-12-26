# Run the STA file listener only for the lifetime of a launcher.
function Start-FilePasteHost {
    param([string]$Gateway, [ValidateSet('trial','remote','terminal','gui')][string]$Kind,
          [string]$Token = 'none')
    if ($env:CLAUDE_NO_FILE_PASTE -eq '1') { return }
    try {
        if (!('ClaudeFilePaste.Host' -as [type])) {
            $source = Get-Content -LiteralPath (Join-Path $PSScriptRoot 'Clipboard-Files.cs') -Raw -Encoding UTF8
            Add-Type -TypeDefinition $source -ReferencedAssemblies System.Windows.Forms,System.Drawing,System.Web.Extensions,System.Core
        }
        [ClaudeFilePaste.Host]::new($Gateway, $Kind.ToLowerInvariant(), $Token)
    } catch {
        Write-Warning 'File paste unavailable. The original paste command is still available.'
    }
}
