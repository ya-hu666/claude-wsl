param([switch]$Detach)
if ($Detach) {
    $ErrorActionPreference = 'Stop'
    # As in Window.ps1, create the child without a console from the outset.
    $info = New-Object Diagnostics.ProcessStartInfo (Join-Path $env:SystemRoot 'System32/WindowsPowerShell/v1.0/powershell.exe'),
        ('-NoProfile -ExecutionPolicy Bypass -File "' + $PSCommandPath + '"')
    $info.UseShellExecute = $false
    $info.CreateNoWindow = $true
    $null = [Diagnostics.Process]::Start($info)
    exit 0
}
# Prefer this engine's modules even when started from a PowerShell 7 terminal.
if ($PSVersionTable.PSEdition -eq 'Desktop') {
    $native = Join-Path $PSHOME 'Modules'
    $env:PSModulePath = (@($native) + @($env:PSModulePath -split ';' | Where-Object { $_ -and $_ -ne $native })) -join ';'
}
function Initialize-TrialWindow {
    if (-not ('TrialWindow' -as [type])) {
        Add-Type -ReferencedAssemblies System.Windows.Forms,System.Drawing -TypeDefinition @"
using System;
using System.Diagnostics;
using System.Drawing;
using System.Text;
using System.Threading;
using System.Windows.Forms;
using System.Runtime.InteropServices;
public static class TrialWindow {
    delegate bool Callback(IntPtr hwnd, IntPtr arg);
    [DllImport("user32.dll")] static extern bool EnumWindows(Callback callback, IntPtr arg);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr w, StringBuilder text, int count);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr w);
    [DllImport("user32.dll")] static extern bool IsHungAppWindow(IntPtr w);
    [DllImport("user32.dll")] static extern bool ShowWindowAsync(IntPtr w, int command);
    [StructLayout(LayoutKind.Sequential)] struct Bounds { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr w, out Bounds rect);
    [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr w);
    [DllImport("user32.dll")] static extern bool IsZoomed(IntPtr w);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr w, out int pid);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr w, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr w);
    [DllImport("user32.dll")] static extern bool FlashWindow(IntPtr w, bool invert);
    public static bool MatchesTitle(string title) {
        const string warning = "[WARN:COPY MODE] ";
        if (title.StartsWith(warning, StringComparison.Ordinal)) title = title.Substring(warning.Length);
        return title.StartsWith("Claude-WSL Desktop (Trial)", StringComparison.Ordinal);
    }
    static Rectangle WorkArea() {
        var point = (Environment.GetEnvironmentVariable("CLAUDE_TRIAL_POINT") ?? "").Split(',');
        int x, y;
        if (point.Length == 2 && Int32.TryParse(point[0], out x) && Int32.TryParse(point[1], out y))
            return Screen.FromPoint(new Point(x, y)).WorkingArea;
        return Screen.PrimaryScreen.WorkingArea;
    }
    public static string SizeFor(int width, int height) {
        return Math.Max(480, Math.Min(1440, width - 40)) + "x" + Math.Max(320, Math.Min(900, height - 88));
    }
    public static string InitialSize() {
        var area = WorkArea();
        return SizeFor(area.Width, area.Height);
    }
    public static bool Matches(string host, string title) {
        return (host == "msrdc" || host == "mstsc" || host == "wslg") &&
            MatchesTitle(title);
    }
    public static bool Reachable(Rectangle box, Rectangle area) {
        var part = Rectangle.Intersect(box, area);
        return part.Width >= Math.Min(240, box.Width) && part.Height >= Math.Min(120, box.Height)
            && box.Top >= area.Top - 10 && box.Top < area.Bottom - 32;
    }
    static bool Visible(Rectangle box) {
        if (box.Width <= 0 || box.Height <= 0) return false;
        foreach (var display in Screen.AllScreens)
            if (Reachable(box, display.WorkingArea)) return true;
        return false;
    }
    static Rectangle ReadBox(IntPtr w) {
        Bounds r;
        return GetWindowRect(w, out r) ? Rectangle.FromLTRB(r.Left, r.Top, r.Right, r.Bottom) : Rectangle.Empty;
    }
    public static bool Restore(bool initial) {
        bool found = false;
        EnumWindows(delegate(IntPtr w, IntPtr unused) {
            var title = new StringBuilder(512);
            GetWindowText(w, title, title.Capacity);
            string name = title.ToString();
            if (!MatchesTitle(name) || IsHungAppWindow(w)) return true;
            int pid;
            if (GetWindowThreadProcessId(w, out pid) == 0) return true;
            try {
                using (var process = Process.GetProcessById(pid))
                    if (!Matches(process.ProcessName.ToLowerInvariant(), name)) return true;
            } catch (ArgumentException) { return true; }
              catch (InvalidOperationException) { return true; }
              catch (System.ComponentModel.Win32Exception) { return true; }
            if (IsIconic(w) || !IsWindowVisible(w)) ShowWindowAsync(w, IsIconic(w) ? 9 : 5);
            for (int i = 0; i < 10 && (IsIconic(w) || !IsWindowVisible(w)); i++) Thread.Sleep(25);
            if (IsIconic(w) || !IsWindowVisible(w)) return true;
            var box = ReadBox(w);
            if (box.IsEmpty) return true;
            if (!IsZoomed(w) && (initial || !Visible(box))) {
                var area = WorkArea();
                int width = Math.Min(area.Width, box.Width), height = Math.Min(area.Height, box.Height);
                if (!SetWindowPos(w, IntPtr.Zero, area.Left + (area.Width - width) / 2,
                    area.Top + (area.Height - height) / 2, width, height, 0x4014)) return true;
                for (int i = 0; i < 10 && !Visible(ReadBox(w)); i++) Thread.Sleep(25);
                if (!Visible(ReadBox(w))) return true;
            }
            if (!SetForegroundWindow(w)) FlashWindow(w, true);
            found = true;
            return false;
        }, IntPtr.Zero);
        return found;
    }
}
"@
    }
}

