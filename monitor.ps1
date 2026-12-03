# Functions run inside the watchdog process, or inside the existing logon task for a single connection.
if (-not (Test-Path Function:Test-CampusMonitoringPaused)) { . (Join-Path $PSScriptRoot 'verge.ps1') }
function Wait-MonitorDelay([int]$Seconds) {
    $end = [datetime]::UtcNow.AddSeconds($Seconds)
    do {
        $before = [datetime]::UtcNow
        $ms = [int][Math]::Min(2000,[Math]::Max(1,($end-$before).TotalMilliseconds))
        if ([CampusRecovery.StatusTray]::Wait($ms)) { return $true }
        if ([CampusRecovery.StatusTray]::IsSleepGap($before,[datetime]::UtcNow)) { return $true }
    } while ([datetime]::UtcNow -lt $end)
    return $false
}

function Test-CompleteConnection {
    if (-not (Wait-InternetHttp -Targets $HttpProbeTargets -TimeoutMs $ProbeTimeoutMs -AdapterName $AdapterName)) { return $false }
    if ($script:CampusPreferences.ProxyEnabled) { return (Test-VergeHealth $HttpProbeTargets $ProbeTimeoutMs $Config.clash_config_path) }
    return $true
}

function Test-CampusSessionUsable {
    # A live routed response can protect a working session. Only a bound HTTP
    # response can authorize a proxy launch or finish authentication.
    if (-not $AdapterName) { return $false }
    try {
        $card = Get-CampusProbeInterface $AdapterName
        if (-not $card) { return $false }
        $physical = @(Get-NetAdapter -Physical -ErrorAction Stop | Where-Object Status -eq 'Up' | ForEach-Object ifIndex)
        if ($physical -notcontains $card.InterfaceIndex) { return $false }
        $routes = @(Get-NetRoute -AddressFamily IPv4 -DestinationPrefix '0.0.0.0/0' -ErrorAction Stop |
            Where-Object { $physical -contains $_.InterfaceIndex } | Select-Object -ExpandProperty InterfaceIndex -Unique)
        if ($routes.Count -ne 1 -or $routes[0] -ne $card.InterfaceIndex) { return $false }
        $profiles = @(Get-NetConnectionProfile -InterfaceIndex $card.InterfaceIndex -ErrorAction Stop |
            Where-Object IPv4Connectivity -eq 'Internet')
        if (-not $profiles.Count) { return $false }
        return (Test-InternetHttp -Targets $HttpProbeTargets -TimeoutMs $ProbeTimeoutMs)
    } catch { return $false }
}

function Get-PendingCampusProxyPaths {
    foreach ($path in $NetworkStatePath,$AutoNetworkStatePath) {
        if ($path -and [IO.File]::Exists($path)) { $path }
    }
}

function Restore-PendingCampusProxy {
    $script:pendingVergeUsable=$false
    $script:vergeRetrySeconds=0
    foreach ($path in Get-PendingCampusProxyPaths) {
        if (-not (Restore-AuthNetworkContext $path)) { return $false }
    }
    return $true
}

function Update-CampusPreferences([switch]$Quiet) {
    try {
        $prefs = Get-CampusPreferences -Root $Root -ErrorAction Stop
        if ($null -eq $prefs -or -not $prefs.PSObject.Properties['DefaultAccount'] -or
            $prefs.ProxyEnabled -isnot [bool] -or ($prefs.DefaultAccount -and $prefs.DefaultAccount -notmatch '^[0-9]{6,16}$')) {
            throw 'Invalid settings.'
        }
        if (-not $script:CampusPreferences -or $script:CampusPreferences.ProxyEnabled -ne $prefs.ProxyEnabled) {
            $script:fails = 0
        }
        if ($script:CampusPreferences -and $script:CampusPreferences.DefaultAccount -cne $prefs.DefaultAccount) {
            $script:retryClient = $false; $script:accountPending = $false
        }
        $script:CampusPreferences = $prefs
        return $true
    } catch {
        $script:CampusPreferences = $null
        if (-not $Quiet) { Set-CampusStatus 'account' '暂时无法读取校园网设置，请右键托盘打开设置后重试' }
        return $false
    }
}

function Clear-CampusRememberedAttempt {
    if (-not $Root) { return }
    $file=Join-Path $Root 'remembered-attempt.txt'
    try { if ([IO.File]::Exists($file)) { [IO.File]::Delete($file) } } catch [IO.IOException] {} catch [UnauthorizedAccessException] {}
}

