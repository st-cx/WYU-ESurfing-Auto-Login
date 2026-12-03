# Shared by the resident watchdog and the optional CampusNetAuto logon task.
$script:CampusModuleDir = $PSScriptRoot
$script:CampusPausePath = Join-Path $PSScriptRoot 'monitor-paused'

function Test-CampusMonitoringPaused { return [IO.File]::Exists($script:CampusPausePath) }
function Assert-CampusMonitoringActive {
    if (Test-CampusMonitoringPaused) { throw [OperationCanceledException]::new('监测已暂停') }
}

function Initialize-CampusNative {
    if ('CampusRecovery.LanProxy' -as [type]) { return }
    $resident=Join-Path $script:CampusModuleDir 'CampusNetMonitor.exe'
    if ($PSVersionTable.PSEdition -eq 'Desktop' -and [IO.File]::Exists($resident)) {
        # Load bytes so an open settings or diagnostics window cannot lock the updater's executable.
        Add-Type -AssemblyName System.Drawing -ErrorAction Stop
        [void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes($resident))
        if ('CampusRecovery.StatusTray' -as [type]) { return }
    }
    $sources = @('LanProxy.cs','LoginScreen.cs','StatusTray.cs') | ForEach-Object {
        Join-Path $script:CampusModuleDir ('ui\' + $_)
    }
    $refs = @('System.dll','System.Drawing.dll','System.Windows.Forms.dll')
    if ($PSVersionTable.PSEdition -eq 'Core') {
        $refs = @((Get-ChildItem -Path (Join-Path $PSHOME 'ref\*.dll')).FullName)
        foreach ($name in @('System.Drawing.Common','System.Windows.Forms','System.Windows.Forms.Primitives',
                'Microsoft.Win32.SystemEvents','System.Private.Windows.Core','System.Windows.Extensions')) {
            $lib = Join-Path $PSHOME ($name+'.dll')
            if ([IO.File]::Exists($lib)) { $refs += $lib }
        }
    }
    Add-Type -Path $sources -ReferencedAssemblies $refs -ErrorAction Stop
}

function Write-CampusFile([string]$Path, [string]$Body) {
    $tmp = $Path + '.' + [guid]::NewGuid().ToString('N') + '.tmp'
    try {
        [IO.File]::WriteAllText($tmp, $Body, [Text.UTF8Encoding]::new($false))
        Initialize-CampusNative
        [CampusRecovery.FileCommit]::Replace($tmp,$Path)
    } finally { if ([IO.File]::Exists($tmp)) { [IO.File]::Delete($tmp) } }
}

function Set-CampusStatus([string]$Phase, [string]$Message) {
    if ($Phase -ne 'paused' -and (Test-CampusMonitoringPaused)) { return }
    $body = $Phase + [Environment]::NewLine + $Message
    $file = Join-Path $script:CampusModuleDir 'status.txt'
    try {
        if ([IO.File]::Exists($file) -and [IO.File]::ReadAllText($file) -ceq $body) { return }
        Write-CampusFile $file $body
        Write-NetworkLog $Message
    } catch { Write-Verbose '状态显示稍后刷新。' }
}

function Get-VergeExecutable {
    if ($script:VergeExecutable -and [IO.File]::Exists($script:VergeExecutable)) { return $script:VergeExecutable }
    $prefs = Join-Path $env:APPDATA 'io.github.clash-verge-rev.clash-verge-rev\verge.yaml'
    if (-not [IO.File]::Exists($prefs)) { return }
    $running = Get-Process -Name 'clash-verge' -ErrorAction SilentlyContinue |
        Where-Object SessionId -eq ([Diagnostics.Process]::GetCurrentProcess().SessionId) | Select-Object -First 1
    $candidates = @()
    if ($running) { Initialize-CampusNative; $candidates += [CampusRecovery.ProcessImage]::Read($running.Id) }
    foreach ($key in @('HKCU:\Software','HKLM:\Software','HKLM:\Software\WOW6432Node')) {
        $item = Get-ItemProperty -LiteralPath ($key+'\Microsoft\Windows\CurrentVersion\Uninstall\Clash Verge') -ErrorAction SilentlyContinue
        if ($item.InstallLocation) { $candidates += [IO.Path]::Combine($item.InstallLocation.Trim('"'),'clash-verge.exe') }
        if ($item.DisplayIcon) { $candidates += (($item.DisplayIcon -replace ',[-0-9]+$','').Trim('"')) }
    }
    foreach ($dir in @($env:ProgramFiles, (Join-Path $env:LOCALAPPDATA 'Programs'))) {
        if ($dir) { $candidates += Join-Path $dir 'Clash Verge\clash-verge.exe' }
    }
    foreach ($p in $candidates) {
        if ($p -and [IO.File]::Exists($p) -and [IO.Path]::GetFileName($p) -ieq 'clash-verge.exe') {
            $script:VergeExecutable = [IO.Path]::GetFullPath($p)
            return $script:VergeExecutable
        }
    }
}

function Read-VergePreferences {
    $base = Join-Path $env:APPDATA 'io.github.clash-verge-rev.clash-verge-rev'
    $yaml = [IO.File]::ReadAllText((Join-Path $base 'verge.yaml'))
    $port = [regex]::Match($yaml,'(?m)^verge_mixed_port:\s*(\d+)\b')
    [pscustomobject]@{
        proxy = $yaml -match '(?m)^enable_system_proxy:[ \t]*true\b'
        tun = $yaml -match '(?m)^enable_tun_mode:[ \t]*true\b'
        pac = $yaml -match '(?m)^proxy_auto_config:[ \t]*true\b'
        port = if ($port.Success) { [int]$port.Groups[1].Value } else { 7897 }
        runtime = Join-Path $base 'clash-verge.yaml'
    }
}

function Get-SelectedVergeExecutable([string]$ClashConfigPath) {
    if ($ClashConfigPath) {
        $runtime = Join-Path $env:APPDATA 'io.github.clash-verge-rev.clash-verge-rev\clash-verge.yaml'
        if ([IO.Path]::GetFullPath($ClashConfigPath) -ine [IO.Path]::GetFullPath($runtime)) { return }
    }
    return (Get-VergeExecutable)
}

function Get-VergeGui([string]$Exe) {
    if (-not $Exe) { return }
    Initialize-CampusNative
    Get-Process -Name 'clash-verge' -ErrorAction SilentlyContinue | Where-Object {
        $_.SessionId -eq [Diagnostics.Process]::GetCurrentProcess().SessionId -and
            [CampusRecovery.ProcessImage]::Read($_.Id) -ieq $Exe
    }
}

function Test-VergePort([int]$Port) {
    $tcp = [Net.Sockets.TcpClient]::new()
    try { return $tcp.ConnectAsync([Net.IPAddress]::Loopback,$Port).Wait(750) -and $tcp.Connected }
    catch { return $false } finally { $tcp.Dispose() }
}

function Get-VergeRuntime($Prefs) {
    $core=$null
    $controller=Get-LocalClashController $Prefs.runtime -ObservedConfig ([ref]$core)
    if ($controller -and -not $core) { try { $core=Invoke-ClashApi $controller } catch {} }
    $port=[int]$core.'mixed-port'
    if ($port -lt 1 -or $port -gt 65535) {
        $port=0
        try {
            foreach ($line in [IO.File]::ReadLines($Prefs.runtime)) {
                if ($line -match '^mixed-port:[ \t]*(\d{1,5})\b') { $port=[int]$Matches[1]; break }
            }
        } catch [IO.IOException] {} catch [UnauthorizedAccessException] {}
        if ($port -lt 1 -or $port -gt 65535) { $port=[int]$Prefs.port }
    }
    return [pscustomobject]@{Port=$port; Core=$core; Controller=$controller}
}

function Test-VergeForwarding([int]$Port,[object[]]$Targets,[int]$TimeoutMs) {
    if ($Port -lt 1 -or $Port -gt 65535) { return $false }
    return (Test-InternetHttp -Targets $Targets -TimeoutMs $TimeoutMs -Proxy ([Net.WebProxy]::new('http://127.0.0.1:'+$Port)))
}

function Read-LanSettings { Initialize-CampusNative; return [CampusRecovery.LanProxy]::Read() }
function Disable-LanProxy { [CampusRecovery.LanProxy]::Direct() }
function Set-LanSettings($Value) {
    $options = New-Object CampusRecovery.LanSettings
    foreach ($key in @('Flags','Server','Bypass','Pac')) { $options.$key = $Value.$key }
    [CampusRecovery.LanProxy]::Restore($options)
}
function Convert-LanSnapshot([string]$Value,[switch]$Open) {
    Add-Type -AssemblyName System.Security
    $scope = [Security.Cryptography.DataProtectionScope]::CurrentUser
    if ($Open) {
        $plain = [Security.Cryptography.ProtectedData]::Unprotect([Convert]::FromBase64String($Value),$null,$scope)
        return [Text.Encoding]::UTF8.GetString($plain) | ConvertFrom-Json
    }
    $bytes = [Security.Cryptography.ProtectedData]::Protect([Text.Encoding]::UTF8.GetBytes($Value),$null,$scope)
    return [Convert]::ToBase64String($bytes)
}

function New-VergeRecoveryState([string]$Exe,[bool]$Repair) {
    $prefs = Read-VergePreferences
    $gui = [bool](Get-VergeGui $Exe)
    $lan = Read-LanSettings
    $core = $null
    $runtime = Get-VergeRuntime $prefs
    $core = $runtime.Core
    $service = Get-Service -Name 'clash_verge_service' -ErrorAction SilentlyContinue
    $activeTun = Test-ClashTunActive
    if ($core -and $core.tun) { $activeTun = $activeTun -or [bool]$core.tun.enable }
    $usePrefs = $Repair -or -not $gui
    return [pscustomobject]@{
        version = 2; exe = $Exe; runtime = $prefs.runtime; port = $runtime.Port
        configured_port = $prefs.port
        restart_gui = $gui -or $prefs.proxy -or $prefs.tun -or $activeTun -or [bool]$core
        service_running = [bool]($service -and $service.Status -eq 'Running')
        tun = $activeTun -or ($usePrefs -and $prefs.tun)
        mode = [string]$core.mode
        # When the GUI died, its intended proxy may be absent from Windows. Let it rebuild that entry.
        rebuild_proxy = [bool]($usePrefs -and $prefs.proxy -and -not ($lan.Flags -band 6))
        pac_mode = $prefs.pac
        lan = Convert-LanSnapshot ($lan | ConvertTo-Json -Compress)
        restore_failures = 0; last_relaunch = 0
    }
}

function Stop-VergeForLogin($State) {
    Assert-CampusMonitoringActive
    $gui = @(Get-VergeGui $State.exe)
    if ($gui.Count) { $gui | Stop-Process -Force -ErrorAction Stop }
    $service = Get-Service -Name 'clash_verge_service' -ErrorAction SilentlyContinue
    if ($State.service_running -and $service -and $service.Status -ne 'Stopped') {
        Stop-Service -InputObject $service -ErrorAction Stop
    }
    # Stop only this installation's remaining sidecar. The old CFW service is a separate product.
    $dirs = @([IO.Path]::GetDirectoryName($State.exe), (Join-Path $env:ProgramData 'clash-verge-service\bin'))
    Get-Process -Name 'verge-mihomo','verge-mihomo-alpha' -ErrorAction SilentlyContinue |
        Where-Object { $_.Path -and $dirs -contains [IO.Path]::GetDirectoryName($_.Path) } |
        Stop-Process -Force -ErrorAction Stop
}

function Save-VergeLanChanges([string]$StatePath,$State,$Lan) {
    $saved = Convert-LanSnapshot $State.lan -Open
    if ($State.direct_lan) {
        $direct = Convert-LanSnapshot $State.direct_lan -Open
    } else {
        # Journals from an older release contain only the original LAN state.
        $direct = $saved.PSObject.Copy()
        $direct.Flags = 1
    }
    $changed = @('Flags','Server','Bypass','Pac' | Where-Object { [string]$Lan.$_ -cne [string]$direct.$_ })
    if (-not $changed.Count) { return }
    if (Get-VergeGui $State.exe) {
        # A late automatic Verge launch can put its own local endpoint back.
        $localPort = [CampusRecovery.LanProxy]::HttpPort($Lan.Server)
        $vergeProxy = ($Lan.Flags -band 2) -and $localPort -gt 0 -and
            ($localPort -eq $State.port -or $localPort -eq (Get-VergeRuntime $State).Port)
        $vergePac = ($Lan.Flags -band 4) -and $Lan.Pac -and $Lan.Pac -ceq $saved.Pac
        if ($vergeProxy -or $vergePac) {
            # Accept independently edited exclusions even when Verge itself just rewrote the port.
            if ($changed -contains 'Bypass' -and $Lan.Bypass -cne $saved.Bypass) {
                $saved.Bypass=$Lan.Bypass
                $State.lan=Convert-LanSnapshot ($saved | ConvertTo-Json -Compress)
                Save-AuthNetworkState $StatePath $State
            }
            return
        }
    }
    foreach ($key in $changed) { $saved.$key = $Lan.$key }
    $State.lan = Convert-LanSnapshot ($saved | ConvertTo-Json -Compress)
    $State.rebuild_proxy = $false
    Save-AuthNetworkState $StatePath $State
}

function Suspend-VergeContext($State,[string]$StatePath) {
    Assert-CampusMonitoringActive
    Set-CampusStatus 'proxy-off' '正在暂停 Clash Verge、系统代理和 TUN'
    Stop-VergeForLogin $State
    $until = [datetime]::UtcNow.AddSeconds(12)
    do {
        Assert-CampusMonitoringActive
        $lan = Read-LanSettings
        if ($lan.Flags -band 14) { Disable-LanProxy }
        $direct = Read-LanSettings
        if (-not ($direct.Flags -band 14) -and -not (Test-ClashTunActive) -and
            -not (Get-VergeGui $State.exe)) {
            $snapshot = Convert-LanSnapshot ($direct | ConvertTo-Json -Compress)
            $State | Add-Member -Force -NotePropertyName direct_lan -NotePropertyValue $snapshot
            Save-AuthNetworkState $StatePath $State
            return
        }
        Start-Sleep -Milliseconds 400
    } while ([datetime]::UtcNow -lt $until)
    throw '系统代理、Clash Verge 或 TUN 仍然活动。'
}

function Open-VergeGui([string]$Exe) {
    Assert-CampusMonitoringActive
    if (-not [IO.File]::Exists($Exe) -or [IO.Path]::GetFileName($Exe) -ine 'clash-verge.exe') { throw '未找到 Clash Verge。' }
    $shell = New-Object -ComObject Shell.Application
    try { $shell.ShellExecute($Exe,'',[IO.Path]::GetDirectoryName($Exe),'open',0) }
    finally { [void][Runtime.InteropServices.Marshal]::ReleaseComObject($shell) }
}

function Restore-VergeLan($State,[int]$ActivePort,[switch]$VerifyOnly) {
    $script:vergeRestoreStage='Windows 代理设置尚未恢复'
    $lan = Read-LanSettings
    $saved = Convert-LanSnapshot $State.lan -Open
    if ($saved.Flags -band 2) {
        $saved.Server=[CampusRecovery.LanProxy]::ReplaceLocalPort($saved.Server,$State.port,$activePort)
        $saved.Server=[CampusRecovery.LanProxy]::ReplaceLocalPort($saved.Server,$State.configured_port,$activePort)
    }
    if ($State.rebuild_proxy) {
        $flag = if ($State.pac_mode) { 4 } else { 2 }
        $saved=$lan
        if ($State.pac_mode -and (-not ($lan.Flags -band $flag) -or [string]::IsNullOrWhiteSpace($lan.Pac))) {
            $script:vergeRestoreStage='Windows 的 PAC 地址尚未恢复'
            throw $script:vergeRestoreStage
        }
        if (-not $State.pac_mode -and (-not ($lan.Flags -band $flag) -or [string]::IsNullOrWhiteSpace($lan.Server))) {
            if ($VerifyOnly) { throw $script:vergeRestoreStage }
            $saved=[pscustomobject]@{Flags=($lan.Flags -bor 3);Server=('127.0.0.1:'+$ActivePort);Bypass=$lan.Bypass;Pac=$lan.Pac}
        }
    }
    $verified=$lan
    if (-not $VerifyOnly -and @('Flags','Server','Bypass','Pac' | Where-Object { [string]$lan.$_ -cne [string]$saved.$_ }).Count) {
        Assert-CampusMonitoringActive
        Set-LanSettings $saved
        $verified=Read-LanSettings
    }
    if (($verified.Flags -band 14) -ne ($saved.Flags -band 14) -or
        (($saved.Flags -band 2) -and ($verified.Server -ne $saved.Server -or $verified.Bypass -ne $saved.Bypass)) -or
        (($saved.Flags -band 4) -and $verified.Pac -ne $saved.Pac)) { throw $script:vergeRestoreStage }
}

function Restore-VergeContext([string]$StatePath,$State,[switch]$VerifyOnly) {
    Assert-CampusMonitoringActive
    if (-not $VerifyOnly) {
        if (-not $State.restore_failures) { Set-CampusStatus 'restore' '校园网直连已验证，正在恢复 Clash Verge' }
        Save-VergeLanChanges $StatePath $State (Read-LanSettings)
    }
    if ($State.service_running) {
        $script:vergeRestoreStage='Verge 后台服务尚未运行'
        $service=Get-Service -Name 'clash_verge_service' -ErrorAction Stop
        if ($service.Status -ne 'Running') {
            if ($VerifyOnly) { throw $script:vergeRestoreStage }
            Assert-CampusMonitoringActive
            Start-Service -InputObject $service -ErrorAction Stop
        }
    }
    if (-not $State.restart_gui) { Restore-VergeLan $State $State.port -VerifyOnly:$VerifyOnly; return }
    $script:vergeRestoreStage='Verge 正在启动'
    if (-not (Get-VergeGui $State.exe)) {
        if ($VerifyOnly -or -not (Test-CampusProxyRestoreReady)) { throw $script:vergeRestoreStage }
        Open-VergeGui $State.exe
        if (-not (Get-VergeGui $State.exe)) { throw $script:vergeRestoreStage }
    }
    $script:vergeRestoreStage='本地代理端口尚未监听'
    $runtime=Get-VergeRuntime $State
    if (-not (Test-VergePort $runtime.Port)) { throw $script:vergeRestoreStage }
    # The Windows proxy can already forward while the control API or the TUN adapter is starting.
    $lanPending=$null
    try { Restore-VergeLan $State $runtime.Port -VerifyOnly:$VerifyOnly }
    catch { Assert-CampusMonitoringActive; $lanPending=$script:vergeRestoreStage }
    $controller=$runtime.Controller
    $current=$runtime.Core
    $script:vergeRestoreStage='本地控制器尚未回复'
    if ($State.mode -and -not $controller) { throw $script:vergeRestoreStage }
    if ($controller) {
        $patch=@{}
        if ($State.mode -and $current.mode -ne $State.mode) { $patch.mode=$State.mode }
        if ([bool]$current.tun.enable -ne $State.tun) { $patch.tun=@{enable=[bool]$State.tun} }
        if ($patch.Count) {
            $script:vergeRestoreStage=if ($patch.ContainsKey('tun')) { '内核的 TUN 开关尚未恢复' } else { '内核的代理模式尚未恢复' }
            if ($VerifyOnly) { throw $script:vergeRestoreStage }
            Assert-CampusMonitoringActive
            Invoke-ClashApi $controller 'PATCH' $patch | Out-Null
            $current=Invoke-ClashApi $controller
            if (-not $current -or [bool]$current.tun.enable -ne $State.tun -or ($State.mode -and $current.mode -ne $State.mode)) {
                throw $script:vergeRestoreStage
            }
        }
    }
    $script:vergeRestoreStage=if ($State.tun) { 'Windows 的 TUN 网卡尚未上线' } else { 'Windows 的 TUN 网卡仍在运行' }
    if ((Test-ClashTunActive -DeviceName $current.tun.device) -ne $State.tun) { throw $script:vergeRestoreStage }
    if ($lanPending) { $script:vergeRestoreStage=$lanPending; throw $lanPending }
}

function Test-VergeHealth([object[]]$Targets,[int]$TimeoutMs,[string]$ClashConfigPath,[switch]$RequireForwarding) {
    $exe = Get-SelectedVergeExecutable $ClashConfigPath
    if (-not $exe) { return -not $RequireForwarding }
    $prefs = Read-VergePreferences
    if (-not $prefs.proxy -and -not $prefs.tun) { return -not $RequireForwarding }
    $script:vergeProbeReason='等待代理转发验证'
    if (-not $prefs.proxy) {
        $script:vergeTunObserved=Test-ClashTunActive
        if (-not $script:vergeTunObserved) {
            $core=(Get-VergeRuntime $prefs).Core
            if (-not $core.tun.enable -or ($RequireForwarding -and -not (Test-ClashTunActive -DeviceName $core.tun.device))) { return $false }
        }
        return (Test-InternetHttp -Targets $Targets -TimeoutMs $TimeoutMs)
    }
    $lan = Read-LanSettings
    $flag = if ($prefs.pac) { 4 } else { 2 }
    if (-not ($lan.Flags -band $flag)) { $script:vergeProbeReason='等待 Windows 代理设置'; return $false }
    $script:vergeProbePort=if ($prefs.pac) { (Get-VergeRuntime $prefs).Port } else { [CampusRecovery.LanProxy]::HttpPort($lan.Server) }
    if (-not $script:vergeProbePort) { $script:vergeProbeReason='Windows 正在使用其他代理设置'; return $false }
    return (Test-VergeForwarding $script:vergeProbePort $Targets $TimeoutMs)
}

# Called only for an already online campus session. Leave running processes and user-selected routes in place.
function Repair-OnlineVerge([object[]]$Targets,[int]$TimeoutMs,[string]$ClashConfigPath) {
    $exe=Get-SelectedVergeExecutable $ClashConfigPath
    if (-not $exe) { return $true }
    $prefs=Read-VergePreferences
    if (-not $prefs.proxy -and -not $prefs.tun) { return $true }
    Assert-CampusMonitoringActive
    if (-not (Test-CampusProxyRestoreReady)) { return $false }
    if (Test-VergeHealth $Targets $TimeoutMs $ClashConfigPath) { return $true }
    if (-not (Get-VergeGui $exe)) {
        # A responsive core may be forwarding even when Windows withholds the GUI image path.
        $sameSession=@(Get-Process -Name 'clash-verge' -ErrorAction SilentlyContinue | Where-Object SessionId -eq ([Diagnostics.Process]::GetCurrentProcess().SessionId))
        if (-not $sameSession.Count) { Open-VergeGui $exe }
        return $false
    }
    if ($prefs.proxy -and -not $prefs.pac) {
        $lan=Read-LanSettings
        $runtime=Get-VergeRuntime $prefs
        $old=[CampusRecovery.LanProxy]::HttpPort($lan.Server)
        if (($lan.Flags -band 2) -and $old -eq $prefs.port -and $old -ne $runtime.Port -and
            $runtime.Core.'mixed-port' -eq $runtime.Port -and (Test-VergeForwarding $runtime.Port $Targets $TimeoutMs)) {
            Assert-CampusMonitoringActive
            $latest=Read-LanSettings
            if ($latest.Server -ceq $lan.Server -and ($latest.Flags -band 2)) {
                $latest.Server=[CampusRecovery.LanProxy]::ReplaceLocalPort($latest.Server,$old,$runtime.Port)
                Set-LanSettings $latest
                Write-NetworkLog ('已验证本地代理转发，Windows 代理端口由 '+$old+' 更新为 '+$runtime.Port)
                return (Test-VergeHealth $Targets $TimeoutMs $ClashConfigPath)
            }
        }
    }
    return $false
}
