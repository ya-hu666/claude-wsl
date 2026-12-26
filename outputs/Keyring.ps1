param([switch]$Configure)

function Get-KeyringPath {
    Join-Path (Split-Path -Parent $PSScriptRoot) 'runtime/keyring.dpapi'
}

function Write-KeyringPassword([IO.Stream]$Stream) {
    # Windows PowerShell's default SecureString export uses current-user DPAPI.
    $secret = ConvertTo-SecureString -String ([IO.File]::ReadAllText((Get-KeyringPath))) -ErrorAction Stop
    $ptr = [IntPtr]::Zero
    $chars = $bytes = $null
    try {
        $ptr = [Runtime.InteropServices.Marshal]::SecureStringToGlobalAllocUnicode($secret)
        $chars = [char[]]::new($secret.Length)
        [Runtime.InteropServices.Marshal]::Copy($ptr, $chars, 0, $chars.Length)
        $bytes = [Text.Encoding]::UTF8.GetBytes($chars)
        if ($bytes.Length -le 4096) { $Stream.Write($bytes, 0, $bytes.Length) }
    } finally {
        if ($bytes) { [Array]::Clear($bytes, 0, $bytes.Length) }
        if ($chars) { [Array]::Clear($chars, 0, $chars.Length) }
        [Runtime.InteropServices.Marshal]::ZeroFreeGlobalAllocUnicode($ptr)
        $secret.Dispose()
    }
}

function Unlock-StandaloneKeyring([string]$Gateway) {
    if (![IO.File]::Exists((Get-KeyringPath))) { return }
    . (Join-Path $PSScriptRoot 'Native-Process.ps1')
    $process = $null
    try {
        $process = Start-NativeProcess "$env:SystemRoot\System32\wsl.exe" @(
            '-d','Claude-WSL','-u','root','--exec','/usr/local/sbin/claude-workspace','run',$Gateway,
            '/usr/bin/timeout','10','/usr/local/libexec/claude-unlock-keyring','--standalone') -RedirectInput
        $out = $process.StandardOutput.ReadToEndAsync()
        $err = $process.StandardError.ReadToEndAsync()
        Write-KeyringPassword $process.StandardInput.BaseStream
        $process.StandardInput.Close()
        if (!$process.WaitForExit(15000) -or $process.ExitCode -ne 0) { throw 'Unlock unavailable' }
    } catch {
        Write-Warning '无法自动解锁默认密钥环，Claude 仍可按原方式打开。'
    } finally {
        if ($process) { $process.StandardInput.Close(); $process.Dispose() }
    }
}

if ($Configure) {
    $ErrorActionPreference = 'Stop'
    $path = Get-KeyringPath
    Write-Host '当前 Windows 用户启动 Xfce 或独立 Claude 时，将自动解锁整个 Linux 默认密钥环。仅在可信的个人电脑上启用。'
    $value = Read-Host '输入已有的默认密钥环密码（不是 Claude 账号密码），直接回车则忘记已保存的密码' -AsSecureString
    try {
        if (!$value.Length) {
            [IO.File]::Delete($path)
            Write-Host '已关闭自动解锁。已解锁的会话不受影响。'
        } else {
            if ($value.Length -gt 1024) { throw '密码过长，未保存。' }
            [IO.File]::WriteAllText($path, (ConvertFrom-SecureString $value))
            Write-Host '已加密保存。下次启动时尝试解锁。密码有误时请重新运行此命令。'
        }
    } finally { $value.Dispose() }
}