function Try-CampusRememberedForm($Sample,[string]$Account) {
    if ([CampusRecovery.LoginScreen]::InputDesktop -ne $false -or -not $Root) { return $false }
    $file=Join-Path $Root 'remembered-attempt.txt'
    if ([IO.File]::Exists($file) -or -not [CampusRecovery.LoginScreen]::CheckAccount(
        $Sample.Window,$script:LoginGlyph,$script:LoginX,$script:LoginY,$Account,$true)) { return $false }
    # Reserve one try across the logon task and the resident. A failed attempt always falls back to the selected credential.
    try { [IO.File]::Open($file,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::None).Dispose() }
    catch [IO.IOException] { return $false } catch [UnauthorizedAccessException] { return $false }
    Set-CampusStatus 'ready' '已核对天翼记住的默认账号和密码框，正在锁屏后台登录'
    $script:usedRememberedForm=$true
    return $true
}

function Confirm-CampusAccount($Sample) {
    if (Test-CampusMonitoringPaused) { return $false }
    $script:usedRememberedForm=$false
    if (-not $script:CampusPreferences) { return $false }
    $id = [string]$script:CampusPreferences.DefaultAccount
    if ($id) {
        try {
            $saved = Get-CampusCredential -Root $Root -Account $id -ErrorAction Stop
            if ($null -ne $saved) {
                if ($saved -is [pscredential] -and $saved.UserName -ceq $id) {
                    if (Try-CampusRememberedForm $Sample $id) { return $true }
                    if (-not (Test-CampusMonitoringPaused) -and [CampusRecovery.LoginScreen]::FillAccount($Sample.Window,$script:LoginGlyph,$id,$saved.GetNetworkCredential().Password)) { return $true }
                }
                Set-CampusStatus 'account' '正在等待天翼显示可填写的账号和密码框'
                return $false
            }
        } catch {
            Set-CampusStatus 'account' '无法读取所选账号的本机凭据，请右键托盘 → 添加账号后重试'
            return $false
        }
    }
    if ([CampusRecovery.LoginScreen]::CheckAccount($Sample.Window,$script:LoginGlyph,$script:LoginX,$script:LoginY,$id,$true)) { return $true }
    Set-CampusStatus 'account' '请右键托盘 → 添加账号，或在天翼中填好账号和密码后重试'
    return $false
}

function Invoke-SingleConnection([scriptblock]$BeforeLogin,[ref]$OffCampus) {
    # Older logon tasks pass a callback that rewrites the official client's account.
    # Keep the parameter for installed callers. The current tray setting owns account selection.
    if (Test-CampusMonitoringPaused) { return $false }
    $lock = Get-AuthenticationLock -TimeoutMs 90000
    if (-not $lock) { return $false }
    try {
        if (-not (Restore-OwnedAdapter) -or (Test-CampusMonitoringPaused)) { return $false }
        $onCampus = (Get-PhysicalLink) -eq 'Campus'
        if ($null -ne $OffCampus) { $OffCampus.Value = -not $onCampus }
        if (-not $onCampus) { $script:pageRecovery=$null; return $false }
        if (-not (Update-CampusPreferences)) { return $false }
        $online = Test-Internet
        if ($online) { Clear-CampusRememberedAttempt }
        if (-not $online -and (Test-CampusSessionUsable)) { return $false }
        if ($online -and -not (Restore-PendingCampusProxy)) { return [bool]$script:pendingVergeUsable }
        if ($online -and (-not $script:CampusPreferences.ProxyEnabled -or (Test-VergeHealth $HttpProbeTargets $ProbeTimeoutMs $Config.clash_config_path))) {
            $script:pageRecovery=$null; return $true
        }
        if ((Get-PhysicalLink) -ne 'Campus') { $script:pageRecovery=$null; return $false }
        if (-not (Invoke-CampusRecovery -RepairProxy:$online)) { return $false }
        if (@(Get-PendingCampusProxyPaths).Count) { return [bool]$script:pendingVergeUsable }
        $ok = Test-CompleteConnection
        if ($ok) { Clear-CampusRememberedAttempt; Set-CampusStatus 'online' '校园网已联网，外网验证通过' }
        return $ok
    } finally { Release-AuthenticationLock $lock }
}