function Show-TrialWindow([switch]$Initial) {
    Initialize-TrialWindow
    return [TrialWindow]::Restore($Initial.IsPresent)
}

function Test-TrialWindowClose([string]$Stage, [int]$Code, [string]$Diagnostic) {
    # Xephyr has no WM_DELETE_WINDOW handler. Closing its mapped window
    # disconnects its X client with status 1. Keep the raw status in both logs.
    return $Stage -eq 'Run' -and $Code -eq 74 -and
        ($Diagnostic -split '\r?\n' -ccontains 'Xephyr exited unexpectedly after ready: exit code 1')
}

function Get-TrialToken {
    $ErrorActionPreference = 'Continue'
    $token = & wsl.exe -d Claude-WSL -u claude --exec /usr/bin/timeout 2 /usr/bin/head -c 34 /run/claude-workspace/input-method/trial-desktop/ready 2>$null
    if ($LASTEXITCODE -eq 0 -and "$token" -cmatch '^[a-f0-9]{32}$') { return "$token" }
}

function Resolve-TrialSession {
    # Give a simultaneous first click time to map its window.
    for ($i=0; $i -lt 12; $i++) {
        if (Show-TrialWindow) { return $false }
        Start-Sleep -Milliseconds 500
    }
    Add-Type -AssemblyName System.Windows.Forms
    $token = Get-TrialToken
    if (!$token) {
        [Windows.Forms.MessageBox]::Show('桌面正在启动或退出。请稍候再试。若持续没有窗口，请查看 outputs 目录下的 trial-desktop-launch 日志。','Claude-WSL') | Out-Null
        return $false
    }
    if (Show-TrialWindow) { return $false }
    $answer = [Windows.Forms.MessageBox]::Show(
        "Xfce 正在运行，但没有找到可用的窗口。是否关闭这个桌面并重新打开？`n`n桌面内未保存的工作可能丢失。选择「否」会保留当前会话。",
        'Claude-WSL', 'YesNo', 'Warning', 'Button2')
    if ($answer -ne 'Yes' -or (Get-TrialToken) -ne $token) { return $false }
    & wsl.exe -d Claude-WSL -u claude --exec /usr/bin/mkdir "/run/claude-workspace/input-method/trial-desktop/close-$token"
    if ($LASTEXITCODE -ne 0) { throw '无法请求关闭 Xfce。' }
    for ($i=0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 500
        if ((Get-TrialToken) -ne $token) { return $true }
    }
    throw 'Xfce 仍在退出，请稍后重试。'
}

