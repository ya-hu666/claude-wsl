# Prefer this engine's modules even when started from a PowerShell 7 terminal.
if ($PSVersionTable.PSEdition -eq 'Desktop') {
    $native = Join-Path $PSHOME 'Modules'
    $env:PSModulePath = (@($native) + @($env:PSModulePath -split ';' | Where-Object { $_ -and $_ -ne $native })) -join ';'
}
function Show-TrialWindow {
    if (-not ('TrialWindow' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class TrialWindow {
    delegate bool Callback(IntPtr hwnd, IntPtr arg);
    [DllImport("user32.dll")] static extern bool EnumWindows(Callback callback, IntPtr arg);
    [DllImport("user32.dll", CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr w, StringBuilder text, int count);
    [DllImport("user32.dll")] static extern bool IsIconic(IntPtr w);
    [DllImport("user32.dll")] static extern bool IsHungAppWindow(IntPtr w);
    [DllImport("user32.dll")] static extern bool ShowWindowAsync(IntPtr w, int command);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr w, uint flags);
    [DllImport("user32.dll")] static extern bool SetWindowPos(IntPtr w, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr w);
    [DllImport("user32.dll")] static extern bool FlashWindow(IntPtr w, bool invert);
    public static bool Restore() {
        bool found = false;
        EnumWindows(delegate(IntPtr w, IntPtr unused) {
            var title = new StringBuilder(512);
            GetWindowText(w, title, title.Capacity);
            string name = title.ToString();
            if (!name.StartsWith("Claude-WSL Desktop (Trial)", StringComparison.Ordinal) || IsHungAppWindow(w)) return true;
            ShowWindowAsync(w, IsIconic(w) ? 9 : 5);
            // Move only windows that are completely off all current monitors.
            if (MonitorFromWindow(w, 0) == IntPtr.Zero) SetWindowPos(w, IntPtr.Zero, 32, 32, 0, 0, 0x4001);
            if (!SetForegroundWindow(w)) FlashWindow(w, true);
            found = true;
            return false;
        }, IntPtr.Zero);
        return found;
    }
}
"@
    }
    return [TrialWindow]::Restore()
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
$desktopMutex = [Threading.Mutex]::new($false, 'Local\ClaudeWSL-TrialDesktop-Launcher')
$desktopMutexOwned = $false
$env:WSL_UTF8 = '1'
$ErrorActionPreference='Stop'
$runId=(Get-Date -Format 'yyyyMMdd-HHmmss-fff')+'-'+$PID+'-'+[Guid]::NewGuid().ToString('N').Substring(0,8)
$launchLog=Join-Path $PSScriptRoot ('trial-desktop-launch-'+$runId+'.log')
$failureTitle='Claude-WSL 桌面启动失败'
$failureText='桌面启动失败。'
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
        $child = [Diagnostics.Process]::Start($info)
        try {
            $stdout = $child.StandardOutput.ReadToEndAsync()
            $stderr = $child.StandardError.ReadToEndAsync()
            if ($Stage -eq 'Run') {
                # WSLg may map the first window behind the panel or off-screen.
                try {
                    for ($i=0; $i -lt 30 -and !$child.WaitForExit(500); $i++) {
                        if (Show-TrialWindow) { break }
                    }
                } catch { 'Window activation unavailable.' | Add-Content -LiteralPath $launchLog -Encoding utf8 }
            }
            $child.WaitForExit()
            # A background proxy can retain inherited pipe handles after Init exits.
            foreach ($stream in @($stderr, $stdout)) {
                if ($stream.Wait(1000)) {
                    if ($stream.Result) { $stream.Result.Trim() | Add-Content -LiteralPath $launchLog -Encoding utf8 }
                } else {
                    'Output pipe still open after child exit.' | Add-Content -LiteralPath $launchLog -Encoding utf8
                }
            }
            "$Stage exit code $($child.ExitCode)" | Add-Content -LiteralPath $launchLog -Encoding utf8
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
    if($stageExit -eq 74){
        # The desktop was in use. Its log and the lines above name the program and its exit code or signal.
        $failureTitle='Claude-WSL 桌面意外退出'
        $failureText='桌面已经正常启动，但在运行中意外退出，未保存的内容可能已丢失。可以重新打开桌面。'
        $reason=(Get-Content -LiteralPath $launchLog -Encoding utf8 | Where-Object { $_ -match 'exited unexpectedly' } | Select-Object -Last 1)
        throw ('Desktop ended unexpectedly. Log: '+$launchLog+[Environment]::NewLine+$reason)
    }
    if($stageExit -ne 0){
        $details=(Get-Content -LiteralPath $launchLog -Tail 12 -ErrorAction SilentlyContinue)-join [Environment]::NewLine
        throw ('Desktop startup failed. Log: '+$launchLog+[Environment]::NewLine+$details)
    }
} catch {
    $failureMessage=$_.Exception.Message
    $failureMessage | Add-Content -LiteralPath $launchLog -Encoding utf8 -ErrorAction SilentlyContinue
    $failureMessage | Set-Content -LiteralPath (Join-Path $PSScriptRoot 'trial-desktop-error.txt') -Encoding utf8
    try {
        Add-Type -AssemblyName System.Windows.Forms
        [System.Windows.Forms.MessageBox]::Show(
            "${failureText}详细错误已保存到：`n$launchLog`n`n$failureMessage",
            $failureTitle,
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
