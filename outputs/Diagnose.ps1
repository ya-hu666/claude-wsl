# Collect what is needed to find out why the installation or the network fails, in one text
# file without passwords, links and public addresses. Works with a half-finished installation,
# without Node.js, without administrator rights and on its own, outside the project folder.
# It changes nothing: it only starts the distribution when the user agrees, and stops it again.
param(
    [string]$Root,               # Project folder. Found automatically when omitted
    [string]$Near,               # Where the single-file version was started from
    [string]$OutputDirectory,    # Downloads when omitted
    [switch]$Start,              # Start a stopped distribution without asking
    [switch]$NoStart,            # Leave a stopped distribution alone without asking
    [switch]$NoOpen,             # Do not open the finished file
    [switch]$DefineOnly          # Only define the functions, for the tests
)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$name = 'Claude-WSL'
$scriptFolder = $PSScriptRoot
$system32 = Join-Path $env:SystemRoot 'System32'
$dot = [string][char]0xE000      # Stands for the dots of version numbers, which look like addresses
$open = [string][char]0xE001     # Stand for the < and > of a label until everything is replaced
$close = [string][char]0xE002

#region Running things with a time limit
# Native output is collected as bytes, because old versions of wsl.exe write UTF-16.
function ConvertTo-NativeArgument([string]$Value) {
    if ($Value -and $Value -notmatch '[\s"]') { return $Value }
    '"' + ($Value -replace '(\\*)"', '$1$1\"' -replace '(\\+)$', '$1$1') + '"'
}
function ConvertFrom-NativeBytes([byte[]]$Bytes) {
    if (!$Bytes -or !$Bytes.Length) { return '' }
    $zeros = 0
    foreach ($b in $Bytes) { if ($b -eq 0) { $zeros++ } }
    $encoding = if ($zeros * 5 -gt $Bytes.Length) { [Text.Encoding]::Unicode } else { New-Object Text.UTF8Encoding($false) }
    $encoding.GetString($Bytes).Replace([string][char]0, '').Replace([string][char]0xFEFF, '').Trim()
}
function Start-Native([string]$File, [string[]]$Arguments, [string]$InputText) {
    $run = [pscustomobject]@{Process=$null; Out=(New-Object IO.MemoryStream); Err=(New-Object IO.MemoryStream); Tasks=@(); Failure=$null}
    try {
        $info = New-Object Diagnostics.ProcessStartInfo
        $info.FileName = $File
        $info.Arguments = (@($Arguments) | ForEach-Object { ConvertTo-NativeArgument $_ }) -join ' '
        $info.UseShellExecute = $false
        $info.CreateNoWindow = $true
        $info.RedirectStandardInput = $true
        $info.RedirectStandardOutput = $true
        $info.RedirectStandardError = $true
        $info.EnvironmentVariables['WSL_UTF8'] = '1'
        $run.Process = [Diagnostics.Process]::Start($info)
        $run.Tasks = @($run.Process.StandardOutput.BaseStream.CopyToAsync($run.Out), $run.Process.StandardError.BaseStream.CopyToAsync($run.Err))
        try {
            if ($InputText) {
                $bytes = [Text.Encoding]::ASCII.GetBytes($InputText)
                $run.Process.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
            }
            $run.Process.StandardInput.BaseStream.Dispose()
        } catch { }   # The program ended without reading its input.
    } catch { $run.Failure = $_.Exception.GetBaseException().Message }
    $run
}
function Wait-Native($Run, [int]$Seconds) {
    $result = [pscustomobject]@{Code=$null; Out=''; Err=''; TimedOut=$false}
    if ($Run.Failure) { $result.Err = $Run.Failure; return $result }
    if ($Run.Process.WaitForExit($Seconds * 1000)) { $result.Code = $Run.Process.ExitCode }
    else { $result.TimedOut = $true; try { $Run.Process.Kill() } catch { } }
    # A program started by this one can keep the pipes open, so this wait is limited as well.
    try { $null = [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]$Run.Tasks, 2000) } catch { }
    $result.Out = ConvertFrom-NativeBytes $Run.Out.ToArray()
    $result.Err = ConvertFrom-NativeBytes $Run.Err.ToArray()
    $result
}
function Invoke-Native([string]$File, [string[]]$Arguments, [int]$Seconds, [string]$InputText) {
    Wait-Native (Start-Native $File $Arguments $InputText) $Seconds
}
function Get-Outcome($Result, [int]$Seconds) {
    if ($Result.TimedOut) { return "超过 $Seconds 秒没有响应" }
    if ($null -eq $Result.Code) { return '无法运行' }
    if ($Result.Code -eq 0) { '正常' } else { "退出码 $($Result.Code)" }
}

# PowerShell commands run in a runspace of their own, so that a hanging one can be left behind.
# They write lines of the report as strings, and facts for the summary as hashtables.
$probePrelude = @'
function Item([string]$Label, [scriptblock]$Get) {
    try { $value = @(& $Get | Where-Object { "$_" }) -join '，'; if (!$value) { $value = '无' } }
    catch { $value = '读取失败（' + ($_.Exception.GetBaseException().Message -replace '\s*[\r\n]+\s*', ' ') + '）' }
    $Label + '：' + $value
}
function Version($Value) { ([string]$Value).Replace('.', [string][char]0xE000) }
function YesNo($Value) { if ($Value) { '是' } else { '否' } }
'@
$facts = @{}
function Invoke-Probe([string]$Title, [int]$Seconds, [scriptblock]$Script, [hashtable]$Values = @{}) {
    Write-Host "  $Title"
    $lines = New-Object Collections.Generic.List[string]
    $shell = [PowerShell]::Create()
    $output = New-Object 'Management.Automation.PSDataCollection[psobject]'
    $nothing = New-Object 'Management.Automation.PSDataCollection[psobject]'
    $nothing.Complete()
    try {
        $null = $shell.AddScript("param(`$Values)`n`$ErrorActionPreference = 'Stop'; `$ProgressPreference = 'SilentlyContinue'`n" + $probePrelude + "`n" + $Script.ToString()).AddArgument($Values)
        $running = $shell.BeginInvoke($nothing, $output)
        $finished = $running.AsyncWaitHandle.WaitOne($Seconds * 1000)
        $failure = $null
        if ($finished) { try { $null = $shell.EndInvoke($running) } catch { $failure = $_.Exception.GetBaseException().Message } }
        else { $null = $shell.BeginStop($null, $null); $facts['Abandoned'] = $true }
        foreach ($item in @($output)) {
            if ($null -eq $item) { continue }
            if ($item -is [hashtable]) { foreach ($key in $item.Keys) { $facts[$key] = $item[$key] } }
            else { $lines.Add([string]$item) }
        }
        if ($failure) { $lines.Add('读取失败：' + ($failure -replace '\s*[\r\n]+\s*', ' ')) }
        if (!$finished) { $lines.Add("超过 $Seconds 秒没有响应，已跳过。") }
    } catch { $lines.Add("读取失败：$($_.Exception.GetBaseException().Message)") }
    $lines.ToArray()
}
#endregion

#region Removing private data
# Words that the report itself uses. Hiding them would only make it unreadable, and showing
# them gives nothing away.
$ordinaryWords = @('claude', 'claude-wsl', 'wsl', 'root', 'admin', 'administrator', 'user', 'users', 'public', 'default', 'windows', 'linux', 'ubuntu',
    'proxy', 'mihomo', 'clash', 'direct', 'reject', 'global', 'pass', 'pinned exit', 'upstream fallback', 'localhost', 'true', 'false', 'null', 'none', 'auto',
    'http', 'https', 'socks5', 'subscription', 'network', 'internet', 'error', 'node', 'exit', 'name', 'type', 'server', 'port', 'test', 'match', 'info', 'warning',
    '网络', '节点', '代理', '错误', '正常', '自动', '直连', '出口')
# Files with these extensions are not host names. The second list also contains real
# top-level domains, so those count as files only as "name.extension".
$fileTypes = 'ps1|cmd|exe|dll|json|yaml|yml|log|txt|cjs|js|mjs|conf|nft|wsl|pin|lock|toml|html|ini|service|deb|list|gpg|sources|gz|xz|tar|img|vhdx|new|status|tmp|cs|rdp|wslconfig|desktop|asc|template|pid|enabled|err|out|msi|sys|psm1|psd1|cdxml|mum|lnk'
$ambiguousTypes = 'sh|py|md|zip|so'
$publicHosts = 'github\.com|githubusercontent\.com|ubuntu\.com|nodejs\.org|claude\.ai|claude\.com|anthropic\.com|ipify\.org|icanhazip\.com|gstatic\.com|google\.com|microsoft\.com|windows\.com|mozilla\.org|mozilla\.net|npmjs\.org|openai\.com|chatgpt\.com|checkip\.amazonaws\.com'
$downloadHosts = '^(?:[\w-]+\.)*(?:ubuntu\.com|nodejs\.org)$'