function Enter-TrialMutex([int]$Timeout) {
    try { return $desktopMutex.WaitOne($Timeout) }
    catch [Threading.AbandonedMutexException] { return $true }
}
$failureTitle = '桌面启动失败'
$desktopMutex = [Threading.Mutex]::new($false, 'Local\ClaudeWSL-TrialDesktop-Launcher')
$desktopMutexOwned = $false
$env:WSL_UTF8 = '1'
$ErrorActionPreference='Stop'
$runId=(Get-Date -Format 'yyyyMMdd-HHmmss-fff')+'-'+$PID+'-'+[Guid]::NewGuid().ToString('N').Substring(0,8)
$launchLog=Join-Path $PSScriptRoot ('trial-desktop-launch-'+$runId+'.log')
try {
    $desktopMutexOwned = Enter-TrialMutex 0
    # Older launchers can leave a live window without a Windows mutex.
    if ($desktopMutexOwned) {
        try { if (Show-TrialWindow) { exit 0 } }
        catch { 'Window discovery unavailable.' | Add-Content -LiteralPath $launchLog -Encoding utf8 }
    }
    if (-not $desktopMutexOwned) {
        if (-not (Resolve-TrialSession)) { exit 0 }
        $desktopMutexOwned = Enter-TrialMutex 15000
        if (-not $desktopMutexOwned) { throw '上一个桌面启动器仍在退出，请稍后重试。' }
    }
    # Only the launcher that owns the session should replace the log pointer.
    $launchLog|Set-Content -LiteralPath (Join-Path $PSScriptRoot 'trial-desktop-last-log.txt') -Encoding utf8
    $launcher=Join-Path $PSScriptRoot 'Start-Claude-WSL.ps1'
    try {
        Initialize-TrialWindow
        $env:CLAUDE_TRIAL_SIZE = [TrialWindow]::InitialSize()
    } catch { 'Working area unavailable, using default size.' | Add-Content -LiteralPath $launchLog -Encoding utf8 }
    # Windows PowerShell 5.1 can turn native stderr into a terminating
    # error under *>> and Stop. Keep both pipes outside its error stream.
    function Invoke-DesktopStage([string]$Stage) {
        $info = New-Object Diagnostics.ProcessStartInfo
        $info.FileName = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
        $info.Arguments = '-NoProfile -ExecutionPolicy Bypass -File "' + $launcher + '" -Mode ' + $Stage
        if ($Stage -eq 'Run') { $info.Arguments += ' -Command /usr/local/bin/claude-trial-desktop' }
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.StandardOutputEncoding = [Text.Encoding]::UTF8
        $info.StandardErrorEncoding = [Text.Encoding]::UTF8
        "Starting $Stage" | Add-Content -LiteralPath $launchLog -Encoding utf8
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $child = [Diagnostics.Process]::Start($info)
        try {
            $stdout = $child.StandardOutput.ReadToEndAsync()
            $stderr = $child.StandardError.ReadToEndAsync()
            if ($Stage -eq 'Run') {
                # WSLg may map the first window behind the panel or off-screen.
                try {
                    for ($i=0; $i -lt 30 -and !$child.WaitForExit(500); $i++) {
                        if (Show-TrialWindow -Initial) {
                            "Window visible in $($clock.ElapsedMilliseconds) ms" | Add-Content -LiteralPath $launchLog -Encoding utf8
                            break
                        }
                    }
                } catch { 'Window activation unavailable.' | Add-Content -LiteralPath $launchLog -Encoding utf8 }
            }
            $child.WaitForExit()
            if ($Stage -eq 'Init') { "Network check in $($clock.ElapsedMilliseconds) ms" | Add-Content -LiteralPath $launchLog -Encoding utf8 }
            # A background proxy can retain inherited pipe handles after Init exits.
            foreach ($stream in @($stderr, $stdout)) {
                if ($stream.Wait(1000)) {
                    if ($stream.Result) { $stream.Result.Trim() | Add-Content -LiteralPath $launchLog -Encoding utf8 }
                } else {
                    'Output pipe still open after child exit.' | Add-Content -LiteralPath $launchLog -Encoding utf8
                }
            }
            "$Stage exit code $($child.ExitCode)" | Add-Content -LiteralPath $launchLog -Encoding utf8
            if ($stderr.IsCompleted -and (Test-TrialWindowClose $Stage $child.ExitCode $stderr.Result)) {
                'Xephyr window disconnected after ready. Closing without a dialog.' | Add-Content -LiteralPath $launchLog -Encoding utf8
                return 0
            }
            return $child.ExitCode
        } finally { $child.Dispose() }
    }
    # A transient IP-check timeout closes the existing guard. Retry through the
    # normal launcher, preserving the pinned-exit and isolation checks.
    for($attempt=1;$attempt -le 3;$attempt++){
        ('Network initialization attempt '+$attempt) | Add-Content -LiteralPath $launchLog -Encoding utf8
        $stageExit = Invoke-DesktopStage Init
        if($stageExit -eq 0){break}
        if($attempt -lt 3){Start-Sleep -Seconds 2}
    }
    if($stageExit -ne 0){throw ('Desktop network initialization failed. Log: '+$launchLog)}
    # Read-only check: log degraded graphics without blocking a hidden launcher.
    try {
        & { $ErrorActionPreference = 'Continue'; & (Join-Path $PSScriptRoot 'Check-WSLg-Display.ps1') } *>&1 | Add-Content -LiteralPath $launchLog -Encoding utf8
    } catch {
        ('Display health check unavailable: '+$_.Exception.Message) | Add-Content -LiteralPath $launchLog -Encoding utf8
    }
    $stageExit = Invoke-DesktopStage Run
    # Linux can outlive its Windows launcher. Never treat this as remote mode.
    if ($stageExit -eq 73) {
        if (-not (Resolve-TrialSession)) { exit 0 }
        $stageExit = Invoke-DesktopStage Run
    }
    if($stageExit -ne 0){
        $details=(Get-Content -LiteralPath $launchLog -Tail 12 -ErrorAction SilentlyContinue)-join [Environment]::NewLine
        if ($stageExit -eq 74) { $failureTitle = 'Xfce 桌面运行中意外退出' }
        throw ($failureTitle+'。日志：'+$launchLog+[Environment]::NewLine+$details)
    }
} catch {
    $failureMessage=$_.Exception.Message
    $failureMessage | Add-Content -LiteralPath $launchLog -Encoding utf8 -ErrorAction SilentlyContinue
    $failureMessage | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'trial-desktop-error.txt') -Encoding utf8
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show(
            "$failureTitle。详细错误已保存到：`n$launchLog`n`n$failureMessage",
            "Claude-WSL $failureTitle",
            [System.Windows.Forms.MessageBoxButtons]::OK,
            [System.Windows.Forms.MessageBoxIcon]::Error) | Out-Null
    } catch {
        # Keep the original failure and log even if a dialog cannot be shown.
    }
    exit 1
} finally {
    if ($desktopMutexOwned) { $desktopMutex.ReleaseMutex() }
    $desktopMutex.Dispose()
}
