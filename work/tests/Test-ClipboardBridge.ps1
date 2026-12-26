# Windows PowerShell 5.1. A real pair of pipes, no WSL or native clipboard access.
param([string]$Peer)
$ErrorActionPreference = 'Stop'
if ($Peer) {
    $base = $env:XFCE_PIPE_FIXTURE
    [Console]::InputEncoding = [Text.UTF8Encoding]::new($false)
    [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
    trap {
        [IO.File]::AppendAllText((Join-Path $base 'peer-error'), "Fixture $Peer line $($_.InvocationInfo.ScriptLineNumber): $($_.Exception.Message)`n")
        exit 1
    }
    $id = '0123456789abcdef0123456789abcdef'
    function Wait-ForMarker([string]$Name) {
        for ($i = 0; $i -lt 1200; $i++) {
            if (Test-Path -LiteralPath (Join-Path $base $Name)) { return }
            if (Test-Path -LiteralPath (Join-Path $base 'peer-error')) { throw "Child failed before $Name" }
            Start-Sleep -Milliseconds 50
        }
        throw "Timeout waiting for $Name"
    }
    if ($Peer -in 'silent','unavailable') {
        if ($Peer -eq 'unavailable') { [Console]::WriteLine('{"kind":"unavailable"}') }
        Wait-ForMarker "notice-$Peer"
        exit 0
    }
    if ($Peer -eq 'offline') {
        [Console]::WriteLine('{"kind":"session","id":"' + ('a' * 32) + '"}')
        Wait-ForMarker 'notice'
        exit 0
    }
    if ($Peer -eq ('a' * 32)) {
        [IO.File]::AppendAllText((Join-Path $base 'failures'), 'x')
        exit 7
    }
    if ($Peer -eq 'desktop') {
        [Console]::WriteLine('{"kind":"session","id":"' + $id + '"}')
        Wait-ForMarker 'complete'
        exit 0
    }
    $attempt = @(Get-ChildItem -LiteralPath $base -Filter 'attempt-*').Count
    [IO.File]::WriteAllText((Join-Path $base "attempt-$attempt"), $Peer)
    [Console]::WriteLine('{"kind":"ready"}')
    $first = ([Console]::ReadLine()).TrimStart([char]0xfeff) | ConvertFrom-Json
    if ($first.revision -ne 1) { throw 'Missing first message' }
    if ($Peer -eq 'legacy' -or $Peer -eq 'remote') {
        if ($first.kind -ne 'text') { throw 'Expected initial text' }
        exit 0
    }
    if ($Peer -ne $id) { throw 'Wrong session' }
    if ($attempt -eq 0) {
        if ($first.kind -ne 'text') { throw 'Expected initial text' }
        [Console]::WriteLine('{"kind":"text","base":1,"data":"b2s="}')
        Wait-ForMarker 'busy'
        foreach ($line in 'broken', '{}', '{"kind":"image","base":1,"data":"YWJj"}',
                '{"kind":"text","base":1,"data":"!"}', '{"kind":"text","base":1,"data":"/w=="}',
                '{"kind":"text","base":1,"data":"b2s="}') { [Console]::WriteLine($line) }
        Wait-ForMarker 'received'
        if (!$first.files) { throw 'Missing file capability' }
        foreach ($line in '{"kind":"files","base":0,"paths":["stale"]}',
                '{"kind":"files","base":1,"paths":["ok","../outside"]}',
                '{"kind":"files","base":1,"paths":["C:/Windows"]}',
                '{"kind":"files","base":1,"paths":["\\\\server\\share"]}',
                '{"kind":"files","base":1,"paths":["dir/file:stream"]}',
                '{"kind":"files","base":1,"paths":["dir/NUL.txt"]}',
                '{"kind":"files","base":1,"paths":["dir./bad"]}',
                '{"kind":"files","base":1,"paths":["link/child"]}',
                '{"kind":"files","base":1,"paths":["dir/\u6587 a.txt","folder"]}') {
            [Console]::WriteLine($line)
        }
        Wait-ForMarker 'files'
        exit 7
    }
    if ($attempt -ne 1 -or $first.kind -ne 'init' -or $first.data) { throw 'Reconnect replayed contents' }
    [IO.File]::WriteAllText((Join-Path $base 'copy'), '1')
    $again = [Console]::ReadLine() | ConvertFrom-Json
    if ($again.kind -ne 'text' -or $again.data -ne 'b2s=' -or $again.revision -ne 2) { throw 'Repeated copy missed' }
    [IO.File]::WriteAllText((Join-Path $base 'complete'), '1')
    [void][Console]::ReadLine()
    exit 0
}

$root = (Resolve-Path (Join-Path $PSScriptRoot '../..')).ProviderPath
$source = Get-Content -LiteralPath (Join-Path $root 'outputs/Clipboard-Bridge.cs') -Raw
$references = 'System.Windows.Forms','System.Drawing','System.Web.Extensions'
$fixture = Join-Path ([IO.Path]::GetTempPath()) ('xfce-pipe-' + [Guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($fixture)
$env:XFCE_PIPE_FIXTURE = $fixture
$env:XFCE_PIPE_SCRIPT = $PSCommandPath
$savedDisable = $env:CLAUDE_NO_FILE_PASTE
$env:CLAUDE_NO_FILE_PASTE = '0'
try {
    # Replace only external I/O in the test copy. Exercise the production
    # handshake, polling, deserialization, retry and exit paths.
    $mock = $source.Replace('class ClaudeClipboardBridge', 'class TestBridge')
    $mock = $mock.Replace('TotalSeconds > 45', 'TotalSeconds > (Environment.GetEnvironmentVariable("XFCE_NOTICE_SUFFIX") == "-silent" ? 1 : 45)')
    $mock = $mock.Replace('Clipboard.', 'TestClipboard.').Replace('= GetClipboardSequenceNumber()', '= TestClipboard.Sequence()')
    $mock = $mock.Replace('File.GetAttributes(', 'TestClipboard.Attributes(')
    $mock = $mock.Replace('MessageBox.Show(', 'TestClipboard.Notice(').Replace('{ 1000, 2500, 5000 }', '{ 50, 100, 150 }')
    $mock = [regex]::Replace($mock, '(?s)FileName = Path.Combine\(.*? \+ command,', @'
FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), @"WindowsPowerShell\v1.0\powershell.exe"),
            Arguments = "-NoProfile -ExecutionPolicy Bypass -File \"" + Environment.GetEnvironmentVariable("XFCE_PIPE_SCRIPT")
                + "\" -Peer " + (command.Contains("--attach ") ? command.Substring(command.LastIndexOf(' ') + 1)
                : command.Contains("--local") ? "remote" : gateway),
'@)
    if ($mock.Contains('wsl.exe') -or $mock.Contains('= GetClipboardSequenceNumber()') -or $mock -notmatch 'XFCE_PIPE_SCRIPT') {
        throw 'Unmocked platform calls'
    }
    $mock += @'
public static class TestClipboard
{
    static string Marker(string name) { return Path.Combine(Environment.GetEnvironmentVariable("XFCE_PIPE_FIXTURE"), name); }
    public static uint Sequence() { return (uint)(File.Exists(Marker("copy")) ? 12 : File.Exists(Marker("received")) ? 11 : 10); }
    public static int Writes;
    public static FileAttributes Attributes(string path)
    {
        return path.EndsWith(@"\link") ? FileAttributes.ReparsePoint : FileAttributes.Normal;
    }
    static int busy;
    public static void Notice(string text, string title, MessageBoxButtons buttons, MessageBoxIcon icon)
    {
        File.AppendAllText(Marker("notice" + Environment.GetEnvironmentVariable("XFCE_NOTICE_SUFFIX")), "x");
    }
    public static IDataObject GetDataObject()
    {
        var obj = new DataObject();
        obj.SetText(File.Exists(Marker("received")) ? "ok" : "first", TextDataFormat.UnicodeText);
        return obj;
    }
    public static void SetDataObject(DataObject data, bool copy, int count, int delay)
    {
        if (busy++ < 6)
        {
            if (busy == 6) File.WriteAllText(Marker("busy"), "1");
            throw new ExternalException("test contention");
        }
        Writes++;
        if (data.GetDataPresent(DataFormats.FileDrop, false))
        {
            var paths = data.GetFileDropList();
            var effect = (MemoryStream)data.GetData("Preferred DropEffect", false);
            const string home = @"\\wsl.localhost\Claude-WSL\home\claude\";
            if (paths.Count == 2 && paths[0] == home + "dir\\\u6587 a.txt" && paths[1] == home + "folder" &&
                data.GetDataPresent("Claude-WSL.XfceFiles", false) && BitConverter.ToUInt32(effect.ToArray(), 0) == 1)
                File.WriteAllText(Marker("files"), "1");
            return;
        }
        if (data.GetText(TextDataFormat.UnicodeText) == "ok") File.WriteAllText(Marker("received"), "1");
    }
}
'@
    # Compile both into one assembly to avoid duplicate compiler-generated
    # anonymous type names in Windows PowerShell 5.1.
    Add-Type -TypeDefinition ($source + "`nnamespace Fixture {`n" + $mock + "`n}") -ReferencedAssemblies $references
    $log = Join-Path $fixture 'bridge.log'
    if ([Fixture.TestBridge]::Run('desktop', $log) -ne 0) { throw 'Desktop exited unexpectedly' }
    $lines = Get-Content -LiteralPath $log -Raw
    if ([Fixture.TestClipboard]::Writes -ne 2 -or $lines -notmatch 'Skipped busy' -or $lines -notmatch 'Reconnected' -or $lines -match 'b2s=|YWJj|broken|folder|outside') {
        throw 'Invalid frame handling, logging or reconnection failed'
    }
    if (@(Get-ChildItem -LiteralPath $fixture -Filter 'attempt-*').Count -ne 2) { throw 'Unexpected reconnect count' }
    if ([Fixture.TestBridge]::Run('legacy', $log) -ne 0) { throw 'Old Linux peer failed' }
    if ([Fixture.TestBridge]::Run('test', $log, 'Remote', '1920x1080') -ne 0) { throw 'Remote protocol failed' }
    if ([Fixture.TestBridge]::Run('offline', $log) -ne 0 -or
            [IO.File]::ReadAllText((Join-Path $fixture 'failures')) -ne 'xxxx' -or
            [IO.File]::ReadAllText((Join-Path $fixture 'notice')) -ne 'x') {
        throw 'Expected three retries and a single notification while the desktop stays open'
    }
    foreach ($case in 'silent','unavailable') {
        $env:XFCE_NOTICE_SUFFIX = "-$case"
        if ([Fixture.TestBridge]::Run($case, $log) -ne 0) { throw "Handshake failure: $case" }
    }
    Write-Output 'Windows clipboard pipe checks passed.'
} catch {
    foreach ($item in 'bridge.log','peer-error') {
        $path = Join-Path $fixture $item
        if (Test-Path -LiteralPath $path) { Get-Content -LiteralPath $path | Write-Host }
    }
    throw
} finally {
    $env:CLAUDE_NO_FILE_PASTE = $savedDisable
    Remove-Item Env:XFCE_PIPE_FIXTURE,Env:XFCE_PIPE_SCRIPT,Env:XFCE_NOTICE_SUFFIX -ErrorAction SilentlyContinue
    Get-ChildItem -LiteralPath $fixture -File | Remove-Item -Force
    Remove-Item -LiteralPath $fixture
}