function Test-PublicAddress([string]$Address) {
    $p = $Address.Split('.') | ForEach-Object { [int]$_ }
    !($p[0] -in 0, 10, 127 -or $p[0] -ge 224 -or ($p[0] -eq 169 -and $p[1] -eq 254) -or ($p[0] -eq 172 -and $p[1] -ge 16 -and $p[1] -le 31) -or
        ($p[0] -eq 192 -and $p[1] -eq 168) -or ($p[0] -eq 198 -and $p[1] -in 18, 19))
}
function New-Redactor { [pscustomobject]@{Known=(New-Object 'Collections.Generic.Dictionary[string,string]'); Labels=@{}; Counts=@{}; Removed=0} }
# The same value always gets the same number, so that the reader can still compare two of them.
function Get-Label($Redactor, [string]$Kind, [string]$Value) {
    $key = $Kind + "`n" + $Value.ToLowerInvariant()
    if (!$Redactor.Labels.ContainsKey($key)) {
        $Redactor.Counts[$Kind] = 1 + [int]$Redactor.Counts[$Kind]
        $Redactor.Labels[$key] = "$open$Kind-$($Redactor.Counts[$Kind])$close"
    }
    $Redactor.Labels[$key]
}
function Add-Known($Redactor, [string]$Kind, [string]$Value) {
    $value = $Value.Trim()
    if ($value.Length -lt 2 -or $value -in $ordinaryWords -or ($value -match '^[\d.:]+$' -and $value.Length -lt 6)) { return }
    # Addresses are numbered by their own rule.
    if ($value -match '^\d{1,3}(\.\d{1,3}){3}$') { return }
    # Nodes often pretend to be a well-known site, which is no secret.
    if ($Kind -eq '服务器' -and $value -match "^(?:[\w-]+\.)*(?:$publicHosts)$") { return }
    $forms = @($value, $value.Replace('\', '\\').Replace('"', '\"'))   # The second one as in JSON and in logs
    if ($Kind -in '密码', '用户名') { $forms += [Uri]::EscapeDataString($value), [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($value)).TrimEnd('=') }
    foreach ($form in $forms) {
        if ($form.Length -ge 2 -and !$Redactor.Known.ContainsKey($form)) { $Redactor.Known[$form] = $Kind }
    }
}
function Protect-Text($Redactor, [string]$Text) {
    $r = $Redactor
    $options = [Text.RegularExpressions.RegexOptions]'IgnoreCase,CultureInvariant'
    # 1. Values that are known from the configuration and from Windows, longest first.
    foreach ($value in @($r.Known.Keys | Sort-Object Length -Descending)) {
        if ($Text.IndexOf($value, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
        $kind = $r.Known[$value]
        $label = if ($kind -in '节点', '服务器') { Get-Label $r $kind $value } else { "$open$kind$close" }
        # Whole words only, except for scripts without spaces and for values with punctuation at the edge.
        $before = if ($value[0] -match '[A-Za-z0-9]') { '(?<![A-Za-z0-9])' } else { '' }
        $after = if ($value[$value.Length - 1] -match '[A-Za-z0-9]') { '(?![A-Za-z0-9])' } else { '' }
        if ($kind -eq '密码' -and $value.Length -ge 6) { $before = ''; $after = '' }
        $Text = [regex]::Replace($Text, $before + [regex]::Escape($value) + $after, $label.Replace('$', '$$'), $options)
    }
    # 2. Web and node links: the host stays only when it is a well-known one.
    $Text = [regex]::Replace($Text, '(?<![a-z0-9])([a-z][a-z0-9+.-]*)://([^\s"''<>|，。；：、（）]+)', {
        param($m)
        $rest = $m.Groups[2].Value
        $authority = ($rest -split '[/?#]', 2)[0]
        $authority = $authority.Substring($authority.LastIndexOf('@') + 1)
        $hostName = $authority -replace ':\d+$', ''
        $local = $hostName -eq 'localhost' -or ($hostName -match '^\d{1,3}(\.\d{1,3}){3}$' -and !(Test-PublicAddress $hostName))
        if ($m.Groups[1].Value -match '^(https?|socks5h?|tcp|udp)$' -and ($local -or $hostName -match "^(?:[\w-]+\.)*(?:$publicHosts)$")) {
            $path = if ($hostName -match $downloadHosts -and $rest -match '^[^/?#]+(/[^?#]*)') { $Matches[1] } else { '' }
            $m.Groups[1].Value + '://' + $authority + $path
        } else { $m.Groups[1].Value + "://$($open)网址$close" }
    }, $options)
    # 3. Mail addresses, Windows profiles, identifiers and hardware addresses.
    $Text = [regex]::Replace($Text, '[A-Z0-9._%+-]+@[A-Z0-9-]+(?:\.[A-Z0-9-]+)*\.[A-Z]{2,}', "$($open)邮箱$close", $options)
    $Text = [regex]::Replace($Text, '([\\/]+(?:Users|Documents and Settings)[\\/]+)(?!Public\b|Default\b|\uE001)[^\\/\r\n"''<>|:*?，。；）]+', "`$1$($open)用户$close", $options)
    $Text = [regex]::Replace($Text, '(/home/)(?!claude\b)[^/\s"'':]+', "`$1$($open)用户$close", $options)
    $Text = [regex]::Replace($Text, '\b[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\b', "$($open)标识$close", $options)
    $Text = [regex]::Replace($Text, '\bS-1-5-21(?:-\d+)+', "$($open)标识$close", $options)
    $Text = [regex]::Replace($Text, '(?<![0-9a-f:-])[0-9a-f]{2}(?:([:-])[0-9a-f]{2})(?:\1[0-9a-f]{2}){4}(?![0-9a-f:-])', "$($open)网卡地址$close", $options)
    # 4. "password: value" and its relatives.
    $Text = [regex]::Replace($Text, '(?<![A-Z])((?:[A-Z_-]*(?:password|passwd|passphrase|secret|token|uuid|psk|cookie|credential|api[-_]?key)|pwd|pass|auth(?:orization|-str)?|user(?:name)?|private-?key|public-?key|short-?id|sni|servername|密码|口令|令牌|密钥|用户名|账号)["'']?\s*[:=：]\s*)("[^"\r\n]*"|''[^''\r\n]*''|(?:Bearer |Basic )?[^\s,;}\]"''，；）]+)', "`$1$($open)已隐藏$close", $options)
    $Text = [regex]::Replace($Text, '\b(Bearer|Basic)\s+[A-Z0-9+/=._~-]{6,}', "`$1 $($open)已隐藏$close", $options)
    # 5. Addresses. Private and reserved ranges stay, because the diagnosis needs them.
    $Text = [regex]::Replace($Text, '(?<![0-9a-z:.])(?:[0-9a-f]{0,4}:){2,7}(?:[0-9a-f]{1,4}|(?:\d{1,3}\.){3}\d{1,3})?(?:%\w+)?(?![0-9a-z:])', {
        param($m)
        $address = $null
        $plain = $m.Value -replace '%.*$', ''
        if ($plain -in '::', '::1' -or $plain -notmatch '::|^(?:[0-9a-f]+:){7}|\.' -or ![Net.IPAddress]::TryParse($plain, [ref]$address)) { $m.Value }
        else { Get-Label $r 'IPv6' $address.ToString() }
    }, $options)
    $Text = [regex]::Replace($Text, '(?<![\d.])((?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d))(?!\d|\.\d)(:\d{1,5}(?!\d))?', {
        param($m)
        $address = $m.Groups[1].Value
        if ($address -match '^0\d|\.0\d') { return Get-Label $r '公网IP' $address }
        if ($address -in '1.1.1.1', '223.5.5.5', '1.12.12.12') { return $m.Value }   # The public DNS servers in this project
        if (!(Test-PublicAddress $address)) { return $m.Value }
        $port = $m.Groups[2].Value
        (Get-Label $r '公网IP' $address) + $(if ($port -and $port -notin ':80', ':443', ':53') { ':<端口>' } else { $port })
    }, $options)
    # 6. Host names.
    $Text = [regex]::Replace($Text, '(?<![A-Z0-9_@.-])((?:[A-Z0-9_](?:[A-Z0-9_-]*[A-Z0-9_])?\.)+(?:[A-Z][A-Z0-9-]*[A-Z0-9]))(?![A-Z0-9_-])(:\d{1,5})?', {
        param($m)
        $value = $m.Groups[1].Value
        $port = $m.Groups[2].Value
        if ($value -match "^(?:[\w-]+\.)*(?:$publicHosts)$" -or $value -match '^Claude-WSL\.') { return $m.Value }
        if (!$port -and ($value -match "\.(?:$fileTypes)$" -or $value -match "^[\w-]+\.(?:$ambiguousTypes)$" -or $value -cmatch '^(?:System|Microsoft|Windows|Wsl)\.')) { return $m.Value }
        (Get-Label $r '域名' $value) + $(if ($port -and $port -notin ':80', ':443', ':53') { ':<端口>' } else { $port })
    }, $options)
    # 7. Anything else that looks like a key.
    $Text = [regex]::Replace($Text, '(?<![A-Z0-9])(?=[A-Z+=]*\d)(?=[\d+=]*[A-Z])[A-Z0-9+=]{16,}', "$($open)长字符串$close", $options)
    $Text.Replace($open, '<').Replace($close, '>')
}

# Reads the private files only to know what has to be hidden. Any format that mihomo accepts:
# JSON, YAML, or a list of node links, possibly in Base64.
$readSecrets = {
    $kinds = @{password='密码'; username='用户名'; server='服务器'; name='节点'; node='节点'; exitnode='节点'; url='网址'; path='路径'}
    $found = New-Object 'Collections.Generic.HashSet[string]'
    function Add($Kind, $Value) { $null = $found.Add($Kind + "`n" + $Value) }
    function Read-Settings([string]$Text) {
        $keys = 'password|username|user|server|name|node|exitNode|url|path|uuid|token|auth|auth-str|sni|servername|host|psk|obfs-password|obfs-host|private-key|public-key|pre-shared-key|short-id|short_id|ip|add|id|ps|peer|dialer-proxy'
        foreach ($m in [regex]::Matches($Text, '(?im)(?<![\w-])["'']?(' + $keys + ')["'']?\s*:\s*(?:"((?:[^"\\\r\n]|\\.)*)"|''([^''\r\n]*)''|([^\s,\[\]{}"''][^,\]}\r\n]*))')) {
            $key = $m.Groups[1].Value.ToLowerInvariant()
            $value = ($m.Groups[2].Value + $m.Groups[3].Value + $m.Groups[4].Value).Trim()
            if ($m.Groups[2].Success -and $value.Contains('\')) { try { $value = [regex]::Unescape($value.Replace('\/', '/')) } catch { } }
            $kind = switch -Regex ($key) { '^(name|node|exitnode|ps|peer|dialer-proxy)$' { '节点' } '^(server|sni|servername|host|obfs-host|ip|add)$' { '服务器' } '^(url|path)$' { '网址' } '^user' { '用户名' } default { '密码' } }
            Add $kind $value
            if ($key -eq 'url' -and $value -match '^\w+://(?:[^/@]*@)?([^/:?#]+)') { Add '服务器' $Matches[1] }
            if ($key -eq 'url') { foreach ($part in $value -split '[/?&=#]') { if ($part.Length -ge 8) { Add '密码' $part } } }
        }
    }
    function Read-Links([string]$Text) {
        foreach ($m in [regex]::Matches($Text, '(?im)^\s*(\w+)://(\S+)')) {
            $body = $m.Groups[2].Value
            if ($m.Groups[1].Value -in 'http', 'https') { continue }
            if ($body -match '#(.+)$') { Add '节点' ([Uri]::UnescapeDataString($Matches[1])) }
            if ($body -match '^([^@/?#]+)@([^:/?#]+)') { Add '密码' ([Uri]::UnescapeDataString($Matches[1])); Add '服务器' $Matches[2]; $plain = ConvertFrom-Loose $Matches[1]; if ($plain -match ':(.+)$') { Add '密码' $Matches[1] } }
            else { $plain = ConvertFrom-Loose (($body -split '[#?]')[0]); if ($plain) { Read-Settings $plain; if ($plain -match ':([^:@]+)@([^:/]+)') { Add '密码' $Matches[1]; Add '服务器' $Matches[2] } } }
        }
    }
    function ConvertFrom-Loose([string]$Value) {
        $value = ($Value -replace '\s', '').Replace('-', '+').Replace('_', '/').TrimEnd('=')
        if ($value.Length -lt 8 -or $value -notmatch '^[A-Za-z0-9+/]+$') { return '' }
        try { [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($value.PadRight([int][Math]::Ceiling($value.Length / 4) * 4, '='))) } catch { '' }
    }
    if ($Values.Folder -and [IO.Directory]::Exists($Values.Folder)) {
        foreach ($file in [IO.Directory]::GetFiles($Values.Folder)) {
            if ($file -notmatch '\.(json|yaml|yml|pin|new|tmp)$') { continue }
            $stream = [IO.File]::Open($file, 'Open', 'Read', 'ReadWrite,Delete')
            try { $text = (New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)).ReadToEnd() } finally { $stream.Dispose() }
            Read-Settings $text
            Read-Links $text
            $plain = ConvertFrom-Loose $text
            if ($plain) { Read-Settings $plain; Read-Links $plain }
        }
    }
    foreach ($entry in $found) { $entry }
    @{SecretsRead=$true}
}
# Names of this computer, its user and its networks.
$readIdentity = {
    function Name($Kind, $Value) { if ($Value) { $Kind + "`n" + $Value } }
    foreach ($value in $env:USERNAME, $env:USER) { Name '用户' $value }
    foreach ($folder in $env:USERPROFILE, $env:HOME) { if ($folder) { Name '用户' ([IO.Path]::GetFileName($folder.TrimEnd('\', '/'))) } }
    foreach ($value in $env:COMPUTERNAME, [Environment]::MachineName, $env:USERDOMAIN, $env:USERDNSDOMAIN) { Name '电脑名' $value }
    @{IdentityRead=$true}
    try { foreach ($user in Get-CimInstance Win32_UserAccount -Filter "LocalAccount=True AND Name='$($env:USERNAME -replace "'", "''")'") { Name '用户' $user.FullName } } catch { }
}
$readNetworkNames = {
    function Name($Value) { if ($Value) { "网络名称`n$Value"; "网络名称`n" + ($Value -replace '\s+\d+$', '') } }
    foreach ($key in Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\NetworkList\Profiles') { Name (Get-ItemProperty -LiteralPath $key.PSPath).ProfileName }
    foreach ($network in Get-NetConnectionProfile) { Name $network.Name }
}
#endregion

#region What is collected
$readWindows = {
    $v = Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion'
    Item 'Windows' { "$($v.ProductName) $($v.DisplayVersion)（$($v.EditionID)，内部版本 $(Version "$($v.CurrentBuild).$($v.UBR)")）" }
    Item '处理器架构' { $env:PROCESSOR_ARCHITECTURE; $env:PROCESSOR_ARCHITEW6432 }
    Item 'PowerShell' { "$(Version $PSVersionTable.PSVersion)，$($ExecutionContext.SessionState.LanguageMode)" }
    Item '显示语言' { [Globalization.CultureInfo]::CurrentUICulture.Name }
    Item '管理员身份运行' { YesNo ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) }
    Item '等待重启' {
        $waiting = (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Component Based Servicing\RebootPending') -or (Test-Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\WindowsUpdate\Auto Update\RebootRequired')
        YesNo $waiting; $script:waiting = $waiting
    }
    @{RebootPending=[bool]$script:waiting}
    Item '系统盘剩余空间' {
        $script:free = [Math]::Round((New-Object IO.DriveInfo($env:SystemDrive)).AvailableFreeSpace / 1GB, 1)
        "$script:free GB"
    }
    if ($null -ne $script:free) { @{FreeGB=$script:free} }
}
$readHardware = {
    $computer = Get-CimInstance Win32_ComputerSystem
    @{Hypervisor=[bool]$computer.HypervisorPresent}
    "内存：$([Math]::Round($computer.TotalPhysicalMemory / 1GB)) GB"
    "虚拟机平台已启动：$(YesNo $computer.HypervisorPresent)"
    # Windows reports False here whenever a hypervisor already runs.
    if (!$computer.HypervisorPresent) { Item 'BIOS 已打开虚拟化' { YesNo (Get-CimInstance Win32_Processor | Select-Object -First 1).VirtualizationFirmwareEnabled } }
}
$readFeatures = {
    foreach ($feature in 'VirtualMachinePlatform', 'Microsoft-Windows-Subsystem-Linux') {
        $state = (Get-CimInstance Win32_OptionalFeature -Filter "Name='$feature'").InstallState
        "Windows 功能 ${feature}：$(switch ($state) { 1 { '已打开' } 2 { '没有打开' } default { '未知' } })"
        if ($state) { @{"Feature_$feature"=($state -eq 1)} }
    }
}
$readServices = {
    foreach ($service in 'WSLService', 'LxssManager', 'vmcompute', 'hns', 'mpssvc') {
        $found = Get-Service -Name $service -ErrorAction SilentlyContinue
        if ($found) { "服务 ${service}：$($found.Status)" }
    }
}
$readSecurity = { Item '安全软件' { (Get-CimInstance -Namespace root/SecurityCenter2 -ClassName AntiVirusProduct).displayName | Sort-Object -Unique } }
$readDistribution = {
    $others = 0
    $ours = $null
    foreach ($key in Get-ChildItem 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Lxss' -ErrorAction SilentlyContinue) {
        $entry = Get-ItemProperty -LiteralPath $key.PSPath
        if ($entry.DistributionName -eq $Values.Name) { $ours = $entry } elseif ($entry.DistributionName) {
            $others++
            if ($entry.DistributionName -notmatch '^(Ubuntu|Debian|docker-desktop|kali|openSUSE|Fedora)') { @{OtherNames=@($entry.DistributionName)} }
            if ($entry.DistributionName -like 'docker-desktop*') { $docker = $true }
        }
    }
    @{Registered=[bool]$ours}
    if ($ours) {
        # 1 installed, 3 installing, 4 removing
        $state = switch ($ours.State) { 1 { '已登记' } 3 { '正在安装' } 4 { '正在删除' } default { "状态 $($ours.State)" } }
        @{RegistrationState=[int]$ours.State}
        "Claude-WSL 发行版：$state，WSL $($ours.Version)"
        Item '虚拟磁盘' {
            $disk = Get-Item -LiteralPath (Join-Path ($ours.BasePath -replace '^\\\\\?\\', '') 'ext4.vhdx')
            "$([Math]::Round($disk.Length / 1GB, 2)) GB，最后写入 $($disk.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))"
        }
    } else {
        'Claude-WSL 发行版：没有登记'
        $folder = Join-Path $env:LOCALAPPDATA 'Claude-WSL-Distro'
        $left = @(Get-ChildItem -LiteralPath $folder -Force -ErrorAction SilentlyContinue)
        "安装目录残留文件：$($left.Count) 个"
        if ($left.Count) { @{LeftoverDisk=$true} }
    }
    "其他发行版：$others 个$(if ($docker) { '，包括 Docker Desktop' })"
}
$readWslConfig = {
    $file = Join-Path $env:USERPROFILE '.wslconfig'
    if (!(Test-Path -LiteralPath $file)) { '.wslconfig：没有这个文件，使用默认设置'; return }
    $text = [IO.File]::ReadAllText($file)
    $shown = foreach ($m in [regex]::Matches($text, '(?im)^\s*(networkingMode|firewall|dnsTunneling|dnsProxy|autoProxy|memory|swap|processors|localhostForwarding|guiApplications|nestedVirtualization|vmIdleTimeout|hostAddressLoopback|autoMemoryReclaim|sparseVhd)\s*=\s*"?([\w.-]{1,20})')) { "$($m.Groups[1].Value)=$($m.Groups[2].Value)" }
    foreach ($key in 'kernel', 'kernelCommandLine', 'systemDistro', 'vmSwitch') { if ($text -match "(?im)^\s*$key\s*=") { $shown = @($shown) + "$key 有自定义值" } }
    ".wslconfig：$(if ($shown) { @($shown) -join '，' } else { '没有相关设置' })"
    $mode = [regex]::Match($text, '(?im)^\s*networkingMode\s*=\s*"?(\w+)').Groups[1].Value
    if ($mode) { @{NetworkingMode=$mode} }
}
# The folder that holds the scripts: next to this one, or where the shortcut or the running proxy points.
$findRoot = {
    function Test-Root($Folder) { $Folder -and (Test-Path -LiteralPath (Join-Path $Folder 'outputs/Setup.ps1')) -and (Test-Path -LiteralPath (Join-Path $Folder 'Claude-WSL.cmd')) }
    function Get-Full($Folder) { (Get-Item -LiteralPath $Folder).FullName.TrimEnd('\', '/') }
    $shortcut = $null
    try {
        $link = Join-Path ([Environment]::GetFolderPath('Desktop')) 'Claude-WSL.lnk'
        if (Test-Path -LiteralPath $link) { $shortcut = Split-Path -Parent (New-Object -ComObject WScript.Shell).CreateShortcut($link).TargetPath }
    } catch { }
    $running = $null
    try { $running = Get-Process -Name mihomo -ErrorAction SilentlyContinue | ForEach-Object { $_.Path } | Where-Object { $_ -match '[\\/]runtime[\\/]proxy[\\/]' } | Select-Object -First 1 | ForEach-Object { $_ -replace '[\\/]runtime[\\/]proxy[\\/][^\\/]+$', '' } } catch { }
    $candidates = @($Values.Given)
    if (!$Values.Given) {
        # An extracted archive is often a folder inside a folder of the same name.
        function Get-Below($Folder) { try { Get-ChildItem -LiteralPath $Folder -Directory -Filter 'claude-wsl*' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | ForEach-Object { $_.FullName; Join-Path $_.FullName $_.Name; Join-Path $_.FullName 'claude-wsl-main' } } catch { } }
        foreach ($folder in $Values.Near) { if ($folder) { $folder = [IO.Path]::GetFullPath($folder); $candidates += $folder, [IO.Path]::GetDirectoryName($folder.TrimEnd('\', '/')); $candidates += @(Get-Below $folder) } }
        $candidates += $running, $shortcut
        if (!($candidates | Where-Object { Test-Root $_ })) {
            foreach ($folder in 'Desktop', 'MyDocuments', 'UserProfile') { $candidates += @(Get-Below ([Environment]::GetFolderPath($folder))) }
            if ($env:USERPROFILE) { $candidates += @(Get-Below (Join-Path $env:USERPROFILE 'Downloads')) }
            try { foreach ($drive in [IO.DriveInfo]::GetDrives()) { if ("$($drive.DriveType)" -eq 'Fixed') { $candidates += @(Get-Below $drive.Name) } } } catch { }
            # The firewall rule names the program of the last installation.
            try { $candidates += (Get-NetFirewallRule -Name 'Claude-WSL-Proxy' -ErrorAction Stop | Get-NetFirewallApplicationFilter).Program -replace '[\\/]runtime[\\/]proxy[\\/][^\\/]+$', '' } catch { }
        }
    }
    foreach ($folder in $candidates) { if (Test-Root $folder) { $root = Get-Full $folder; break } }
    if ($root) {
        @{Root=$root}
        if ((Test-Root $shortcut) -and (Get-Full $shortcut) -ne $root) { @{OtherCopy=(Get-Full $shortcut)} }
        elseif ((Test-Root $running) -and (Get-Full $running) -ne $root) { @{OtherCopy=(Get-Full $running)} }
    }
}
$readProject = {
    $root = $Values.Root
    "位置：$($root.Substring(0, [Math]::Min(2, $root.Length)))，路径 $($root.Length) 个字符，含空格：$(YesNo $root.Contains(' '))，含中文等字符：$(YesNo ($root -match '[^\x00-\x7F]'))，在 OneDrive 中：$(YesNo ($root -match 'OneDrive'))，在临时目录中：$(YesNo ($root -match '[\\/]Temp[\\/]'))"
    # Written by GitHub into its archives. A clone has a placeholder instead.
    Item '版本' {
        $file = Join-Path $root 'version.txt'
        $text = if (Test-Path -LiteralPath $file) { [IO.File]::ReadAllText($file).Trim() }
        if ($text -match '^([0-9a-f]{7})[0-9a-f]{33} (\d{4}-\d\d-\d\d)') { "$($Matches[2])，$($Matches[1])" } elseif ($text) { 'Git 克隆' } else { '没有版本记录' }
    }
    # Compared with the repository, these show which version is in use. A checkout may use CRLF.
    $prints = foreach ($path in 'Claude-WSL.cmd', 'outputs/Setup.ps1', 'outputs/Start-Claude-WSL.ps1', 'outputs/Window.ps1', 'outputs/Window.cs', 'panel/server.cjs', 'panel/system.cjs', 'panel/config.cjs', 'runtime/prepare-proxy.cjs', 'runtime/subscription.cjs', 'work/linux/claude-egress-guard', 'work/linux/bootstrap.sh') {
        $file = Join-Path $root $path
        if (!(Test-Path -LiteralPath $file)) { "$path 缺少"; continue }
        $bytes = [Text.Encoding]::GetEncoding(28591).GetBytes([Text.Encoding]::GetEncoding(28591).GetString([IO.File]::ReadAllBytes($file)).Replace("`r`n", "`n"))
        $hash = [Security.Cryptography.SHA256]::Create().ComputeHash($bytes)
        "$path $(([BitConverter]::ToString($hash, 0, 4)).Replace('-', '').ToLowerInvariant())"
    }
    '文件指纹：'
    $prints | ForEach-Object { "  $_" }
}
$readFiles = {
    function Describe($Label, $Path) {
        $item = Get-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
        if (!$item) { "${Label}：没有"; return }
        "${Label}：有，$(if ($item.Length -ge 1MB) { "$([Math]::Round($item.Length / 1MB, 1)) MB" } else { "$($item.Length) 字节" })，$($item.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))"
    }
    function Read-Json($Path) { try { [IO.File]::ReadAllText($Path) | ConvertFrom-Json } catch { $null } }
    $runtime = Join-Path $Values.Root 'runtime'
    $proxy = Join-Path $runtime 'proxy'
    foreach ($file in 'mihomo.exe', 'exit.json', 'subscription.json', 'upstreams.json', 'node.json', 'alternate-exit.json', 'approved-exit.pin', 'config.yaml', 'binding.json', 'applied-config.json') {
        $path = Join-Path $proxy $file
        if ($file -notin 'node.json', 'alternate-exit.json' -or (Test-Path -LiteralPath $path)) { Describe $file $path }
        @{"File_$file"=(Test-Path -LiteralPath $path)}
    }
    "订阅缓存：$(@(Get-ChildItem -LiteralPath $proxy -Filter 'subscription-*.yaml' -ErrorAction SilentlyContinue).Count) 个"
    Describe '安装完成后写下的组件记录' (Join-Path $runtime 'components.json')
    # Setup.ps1 writes {"unfinished":[...]} first and the list of installed components at the end.
    $record = Read-Json (Join-Path $runtime 'components.json')
    @{HostComponents=([bool]$record -and !$record.unfinished)}
    if ($record.unfinished) { "其中的组件：还没有装完，选的是 $($record.unfinished -join '，')" } else { Item '其中的组件' { $record } }
    $exit = Read-Json (Join-Path $proxy 'exit.json')
    if ($exit) {
        "固定出口：$($exit.type)，$(if ($exit.type -eq 'subscription') { '用订阅里的节点' } else { "服务器 $($exit.server)，端口已填：$(YesNo $exit.port)，用户名已填：$(YesNo $exit.username)，密码已填：$(YesNo $exit.password)" })"
    } elseif (Test-Path -LiteralPath (Join-Path $proxy 'exit.json')) { '固定出口：exit.json 不是有效的 JSON'; @{BadExit=$true} }
    $subscription = Read-Json (Join-Path $proxy 'subscription.json')
    if ($subscription) {
        "中转：订阅，指定了节点：$(YesNo $subscription.node)，节点文件存在：$(YesNo ($subscription.file -and (Test-Path -LiteralPath (Join-Path $proxy $subscription.file))))"
        if ($subscription.updatedAt) { "订阅更新时间：$(([DateTime]'1970-01-01').AddMilliseconds([double]$subscription.updatedAt).ToLocalTime().ToString('yyyy-MM-dd HH:mm'))" }
    }
    $nodes = Read-Json (Join-Path $proxy 'upstreams.json')
    if ($nodes) { "中转：手动填写 $(@($nodes).Count) 个节点，类型 $(@($nodes | ForEach-Object { $_.type } | Sort-Object -Unique) -join '、')" }
    $binding = Read-Json (Join-Path $proxy 'binding.json')
    if ($binding) { "代理上次绑定：网关 $($binding.gateway)，WSL $($binding.sourceIp)，网卡 $(if ($Values.Plain -contains $binding.physicalInterface) { $binding.physicalInterface } else { '<自定义网卡名>' })"; @{Binding=$binding.gateway} }
    $downloads = Join-Path ([IO.Path]::GetTempPath()) 'claude-wsl-setup'
    $files = @(Get-ChildItem -LiteralPath $downloads -File -ErrorAction SilentlyContinue)
    "已下载的安装文件：$($files.Count) 个"
    foreach ($file in $files) { "  $(Version $file.Name) $([Math]::Round($file.Length / 1MB, 1)) MB，$($file.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))" }
    $backups = Join-Path $env:LOCALAPPDATA 'Claude-WSL-Backup'
    $pending = Test-Path -LiteralPath (Join-Path $backups 'pending.json')
    "个人文件备份：$(@(Get-ChildItem -LiteralPath $backups -Filter '*.tar.gz' -ErrorAction SilentlyContinue).Count) 份，等待恢复：$(YesNo $pending)"
    @{PendingRestore=$pending}
}
# The control panel writes this after every job, see panel/system.cjs.
$readJobs = {
    $file = Join-Path $Values.Root 'runtime/panel-jobs.json'
    if (!(Test-Path -LiteralPath $file)) { '没有记录。这个版本的界面不保存出错信息，请把界面上标为“失败”的那一步和红字补在文件末尾。'; return }
    # In Windows PowerShell 5.1 the array arrives as one object.
    $jobs = @([IO.File]::ReadAllText($file, [Text.Encoding]::UTF8) | ConvertFrom-Json | ForEach-Object { $_ })
    foreach ($job in $jobs) {
        "[$($job.at)] $($job.title)：$(if ($job.ok) { '成功' } else { '失败' })"
        foreach ($step in $job.steps) { "  - $($step.name)：$(switch ($step.state) { 'done' { '完成' } 'failed' { '失败' } 'skipped' { '跳过' } default { $step.state } })$(if ($step.detail) { '，' + ($step.detail -replace '\s*\r?\n\s*', ' / ') })" }
        if (!$job.ok) { foreach ($line in $job.log) { "    $line" }; $failed = $job }
    }
    if ($failed -and $failed -eq $jobs[-1]) { @{FailedJob="$($failed.title)，$(@($failed.steps | Where-Object { $_.state -eq 'failed' } | ForEach-Object { $_.name })[0])"} }
}
$readAdapters = {
    function Alias($Value) { if ($Value -match $Values.PlainAliases) { $Value } else { "<自定义网卡名，$($Value.Length) 个字符>" } }
    $adapters = @(Get-NetAdapter -IncludeHidden:$false)
    $physical = @(Get-NetAdapter -Physical | Where-Object { $_.Status -eq 'Up' } | ForEach-Object { $_.Name })
    foreach ($adapter in $adapters) { "网卡 $(Alias $adapter.Name)：$($adapter.Status)，$($adapter.InterfaceDescription)$(if ($adapter.Name -in $physical) { '，物理网卡' })" }
    @{TunAdapter=[bool]($adapters | Where-Object { $_.Status -eq 'Up' -and "$($_.Name) $($_.InterfaceDescription)" -match 'Meta|Clash|Mihomo|sing-?tun|Wintun|TAP-|V2Ray|Xray' })}
    $routes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction SilentlyContinue)
    # The launcher uses the physical adapter with the lowest total metric.
    $best = $null
    foreach ($route in $routes) {
        $metric = $route.RouteMetric + (Get-NetIPInterface -InterfaceIndex $route.InterfaceIndex -AddressFamily IPv4).InterfaceMetric
        "默认路由：$(Alias $route.InterfaceAlias)，下一跳 $($route.NextHop)，跃点 $metric"
        if ($route.InterfaceAlias -in $physical -and (!$best -or $metric -lt $best.Metric)) { $best = @{Alias=$route.InterfaceAlias; Metric=$metric} }
    }
    @{PhysicalRoute=[bool]$best}
    "启动器会选的网卡：$(if ($best) { Alias $best.Alias } else { '没有找到可用的物理网卡默认路由' })"
    foreach ($address in Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue | Where-Object { $_.InterfaceAlias -match 'WSL|Default Switch' }) { "$($address.InterfaceAlias)：$($address.IPAddress)/$($address.PrefixLength)" }
}
$readSystemProxy = {
    $settings = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings'
    $on = [bool]$settings.ProxyEnable
    "系统代理：$(if ($on) { "打开，$($settings.ProxyServer)" } else { '关闭' })"
    "自动配置脚本：$(if ($settings.AutoConfigURL) { '有' } else { '没有' })"
    @{SystemProxy=$on}
    if ($on -and $settings.ProxyServer -match '(?:127\.0\.0\.1|localhost):(\d+)') {
        $port = [int]$Matches[1]
        $client = New-Object Net.Sockets.TcpClient
        try { $alive = $client.ConnectAsync('127.0.0.1', $port).Wait(1500) } catch { $alive = $false } finally { $client.Close() }
        "系统代理端口有程序在用：$(YesNo $alive)"
        @{SystemProxyAlive=[bool]$alive}
    }
    foreach ($variable in 'HTTP_PROXY', 'HTTPS_PROXY', 'ALL_PROXY') {
        $value = [Environment]::GetEnvironmentVariable($variable)
        if ($value) { "环境变量 ${variable}：$value"; @{ProxyVariable=$true} }
    }
}
$readPrograms = {
    $known = 'clash-verge', 'verge-mihomo', 'clash-meta', 'mihomo', 'clash', 'Clash for Windows', 'v2rayN', 'xray', 'sing-box', 'hiddify', 'Shadowsocks', 'nekoray', 'nekobox', 'FlClash', 'Mihomo Party', 'clash-party', 'tailscaled', 'ZeroTier One', 'warp-svc', 'openvpn', 'wireguard', 'Docker Desktop', 'wslservice', 'vmmemWSL', 'vmmem', '360tray', 'HipsDaemon', 'QQPCRTP'
    $running = Get-Process | ForEach-Object { $_.ProcessName } | Sort-Object -Unique | Where-Object { $_ -in $known }
    "正在运行的相关程序：$(if ($running) { @($running) -join '、' } else { '没有' })"
}
$readListener = {
    foreach ($port in 17897, 17890) {
        $listeners = @(Get-NetTCPConnection -State Listen -LocalPort $port -ErrorAction SilentlyContinue)
        $label = if ($port -eq 17897) { '专用代理端口 17897' } else { '界面端口 17890' }
        if (!$listeners) { "${label}：没有程序监听"; if ($port -eq 17897) { @{Listener='none'} }; continue }
        foreach ($listener in $listeners) {
            $process = Get-Process -Id $listener.OwningProcess -ErrorAction SilentlyContinue
            $ours = $Values.Exe -and $process.Path -eq $Values.Exe
            "${label}：$($listener.LocalAddress)，程序 $($process.ProcessName)，已运行 $(try { [int]([DateTime]::Now - $process.StartTime).TotalMinutes } catch { '?' }) 分钟$(if ($port -eq 17897) { "，是本项目的代理：$(YesNo $ours)" })"
            if ($port -eq 17897) { @{Listener=$(if ($ours) { 'ours' } else { 'foreign' }); ListenerAddress=$listener.LocalAddress} }
        }
    }
}
$readFirewall = {
    foreach ($network in Get-NetFirewallProfile) { "防火墙 $($network.Name)：$(if ("$($network.Enabled)" -eq 'True') { '打开' } else { '关闭' })，默认入站 $($network.DefaultInboundAction)" }
    $rule = Get-NetFirewallRule -Name 'Claude-WSL-Proxy' -ErrorAction SilentlyContinue
    if (!$rule) { '规则 Claude-WSL-Proxy：没有'; @{Firewall='missing'} } else {
        $program = ($rule | Get-NetFirewallApplicationFilter).Program
        $same = $Values.Exe -and $program -eq $Values.Exe
        "规则 Claude-WSL-Proxy：$($rule.Action)，启用 $($rule.Enabled)，指向当前文件夹：$(YesNo $same)"
        @{Firewall=$(if ("$($rule.Enabled)" -ne 'True') { 'disabled' } elseif (!$same -and $Values.Exe) { 'elsewhere' } else { 'ok' })}
    }
    if ($Values.Exe) {
        $blocks = @(Get-NetFirewallApplicationFilter -Program $Values.Exe -ErrorAction SilentlyContinue | Get-NetFirewallRule | Where-Object { "$($_.Action)" -eq 'Block' -and "$($_.Direction)" -eq 'Inbound' -and "$($_.Enabled)" -eq 'True' })
        "阻止专用代理的规则：$($blocks.Count) 条"
        @{FirewallBlocks=$blocks.Count}
    }
}
$readNames = {
    foreach ($site in $Values.Sites) {
        try {
            $address = @([Net.Dns]::GetHostAddresses($site) | Where-Object { $_.AddressFamily -eq 'InterNetwork' } | ForEach-Object { $_.ToString() })[0]
            $kind = if (!$address) { '没有 IPv4 地址' } elseif ($address -match '^198\.1[89]\.') { 'Clash 等软件的虚拟地址' } elseif ($address -match '^(0|10|127|192\.168|172\.(1[6-9]|2\d|3[01]))\.') { '本机或内网地址，不正常'; @{BadDns=$true} } else { '正常' }
            foreach ($part in $kind) { if ($part -is [hashtable]) { $part } else { "解析 ${site}：$part" } }
        } catch { "解析 ${site}：失败"; @{BadDns=$true} }
    }
}
$readWebWithProxy = {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $good = 0
    foreach ($url in $Values.Urls) {
        $site = ([Uri]$url).Host
        $watch = [Diagnostics.Stopwatch]::StartNew()
        try {
            $request = [Net.WebRequest]::Create($url)
            $request.Method = 'HEAD'; $request.Timeout = 9000; $request.UserAgent = 'claude-wsl-setup'
            $response = $request.GetResponse()
            $code = [int]$response.StatusCode
            $response.Close()
        } catch {
            $problem = $_.Exception
            while ($problem.InnerException -and $problem -isnot [Net.WebException]) { $problem = $problem.InnerException }
            $code = if ($problem.Response) { [int]$problem.Response.StatusCode } elseif ($problem.Status) { "$($problem.Status)" } else { $problem.GetType().Name }
        }
        if ($code -is [int]) { $good++ }
        if ($site -eq 'api.github.com' -and $code -in 403, 429) { @{GitHubRefuses=$code} }
        "按系统代理设置连接 ${site}：$(if ($code -is [int]) { "通，HTTP $code" } else { "不通，$code" })，$([Math]::Round($watch.Elapsed.TotalSeconds, 1)) 秒"
        @{WebWithProxy=$good}
    }
}
$readTails = {
    foreach ($file in 'stderr.log', 'stdout.log') {
        $path = Join-Path $Values.Folder $file
        if (!(Test-Path -LiteralPath $path)) { "${file}：没有"; continue }
        $stream = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite,Delete')
        try {
            $start = [Math]::Max(0, $stream.Length - 65536)
            $null = $stream.Seek($start, 'Begin')
            $lines = @((New-Object IO.StreamReader($stream, [Text.Encoding]::UTF8)).ReadToEnd() -split '\r?\n')
        } finally { $stream.Dispose() }
        # The first line is incomplete when the beginning was skipped, and half a secret cannot be recognized.
        if ($start) { $lines = $lines | Select-Object -Skip 1 }
        $lines = @($lines | Where-Object { $_.Trim() } | Select-Object -Last 40)
        "$file 最后 $($lines.Count) 行（写于 $((Get-Item -LiteralPath $path).LastWriteTime.ToString('yyyy-MM-dd HH:mm'))）："
        $lines | ForEach-Object { "  $_" }
    }
}

# Runs as root inside the distribution and only reads. The first line absorbs a byte order mark.
$guestScript = @'
:
main() {
export LC_ALL=C PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
say() { printf '%s=%s\n' "$1" "$2"; }
has() { local key=$1; shift; if "$@" >/dev/null 2>&1; then say "$key" yes; else say "$key" no; fi; }
limit() { timeout -k 1 "$@"; }
echo @@fields
say epoch "$(date +%s)"
say os "$(. /etc/os-release 2>/dev/null; printf %s "$PRETTY_NAME")"
say kernel "$(uname -r)"
say uptime "$(cut -d. -f1 /proc/uptime)"
say disk_free_mb "$(df -Pm / | awk 'NR==2 {print $4}')"
say memory_free_mb "$(awk '/MemAvailable/ {print int($2/1024)}' /proc/meminfo)"
has stage test -d /var/lib/claude-workstation-rebuild/source/work/linux
has python test -x /usr/bin/python3
has nft_program test -x /usr/sbin/nft
has socat test -x /usr/bin/socat
has dnscrypt test -x /usr/sbin/dnscrypt-proxy
say marker "$(head -c 40 /var/lib/claude-workstation-rebuild/guest-mode 2>/dev/null)"
say components "$(head -c 300 /var/lib/claude-workstation-rebuild/components.json 2>/dev/null | tr -d '\n')"
uid1000=$(getent passwd 1000 | cut -d: -f1)
case $uid1000 in '') say uid1000 none;; claude) say uid1000 claude;; *) say uid1000 other;; esac
has user_egress getent passwd claude-egress
has guard test -x /usr/local/sbin/claude-egress-guard
has manager test -x /usr/local/sbin/claude-workspace
say pin "$(head -c 60 /etc/claude-workspace/expected-egress-ip 2>/dev/null)"
has installed_list test -f /var/lib/claude-workstation-rebuild/installed.json
has boot_config grep -q claude-egress-guard /etc/wsl.conf
has claude_code test -e /home/claude/.local/bin/claude
say claude_version "$(basename "$(readlink /home/claude/.local/bin/claude 2>/dev/null)" 2>/dev/null)"
has claude_desktop test -e /usr/bin/claude-desktop
has firefox test -e /opt/firefox/firefox
say dpkg_problems "$(limit 10 dpkg --audit 2>/dev/null | grep -c '^ ')"
say gateway "$(ip -4 route show default 2>/dev/null | awk '{print $3; exit}')"
say address "$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $2 " " $4; exit}')"
has nft_table limit 5 nft list table inet claude_egress
has netns test -e /run/netns/claude-work
for name in host-relay local-proxy dnscrypt; do
    pid=$(cat "/run/claude-workspace/$name.pid" 2>/dev/null)
    if [[ "$pid" =~ ^[0-9]+$ && -d "/proc/$pid" ]]; then say "process_$name" yes; else say "process_$name" no; fi
done
echo @@guard
if [[ -x /usr/local/sbin/claude-egress-guard && -d /run/claude-egress-guard ]]; then
    limit 10 /usr/local/sbin/claude-egress-guard status 2>&1 | tail -n 1
fi
echo @@counts
if [[ -x /usr/bin/python3 && -r /run/claude-egress-guard/monitor.log ]]; then
limit 10 /usr/bin/python3 -I - <<'PY'
import collections, json
rounds = single = recovered = 0
errors = collections.Counter()
for line in open('/run/claude-egress-guard/monitor.log', errors='replace'):
    try:
        entry = json.loads(line)
    except ValueError:
        continue
    if not isinstance(entry, dict):
        continue
    if entry.get('event') == 'egress_auto_recovered':
        recovered += 1
    if entry.get('event') != 'egress_check_failed':
        continue
    times = entry.get('repeated', 1)  # The monitor counts repeats instead of writing them all.
    rounds += times
    bad = [p for p in entry.get('probes', []) if not p.get('ok')]
    if len(bad) == 1 and not bad[0].get('ip'):
        single += times
    for p in bad:
        errors[(p.get('endpoint', '?'), p.get('error', '?'))] += times
print(f'rounds={rounds}\nsingle={single}\nrecovered={recovered}')
for (site, error), count in errors.most_common(12):
    print(f'error={site} {error} {count}')
PY
fi
echo @@apt
tail -n 400 /var/log/apt/term.log 2>/dev/null | grep -aE '^(E:|W:|Err|dpkg:|Error)|[Ff]ailed' | tail -n 12
for name in egress-guard/monitor workspace/host-relay workspace/local-proxy workspace/dns; do
    echo "@@log ${name#*/}"
    tail -n 25 "/run/claude-$name.log" 2>/dev/null
done
echo @@end
}
main </dev/null
'@
#endregion

function Format-Guest([string]$Text) {
    $sections = @{}
    $current = $null
    foreach ($line in $Text -split '\r?\n') {
        if ($line -match '^@@(.+)$') { $current = $Matches[1]; $sections[$current] = New-Object Collections.Generic.List[string] }
        elseif ($current) { $sections[$current].Add($line) }
    }
    $f = @{}
    foreach ($line in $sections['fields']) { if ($line -match '^(\w[\w-]*)=(.*)$') { $f[$Matches[1]] = $Matches[2].Trim() } }
    $facts['Guest'] = $f
    $yes = { param($key) switch ($f[$key]) { 'yes' { '有' } 'no' { '没有' } default { '没读到' } } }
    $lines = New-Object Collections.Generic.List[string]
    if (!$sections.ContainsKey('end')) { $lines.Add('下面的内容不完整：发行版没有在时限内答完。') }
    $lines.Add("系统：$(([string]$f.os).Replace('.', $dot))，内核 $(([string]$f.kernel).Replace('.', $dot))，已运行 $($f.uptime) 秒")
    $lines.Add("剩余空间 $($f.disk_free_mb) MB，可用内存 $($f.memory_free_mb) MB")
    if ($f.epoch -match '^\d+$') {
        $drift = [int]([double]$f.epoch - ([DateTime]::UtcNow - [DateTime]'1970-01-01').TotalSeconds)
        $facts['ClockDrift'] = $drift
        $lines.Add("和 Windows 的时间差：$drift 秒")
    }
    $lines.Add('安装步骤，按先后顺序：')
    $lines.Add("  1. 复制安装文件：$(& $yes 'stage')")
    $lines.Add("  2. 安装软件包：python3 $(& $yes 'python')，nft $(& $yes 'nft_program')，socat $(& $yes 'socat')，dnscrypt-proxy $(& $yes 'dnscrypt')，没装完的包 $($f.dpkg_problems) 个")
    $lines.Add("  3. 开始部署：$(if ($f.marker) { $f.marker } else { '没有' })")
    $lines.Add("  4. 建立账户：claude $(switch ($f.uid1000) { 'claude' { '有' } 'none' { '没有' } 'other' { '没有，UID 1000 被别的账户占用' } default { '没读到' } })，claude-egress $(& $yes 'user_egress')")
    $lines.Add("  5. 记录组件：$(if ($f.components) { $f.components } else { '没有' })")
    $lines.Add("  6. 写入出口 IP：$(if ($f.pin) { $f.pin } else { '没有' })")
    $lines.Add("  7. 写入守卫：$(& $yes 'guard')，启动程序 $(& $yes 'manager')")
    $lines.Add("  8. 部署完成记录：$(& $yes 'installed_list')，开机设置 $(& $yes 'boot_config')")
    $lines.Add("  9. 安装应用：Claude Code $(("$(& $yes 'claude_code') $($f.claude_version)").Trim().Replace('.', $dot))，Claude Desktop $(& $yes 'claude_desktop')，Firefox $(& $yes 'firefox')")
    $lines.Add("网络：网关 $($f.gateway)，本机 $($f.address)")
    $lines.Add("守卫规则已加载：$(& $yes 'nft_table')，隔离网络 $(& $yes 'netns')，转发 $(& $yes 'process_host-relay')，本地代理 $(& $yes 'process_local-proxy')，DNS $(& $yes 'process_dnscrypt')")

    $guard = New-Object Collections.Generic.List[string]
    $answer = @($sections['guard']) -join "`n"
    $status = try { $answer | ConvertFrom-Json } catch { $null }
    if ($status) {
        $facts['GuardOpen'] = [bool]$status.open
        $facts['GuardReason'] = [string]$status.reason
        $reasons = @{verified='核验通过'; manual_close='手动断网'; egress_check_failed='核验没有通过'; boot_or_policy_change='刚启动，还没有核验'; exit_changed='固定 IP 刚更换'; check_unanswered='一次检测没有响应'
            recovery_checks_pending='正在复核'; manual_resume_required='等待手动恢复'; monitor_error='守卫出错'; route_missing='WSL 没有默认路由'; preflight_error='启动检测出错'; invalid_proxy_configuration='代理没有启动成功'}
        if ($reasons[[string]$status.reason]) { $facts['GuardReason'] = $reasons[[string]$status.reason] }
        $guard.Add("出口：$(if ($status.open) { '放行' } else { '断开' })，原因 $($facts['GuardReason'])（$($status.reason)），监视进程在运行：$(if ($status.monitor_alive) { '是' } else { '否' })，内核放行记录：$(if ([string]$status.kernel_lease -match 'elements\s*=') { '有' } else { '没有' })")
        $guard.Add("预期出口 IP：$($status.expected_ip)，网关 $($status.gateway)")
        if ($status.checked_at -and $status.probes) { $guard.Add("上次检测：$([int]([double]$f.epoch - [double]$status.checked_at)) 秒前") }
        foreach ($probe in @($status.probes) + @($status.last_failure.probes | ForEach-Object { if ($_) { $_ | Add-Member -NotePropertyName earlier -NotePropertyValue $true -PassThru -Force } })) {
            if (!$probe) { continue }
            $seen = if (!$probe.ip) { '没有返回地址' } elseif ([string]$probe.ip -match '^\d{1,3}(\.\d{1,3}){3}$') { "看到 $($probe.ip)"; if (!$probe.earlier -and !$probe.ok) { $facts['WrongExit'] = $true } } else { '返回的不是 IP 地址' }
            $guard.Add("$(if ($probe.earlier) { '最近一次失败' } else { '这次检测' }) $($probe.endpoint)：$(if ($probe.ok) { '通过' } else { "没通过，$($probe.error)" })，$seen$(if ($null -ne $probe.curl_exit) { "，curl 退出码 $($probe.curl_exit)" })")
            if (!$probe.earlier -and !$probe.ok -and $probe.error) { $facts['ProbeError'] = @($facts['ProbeError']) + [string]$probe.error }
        }
    } elseif ($answer) { $guard.Add("守卫没有给出状态：$answer") } else { $guard.Add('守卫没有运行过。') }
    foreach ($line in $sections['counts']) {
        if ($line -match '^rounds=(\d+)$') { $guard.Add("启动以来失败的检测：$($Matches[1]) 轮") }
        elseif ($line -match '^single=(\d+)$') { $guard.Add("  其中只有一个站点没响应：$($Matches[1]) 轮"); $facts['SingleSite'] = [int]$Matches[1] }
        elseif ($line -match '^recovered=(\d+)$') { $guard.Add("  自动恢复：$($Matches[1]) 次") }
        elseif ($line -match '^error=(\S+) (\S+) (\d+)$') { $guard.Add("  $($Matches[1]) $($Matches[2])：$($Matches[3]) 次") }
        elseif ($line.Trim()) { $guard.Add("  $line") }
    }
    $logs = New-Object Collections.Generic.List[string]
    $names = [ordered]@{'apt'='软件包安装的报错'; 'log monitor'='守卫日志'; 'log host-relay'='转发日志'; 'log local-proxy'='本地代理日志'; 'log dns'='DNS 日志'}
    foreach ($key in $names.Keys) {
        $body = @(@($sections[$key]) | Where-Object { $_ -and $_.Trim() })
        $logs.Add("$($names[$key])：$(if (!$body) { '没有' })")
        foreach ($line in $body) { $logs.Add("  $line") }
    }
    @{Guest=$lines.ToArray(); Guard=$guard.ToArray(); Logs=$logs.ToArray()}
}

# Only observations that follow directly from the collected facts.
function Get-Findings {
    $g = $facts['Guest']
    if (!$facts['Root']) { '没有找到 Claude-WSL 文件夹，所以缺少代理配置和日志。请把这个文件放进 Claude-WSL 文件夹，再运行一次。' }
    if ($facts['OtherCopy']) { '电脑上有不止一份 Claude-WSL，快捷方式或正在运行的代理用的是另一个文件夹。' }
    if (!$facts['WslProgram']) { '没有安装 WSL。' }
    if ($facts['Feature_VirtualMachinePlatform'] -eq $false -and !$facts['DistroRunning']) { 'Windows 功能“虚拟机平台”没有打开，WSL 2 无法启动。' }
    elseif ($facts['Hypervisor'] -eq $false) { '虚拟机平台没有启动，WSL 2 可能无法运行。请看 BIOS 虚拟化是否打开。' }
    if ($facts['RebootPending']) { 'Windows 在等待重启。' }
    if ($null -ne $facts['FreeGB'] -and $facts['FreeGB'] -lt 10) { "系统盘只剩 $($facts['FreeGB']) GB。" }
    if ($facts['NetworkingMode'] -and $facts['NetworkingMode'] -ne 'nat') { "WSL 网络模式是 $($facts['NetworkingMode'])，这个项目需要 NAT。" }
    if ($facts['WslSilent']) { 'wsl.exe 没有在时限内响应，WSL 本身可能卡住了。' }
    if ($facts['LeftoverDisk']) { '发行版没有登记，但安装目录里还有以前的文件。重新安装会装到旁边的新目录。' }
    if ($facts['RegistrationState'] -and $facts['RegistrationState'] -ne 1) { '发行版没有处于正常的已安装状态。' }
    if ($facts['StartFailed']) { '发行版启动失败，原因见“发行版”一节。' }
    if ($g) {
        if ($g.uid1000 -in 'none', 'other') { 'Linux 账户 claude 还没有建好，说明第一次安装没有走完。' }
        elseif ($g.guard -eq 'no' -or $g.installed_list -eq 'no') { 'Linux 环境没有部署完。' }
        if ($g.guard -eq 'yes' -and !$g.pin) { '守卫没有读到预期出口 IP，网络会一直断开。' }
        if ($g.dpkg_problems -match '^[1-9]') { '有软件包没有装完。' }
        if ($g.claude_code -eq 'no' -and $g.installed_list -eq 'yes') { 'Linux 环境已部署，但 Claude Code 没有装上。' }
    } elseif ($facts['Registered'] -and $facts['HostComponents'] -eq $false) { '发行版已登记，但没有安装完成的记录，第一次安装很可能没有走完。' }
    if ([Math]::Abs([int]$facts['ClockDrift']) -gt 60) { 'WSL 的时间和 Windows 差得太多，加密连接会失败。' }
    if ($facts['FailedJob']) { "界面上最后一次操作失败：$($facts['FailedJob'])。" }
    if ($facts['Root']) {
        if ($facts['File_mihomo.exe'] -eq $false) { '还没有下载代理程序 mihomo。' }
        if ($facts['File_exit.json'] -eq $false) { '还没有保存固定 IP 代理。' }
        if ($facts['BadExit']) { 'exit.json 损坏。' }
    }
    if ($facts['Firewall'] -eq 'missing' -and $facts['File_mihomo.exe']) { '缺少防火墙规则，WSL 可能连不上代理。' }
    if ($facts['Firewall'] -in 'elsewhere', 'disabled') { '防火墙规则已停用，或指向另一个文件夹。' }
    if ($facts['FirewallBlocks'] -gt 0) { 'Windows 防火墙有规则在阻止专用代理。' }
    if ($facts['PhysicalRoute'] -eq $false) { '没有找到物理网卡的默认路由，启动器会报“这台电脑没有连上网络”。' }
    if ($facts['Listener'] -eq 'foreign') { '端口 17897 被别的程序，或另一个文件夹里的代理占用。' }
    if ($facts['Listener'] -eq 'none' -and $facts['DistroRunning'] -and $facts['File_config.yaml']) { '发行版在运行，但专用代理没有运行。' }
    if ($facts['Listener'] -eq 'ours' -and $g.gateway -and $facts['ListenerAddress'] -ne $g.gateway) { '专用代理监听的地址和 WSL 的网关不一致。' }
    if ($facts['SystemProxyAlive'] -eq $false) { '系统代理是打开的，但对应端口没有程序在用。' }
    if ($facts['BadDns']) { '有下载站点的域名解析不正常。' }
    if ($null -ne $facts['WebDirect'] -and $facts['WebDirect'] -lt $facts['WebTotal']) {
        if ($facts['WebWithProxy'] -gt 0 -and $facts['SystemProxy']) { "不经过系统代理时，$($facts['WebTotal']) 个下载站点只通 $($facts['WebDirect']) 个。安装程序会先走系统代理。" }
        else { "$($facts['WebTotal']) 个下载站点只通 $($facts['WebDirect']) 个。" }
    }
    if ($facts['GitHubRefuses']) { "GitHub 拒绝了版本查询（HTTP $($facts['GitHubRefuses'])）。常见原因是同一个 IP 查询次数太多，这时 mihomo 无法下载。" }
    if ($facts['GuardOpen'] -eq $false) { "出口守卫断开了网络，原因 $($facts['GuardReason'])。" }
    $errors = @($facts['ProbeError'] | Where-Object { $_ })
    if ($errors.Count -ge 2 -and !($errors | Where-Object { $_ -notin 'ConnectionRefusedError', 'proxy_unreachable' })) { 'WSL 连不上专用代理。代理没有运行，监听的地址不对，或被防火墙挡住。' }
    if ($errors.Count -ge 2 -and !($errors | Where-Object { $_ -notin 'TimeoutError', 'timeout' })) { '所有检测都超时，可能是 Windows 防火墙挡住了 WSL，也可能是节点或固定 IP 代理不通。' }
    if ($facts['WrongExit']) { '检测站点看到的 IP 和预期不同。' }
    if ($facts['SingleSite'] -gt 0) { "有 $($facts['SingleSite']) 轮检测只是其中一个站点没响应。" }
}

function Invoke-Diagnosis {
    $wsl = Join-Path $system32 'wsl.exe'
    $body = New-Object Collections.Generic.List[object]
    function Add-Section([string]$Title, $Lines, [switch]$FreeText) { $body.Add([pscustomobject]@{Title=$Title; Lines=@($Lines); FreeText=[bool]$FreeText}) }
    Write-Host '正在收集，大约需要一分钟。只读取，不修改任何设置。'

    # What has to be hidden comes first. Without it, no log is copied.
    $redactor = New-Redactor
    $null = Invoke-Probe '项目文件夹' 25 $findRoot @{Given=$Root; Near=@($Near, $scriptFolder, (Get-Location).ProviderPath)}
    $projectRoot = $facts['Root']
    $proxyFolder = if ($projectRoot) { Join-Path (Join-Path $projectRoot 'runtime') 'proxy' }
    $exe = if ($projectRoot) { Join-Path $proxyFolder 'mihomo.exe' }
    $private = @(Invoke-Probe '需要隐藏的内容' 30 $readSecrets @{Folder=$proxyFolder}) + @(Invoke-Probe '用户名和电脑名' 10 $readIdentity) + @(Invoke-Probe '网络名称' 10 $readNetworkNames)
    if ($projectRoot) { Add-Known $redactor '项目文件夹' $projectRoot; Add-Known $redactor '项目文件夹' $projectRoot.Replace('\', '/') }
    if ($facts['OtherCopy']) { Add-Known $redactor '另一个项目文件夹' $facts['OtherCopy'] }
    foreach ($entry in $private) { $kind, $value = $entry -split "`n", 2; if ($value) { Add-Known $redactor $kind $value } }
    $safe = $facts['SecretsRead'] -and $facts['IdentityRead']

    Add-Section 'Windows' (@(Invoke-Probe 'Windows 版本' 10 $readWindows) + @(Invoke-Probe '虚拟化' 15 $readHardware) + @(Invoke-Probe 'Windows 功能' 20 $readFeatures) + @(Invoke-Probe '服务' 10 $readServices) + @(Invoke-Probe '安全软件' 10 $readSecurity))

    Write-Host '  WSL 版本'
    $lines = New-Object Collections.Generic.List[string]
    $running = $false
    $facts['WslProgram'] = Test-Path -LiteralPath $wsl
    if ($facts['WslProgram']) {
        $version = Invoke-Native $wsl @('--version') 15
        $numbers = @($version.Out -split '\r?\n' | ForEach-Object { [regex]::Match($_, '\d+(\.\d+)+(-\d+)?').Value } | Where-Object { $_ })
        if ($version.Code -eq 0 -and $numbers) { $lines.Add("WSL $($numbers[0])，内核 $($numbers[1])，WSLg $($numbers[2])".Replace('.', $dot)) }
        else { $lines.Add("wsl --version：$(Get-Outcome $version 15)。可能是 Windows 自带的旧版 WSL。") }
        $status = Invoke-Native $wsl @('--status') 20
        $lines.Add("wsl --status：$(Get-Outcome $status 20)")
        foreach ($line in ($status.Out + "`n" + $status.Err) -split '\r?\n') { if ($line.Trim()) { $lines.Add("  $($line.Trim())") } }
        $list = Invoke-Native $wsl @('--list', '--running', '--quiet') 20
        $running = @($list.Out -split '\r?\n' | ForEach-Object { $_.Trim() }) -contains $name
        if ($version.TimedOut -or $status.TimedOut -or $list.TimedOut) { $facts['WslSilent'] = $true }
    } else { $lines.Add('没有 wsl.exe') }
    $facts['DistroRunning'] = $running
    $registered = @(Invoke-Probe '发行版' 10 $readDistribution @{Name=$name})
    # Asked early, so that nobody has to wait for the question.
    $canStart = !$running -and $facts['Registered'] -and $facts['RegistrationState'] -eq 1 -and !$facts['WslSilent']
    $agreed = [bool]$Start
    if ($canStart -and !$Start -and !$NoStart -and ![Console]::IsInputRedirected) {
        Write-Host "`nClaude-WSL 现在没有运行，里面的安装记录要启动它才能读到。" -ForegroundColor Cyan
        Write-Host '读完会自动关闭。期间其他 WSL 系统（包括 Docker Desktop）可能短暂断网。'
        $agreed = (Read-Host '要启动吗？输入 y 启动，直接按回车则跳过') -match '^\s*[yY]'
        Write-Host ''
    }
    foreach ($other in $facts['OtherNames']) { Add-Known $redactor '其他发行版' $other }
    Add-Section 'WSL' ($lines.ToArray() + @(Invoke-Probe 'WSL 设置' 5 $readWslConfig)) -FreeText

    $aliases = '^(WLAN|Wi-?Fi|以太网|本地连接|无线网络连接|Ethernet|vEthernet \((WSL.*|Default Switch|nat|默认开关)\)|蓝牙网络连接|Bluetooth Network Connection|Meta|Mihomo|Clash|Tailscale|Loopback.*)( ?\d+)?$'
    $plain = @()
    foreach ($alias in @(Invoke-Probe '网卡名称' 15 { Get-NetAdapter | ForEach-Object { $_.Name } })) { if ($alias -match $aliases) { $plain += $alias } else { Add-Known $redactor '自定义网卡名' $alias } }
    if ($projectRoot) {
        Add-Section '项目文件和安装记录' (@(Invoke-Probe '项目版本' 15 $readProject @{Root=$projectRoot}) + @(Invoke-Probe '安装记录' 15 $readFiles @{Root=$projectRoot; Plain=$plain}))
        Add-Section '界面最近的操作' @(Invoke-Probe '界面最近的操作' 10 $readJobs @{Root=$projectRoot}) -FreeText
    }
    Write-Host '  Node.js'
    $node = @(Get-Command node.exe -CommandType Application -ErrorAction SilentlyContinue | ForEach-Object { $_.Source }) + @(if ($projectRoot) { Join-Path $projectRoot 'runtime/node/node.exe' }) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -First 1
    $tools = @(if ($node) { $answer = Invoke-Native $node @('--version') 10; "Node.js：$($answer.Out.Replace('.', $dot)) $(Get-Outcome $answer 10)" } else { 'Node.js：没有' })
    if ($exe -and (Test-Path -LiteralPath $exe)) {
        $answer = Invoke-Native $exe @('-v') 15
        $tools += "mihomo：$([regex]::Match($answer.Out, 'v?\d+(\.\d+)+').Value.Replace('.', $dot)) $(Get-Outcome $answer 15)"
        if ($answer.Code -ne 0) { $tools += "  $($answer.Err)" }
    }
    Add-Section '程序' ($tools + @(Invoke-Probe '相关程序' 10 $readPrograms)) -FreeText

    Add-Section 'Windows 网络' (@(Invoke-Probe '网卡和路由' 25 $readAdapters @{PlainAliases=$aliases}) + @(Invoke-Probe '系统代理' 10 $readSystemProxy))
    Add-Section '专用代理' (@(Invoke-Probe '代理端口' 15 $readListener @{Exe=$exe}) + @(Invoke-Probe '防火墙' 30 $readFirewall @{Exe=$exe}))

    # The same sites, and the same two ways of reaching them, as the installer.
    Write-Host '  安装时要用的下载站点'
    $urls = 'https://nodejs.org/dist/latest-v22.x/SHASUMS256.txt', 'https://releases.ubuntu.com/noble/SHA256SUMS', 'https://api.github.com/repos/MetaCubeX/mihomo/releases/latest', 'https://github.com/MetaCubeX/mihomo/releases', 'https://release-assets.githubusercontent.com/', 'http://archive.ubuntu.com/ubuntu/dists/noble/InRelease'
    $web = @(Invoke-Probe '域名解析' 15 $readNames @{Sites=@($urls | ForEach-Object { ([Uri]$_).Host })})
    $curl = Join-Path $system32 'curl.exe'
    if (Test-Path -LiteralPath $curl) {
        $sink = if ($env:OS -eq 'Windows_NT') { 'NUL' } else { '/dev/null' }
        $runs = foreach ($url in $urls) { Start-Native $curl @('--silent', '--show-error', '--head', '--output', $sink, '--connect-timeout', '8', '--max-time', '12', '--user-agent', 'claude-wsl-setup', '--write-out', '%{http_code} %{time_total}', $url) }
        $facts['WebTotal'] = $urls.Count
        $facts['WebDirect'] = 0
        for ($i = 0; $i -lt $urls.Count; $i++) {
            $answer = Wait-Native $runs[$i] 14
            $good = $answer.Code -eq 0 -and $answer.Out -match '^[1-5]\d\d '
            if ($good) { $facts['WebDirect']++ }
            if ($good -and $urls[$i] -like '*//api.github.com/*' -and $answer.Out -match '^(403|429) ') { $facts['GitHubRefuses'] = $Matches[1] }
            $web += "不用系统代理连接 $(([Uri]$urls[$i]).Host)：$(if ($good) { "通，HTTP $($answer.Out) 秒" } else { "不通，$(Get-Outcome $answer 14)，$($answer.Err)" })"
        }
    } else { $web += '没有 curl.exe，安装程序无法下载。' }
    $web += @(Invoke-Probe '按系统代理连接' 32 $readWebWithProxy @{Urls=$urls[0..2]})
    Add-Section '下载站点' $web -FreeText

    # Files in the distribution can only be read while it runs.
    $lines = New-Object Collections.Generic.List[string]
    foreach ($line in $registered) { $lines.Add($line) }
    $lines.Add("收集前正在运行：$(if ($running) { '是' } else { '否' })")
    $started = $false
    if ($canStart) {
        if ($agreed) {
            Write-Host '  启动发行版'
            $answer = Invoke-Native $wsl @('-d', $name, '-u', 'root', '--exec', '/bin/true') 60
            $running = $started = $answer.Code -eq 0
            $lines.Add("为了读取而启动：$(Get-Outcome $answer 60)")
            if (!$running) { $facts['StartFailed'] = $true; $lines.Add("  $($answer.Out) $($answer.Err)"); if ($answer.TimedOut) { $started = $true } }
        } else { $lines.Add('没有启动它，所以缺少里面的安装记录和守卫日志。') }
    }
    $guest = $null
    if ($running) {
        Write-Host '  发行版里的安装记录和守卫'
        $answer = Invoke-Native $wsl @('-d', $name, '-u', 'root', '--exec', '/bin/bash', '-s') 60 $guestScript.Replace("`r", '')
        if ($answer.Out -match '@@fields') { $guest = Format-Guest $answer.Out }
        else { $lines.Add("读取失败：$(Get-Outcome $answer 60) $($answer.Err)") }
    }
    if ($started) {
        # Same order as "stop": the guard's rules are shared with other distributions and would survive.
        if ($guest -and $facts['Guest'].guard -eq 'yes') {
            $answer = Invoke-Native $wsl @('-d', $name, '-u', 'root', '--exec', '/usr/local/sbin/claude-egress-guard', 'remove') 20
            if ($answer.Code -ne 0) { $lines.Add("清除守卫规则：$(Get-Outcome $answer 20)。如果其他 WSL 系统不能联网，请运行 wsl --shutdown。") }
        }
        $answer = Invoke-Native $wsl @('--terminate', $name) 20
        $lines.Add("读完后关闭：$(Get-Outcome $answer 20)")
    }
    if ($guest) { foreach ($line in $guest.Guest) { $lines.Add($line) } }
    Add-Section '发行版' $lines.ToArray() -FreeText
    if ($guest) { Add-Section '出口守卫' $guest.Guard -FreeText; Add-Section 'Linux 日志' $guest.Logs -FreeText }
    if ($projectRoot) { Add-Section '代理日志' @(Invoke-Probe '代理日志' 10 $readTails @{Folder=$proxyFolder}) -FreeText }

    $findings = @(Get-Findings)
    $text = New-Object Text.StringBuilder
    $null = $text.AppendLine('值得注意').AppendLine('--------')
    if (!$findings) { $null = $text.AppendLine('没有发现明显的问题。') }
    foreach ($line in $findings) { $null = $text.AppendLine("- $line") }
    foreach ($section in $body) {
        $null = $text.AppendLine().AppendLine($section.Title).AppendLine('--------')
        if ($section.FreeText -and !$safe) { $null = $text.AppendLine('没有写入：无法读出需要隐藏的内容，所以不能保证这一节里没有密码。'); continue }
        foreach ($line in $section.Lines) { $null = $text.AppendLine(($line -replace '[\x00-\x08\x0B-\x1F\x7F]', ' ').TrimEnd()) }
    }
    $clean = (Protect-Text $redactor $text.ToString()).Replace($dot, '.')
    # Long lines are cut only now, because half a secret cannot be recognized.
    $clean = [regex]::Replace($clean, '(?m)^(.{600}).+$', '$1 ……')
    @"
Claude-WSL 诊断报告
生成时间：$([DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss zzz'))

发送之前请先看一遍。密码、订阅链接、节点、公网 IP、用户名、电脑名、Wi-Fi 名和
邮箱已自动替换成 <...>，但自动处理可能有遗漏。看到不想给别人看的内容，直接删掉就行。
同一个编号代表同一个值，例如两处 <公网IP-1> 是同一个地址。
这个文件只保存在你的电脑上，没有上传。

$clean
补充
--------
界面上标为“失败”的是哪一步，红字写了什么（请粘贴在下面，注意去掉密码和链接）：

"@
}

if ($DefineOnly) { return }
$previousEncoding = $null
try { $previousEncoding = [Console]::OutputEncoding; [Console]::OutputEncoding = New-Object Text.UTF8Encoding($false) } catch { }
$code = 0
try {
    $report = Invoke-Diagnosis
    $fileName = 'Claude-WSL-诊断-' + [DateTime]::Now.ToString('yyyyMMdd-HHmmss') + '.txt'
    # Not the desktop: OneDrive often copies that folder to the internet.
    $downloads = try { (New-Object -ComObject Shell.Application).NameSpace('shell:Downloads').Self.Path } catch { if ($env:USERPROFILE) { Join-Path $env:USERPROFILE 'Downloads' } }
    $folders = @($OutputDirectory, $downloads, $env:LOCALAPPDATA, [IO.Path]::GetTempPath()) | Where-Object { $_ }
    $target = $null
    foreach ($folder in $folders) {
        try {
            if (!(Test-Path -LiteralPath $folder)) { continue }
            $file = Join-Path (Get-Item -LiteralPath $folder).FullName $fileName
            # Notepad on older Windows needs the mark and CRLF.
            [IO.File]::WriteAllText($file, ($report -replace '\r?\n', "`r`n"), (New-Object Text.UTF8Encoding($true)))
            $target = $file
            break
        } catch { }
    }
    if (!$target) { throw '没有可以写入的文件夹，报告没有保存。' }
    Write-Host "`n已生成：$target" -ForegroundColor Green
    Write-Host '请先看一遍内容，再把这个文件发出去。'
    if (!$NoOpen) {
        try { Start-Process -FilePath (Join-Path $system32 'notepad.exe') -ArgumentList ('"' + $target + '"') } catch { }
        try { Start-Process -FilePath (Join-Path $env:SystemRoot 'explorer.exe') -ArgumentList ('/select,"' + $target + '"') } catch { }
    }
} catch {
    Write-Host "没有生成报告：$($_.Exception.Message)" -ForegroundColor Red
    $code = 1
}
try { if ($previousEncoding) { [Console]::OutputEncoding = $previousEncoding } } catch { }
# A command that never answered would keep an ordinary exit waiting.
if ($facts['Abandoned']) { [Environment]::Exit($code) }
exit $code
