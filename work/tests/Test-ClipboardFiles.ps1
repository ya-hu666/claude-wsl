# Windows PowerShell 5.1 STA. No native clipboard or real move operations.
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath
$source = Get-Content -LiteralPath (Join-Path $root 'outputs/Clipboard-Files.cs') -Encoding UTF8 -Raw
$source += @"
namespace ClaudeFilePaste {
    using System;
    using System.Runtime.InteropServices;
    using System.Runtime.InteropServices.ComTypes;
    public class TestShell : IDataObject {
        int step;
        public static void Test() {
            var fake = new TestShell();
            Shell.Complete(fake);
            if (fake.step != 2) throw new Exception("Missing acknowledgement");
        }
        public void SetData(ref FORMATETC format, ref STGMEDIUM medium, bool release) {
            string name = step++ == 0 ? "Performed DropEffect" : "Paste Succeeded";
            if (format.cfFormat != unchecked((short)System.Windows.Forms.DataFormats.GetFormat(name).Id) ||
                !release || medium.tymed != TYMED.TYMED_HGLOBAL || Marshal.ReadInt32(medium.unionmember)!=2)
                throw new Exception("Invalid Shell notification");
            Marshal.FreeHGlobal(medium.unionmember);
        }
        public int DAdvise(ref FORMATETC f, ADVF a, IAdviseSink s, out int n) { throw new NotSupportedException(); }
        public void DUnadvise(int n) { throw new NotSupportedException(); }
        public int EnumDAdvise(out IEnumSTATDATA e) { throw new NotSupportedException(); }
        public IEnumFORMATETC EnumFormatEtc(DATADIR d) { throw new NotSupportedException(); }
        public int GetCanonicalFormatEtc(ref FORMATETC f, out FORMATETC g) { throw new NotSupportedException(); }
        public void GetData(ref FORMATETC f, out STGMEDIUM m) { throw new NotSupportedException(); }
        public void GetDataHere(ref FORMATETC f, ref STGMEDIUM m) { throw new NotSupportedException(); }
        public int QueryGetData(ref FORMATETC f) { throw new NotSupportedException(); }
    }
}
"@
Add-Type -TypeDefinition $source -ReferencedAssemblies System.Windows.Forms,System.Drawing,System.Web.Extensions,System.Core
function Assert-Rejected([scriptblock]$Operation) {
    try { & $Operation } catch { return }
    throw "Unexpected acceptance: $Operation"
}
$dir = Join-Path ([IO.Path]::GetTempPath()) ('paste-test-' + [Guid]::NewGuid().ToString('N'))
$null = [IO.Directory]::CreateDirectory($dir)
try {
    $folder = Join-Path $dir 'folder'
    $file = Join-Path $dir 'a b.txt'
    $null = [IO.Directory]::CreateDirectory((Join-Path $folder 'empty'))
    [IO.File]::WriteAllBytes($file, [byte[]]@(0,255,10))
    $inner = Join-Path $folder 'script.sh'
    [IO.File]::WriteAllBytes($inner, [byte[]]@(35,33,13,10))
    $files = [string[]]@($file,$folder)
    $clipboard = [Windows.Forms.DataObject]::new()
    $clipboard.SetData([Windows.Forms.DataFormats]::FileDrop, $false, $files)
    $fromClipboard = $clipboard.GetData([Windows.Forms.DataFormats]::FileDrop, $false)
    if (($fromClipboard -join '|') -cne ($files -join '|')) { throw 'Changed file list' }
    $batch = [ClaudeFilePaste.Batch]::new($fromClipboard, $true)
    $batch.Prepare()
    $stream = [IO.MemoryStream]::new()
    $batch.Write($stream)
    $wire = [Text.Encoding]::ASCII.GetString($stream.ToArray())
    $stream.Dispose()
    if (!$wire.StartsWith("file-paste-1 $($batch.Id) cut 2" + [char]10) -or
        !$wire.EndsWith("E" + [char]10) -or $batch.Items -ne 4 -or $batch.Bytes -ne 7) { throw 'Invalid paste stream' }
    $batch.VerifySources()
    $batch.VerifyDestination($files)
    [IO.File]::WriteAllBytes($inner, [byte[]]@(35,33,13,11))
    Assert-Rejected { $batch.VerifyDestination($files) }
    Assert-Rejected { $batch.VerifySources() }
    Assert-Rejected { [ClaudeFilePaste.Batch]::new([string[]]@($folder,$inner), $true).Prepare() }
    Assert-Rejected { [ClaudeFilePaste.Batch]::new([string[]]@('C:\'), $false).Prepare() }
    $changed = [ClaudeFilePaste.Batch]::new($files, $true)
    $changed.Prepare()
    $changed.Write([IO.Stream]::Null)
    [IO.File]::WriteAllText((Join-Path $folder 'unexpected.txt'), 'changed')
    Assert-Rejected { $changed.VerifySources() }
    if (([IO.DriveInfo]::new([IO.Path]::GetPathRoot($file))).DriveFormat -eq 'NTFS') {
        Set-Content -LiteralPath $file -Stream teststream -Value 'must not be lost'
        Assert-Rejected { [ClaudeFilePaste.Batch]::new($files, $true).Prepare() }
        [ClaudeFilePaste.Batch]::new($files, $false).Prepare()
    }
    $cancelled = [ClaudeFilePaste.Batch]::new($files, $false)
    $cancelled.Cancel = $true
    Assert-Rejected { $cancelled.Prepare() }
    if ([ClaudeFilePaste.Host]::Matches('trial','none','notepad','Claude-WSL Desktop (Trial)')) { throw 'Unrelated window' }
    if (![ClaudeFilePaste.Host]::Matches('trial','none','msrdc','Claude-WSL Desktop (Trial)')) { throw 'Trial not recognized' }
    if ([ClaudeFilePaste.Host]::Matches('terminal','abc','windowsterminal','Claude-WSL [xyz]')) { throw 'Wrong session' }
    if ([ClaudeFilePaste.Host]::Matches('gui','none','msrdc','Mozilla Firefox (Other)')) { throw 'Wrong distribution' }
    if (![ClaudeFilePaste.Host]::Matches('gui','none','msrdc','Claude (Claude-WSL)')) { throw 'Missing WSLg window' }
    [ClaudeFilePaste.TestShell]::Test()
    Write-Output 'File paste checks passed.'
} finally {
    if ([IO.Path]::GetDirectoryName($dir) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
        [IO.Path]::GetFileName($dir) -match '^paste-test-[0-9a-f]{32}$') {
        Remove-Item -LiteralPath $dir -Recurse -Force
    }
}