function Invoke-MonitorPass {
    $script:idlePhase=$null
    $lock = Get-AuthenticationLock
    if (-not $lock) { return 3 }
    try {
        if (-not (Restore-OwnedAdapter)) { return 3 }
        if (Test-CampusMonitoringPaused) {
            $script:fails=0; $script:pageRecovery=$null; $script:retryClient=$false; $script:accountPending=$false
            $script:idlePhase='paused'
            Set-CampusStatus 'paused' '可以在天翼校园中手动换号。完成后请右键托盘，选择“恢复监测”。'
            return 60
        }
        if (-not (Update-CampusPreferences)) { return 5 }
        Invoke-CommandFile
        $link = Get-PhysicalLink
        if ($link -eq 'Waiting') {
            $script:fails = 0; $script:campusWasUsable = $false; $script:retryClient = $false
            Set-CampusStatus 'adapter' ('等待 '+$AdapterName+' 就绪并取得 IPv4 地址')
            $script:idlePhase='waiting'
            return 3
        }
        if ($link -eq 'Away') {
            $script:fails = 0; $script:campusWasUsable = $false; $script:pageRecovery=$null; $script:retryClient = $false; $script:outageAnnounced = $false
            Set-CampusStatus 'away' '当前处于其他网络，等待接入校园网'
            $script:idlePhase='away'
            return $AwayCheckIntervalSec
        }
        $direct = Test-Internet
        if ($direct) { Clear-CampusRememberedAttempt }
        if ($direct -and -not (Restore-PendingCampusProxy)) {
            $script:fails=0; $script:campusWasUsable=$true
            $script:idlePhase='proxy-wait'
            return $CheckIntervalSec
        }
        $proxyFault = $false
        if ($direct -and $script:CampusPreferences.ProxyEnabled) {
            $exe = Get-SelectedVergeExecutable $Config.clash_config_path
            if ($exe) {
                $proxyFault = -not (Test-VergeHealth $HttpProbeTargets $ProbeTimeoutMs $Config.clash_config_path)
            }
        }
        if ($direct -and -not $proxyFault) {
            $script:fails = 0; $script:campusWasUsable = $true
            $script:pageRecovery=$null; $script:retryClient = $false
            if ($script:outageAnnounced) { Send-Toast '校园网已恢复上网'; $script:outageAnnounced = $false }
            Set-CampusStatus 'online' '校园网已联网，正在监测'
            $script:idlePhase='online'
            return $CheckIntervalSec
        }
        if ($script:lastProbeWasProxy -ne [bool]$proxyFault) { $script:fails = 0 }
        $script:lastProbeWasProxy = [bool]$proxyFault
        $script:fails++
        if ($script:fails -lt $FailThreshold) {
            if (-not $script:campusWasUsable) { Set-CampusStatus 'check' '正在确认当前网络状态' }
            return 3
        }
        if (-not $direct -and (Test-CampusSessionUsable)) {
            $script:fails = 0; $script:campusWasUsable = $true
            Set-CampusStatus 'online' '当前网络可以上网，正在核验校园网直连'
            return $CheckIntervalSec
        }
        if ($proxyFault) {
            $script:fails=0; $script:campusWasUsable=$true
            if (Invoke-CampusRecovery -RepairProxy) {
                Set-CampusStatus 'online' '校园网与代理转发已验证'
                $script:idlePhase='online'
            } else {
                Set-CampusStatus 'proxy-wait' ('校园网已联网，'+$script:vergeProbeReason)
                $script:idlePhase='proxy-wait'
            }
            return $CheckIntervalSec
        }
        $script:workingBeforeRecovery = $false
        $recovered = Invoke-CampusRecovery
        if ($script:workingBeforeRecovery) {
            $script:fails = 0; $script:campusWasUsable = $true
            if (-not $recovered) { Set-CampusStatus 'online' '当前网络可以上网，正在核验校园网直连'; return $CheckIntervalSec }
        } elseif (-not $direct) {
            $script:campusWasUsable = $false
            if (-not $recovered -and -not $script:outageAnnounced) { Send-Toast '检测到校园网断网'; $script:outageAnnounced = $true }
        }
        $pending=@(Get-PendingCampusProxyPaths).Count
        if ($recovered -and $pending -and $script:vergeRetrySeconds -gt 0) {
            $script:fails=0; $script:campusWasUsable=$true; $script:idlePhase='proxy-wait'
            return $CheckIntervalSec
        }
        if ($recovered -and -not $pending -and (Test-CompleteConnection)) {
            Clear-CampusRememberedAttempt
            $script:fails = 0; $script:campusWasUsable = $true
            $script:pageRecovery=$null; $script:retryClient = $false
            if ($script:outageAnnounced) { Send-Toast '校园网已恢复上网'; $script:outageAnnounced = $false }
            Set-CampusStatus 'online' '校园网已恢复，外网验证通过'
            $script:idlePhase='online'
            return $CheckIntervalSec
        }
        if (-not $recovered) {
            if ($script:accountPending) { return 5 }
            if ($script:lastLoginRead -eq 'connected') {
                Set-CampusStatus 'check' '天翼显示已连接，正在等待外网验证'
                return $CheckIntervalSec
            }
            if ($script:pageRecovery.AdapterReady) {
                Set-CampusStatus 'loading' '天翼尚未显示可用的登录表单，继续检查刷新按钮'
                return 3
            }
            $msg = if ($script:loginTimedOut) { '尚未识别到可点击的登录按钮，稍后重试' }
                   else { '校园网认证尚未通过，稍后重试' }
            Set-CampusStatus 'error' $msg
        }
        return $CheckIntervalSec
    } finally { Release-AuthenticationLock $lock }
}
