param([string]$RepoRoot=(Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference='Stop'
. (Join-Path $RepoRoot 'network.ps1')
. (Join-Path $RepoRoot 'monitor.ps1')
Initialize-CampusNative
$Root=Join-Path ([IO.Path]::GetTempPath()) ('campus-ready-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($Root)
$NetworkStatePath=Join-Path $Root 'proxy-recovery.json'
$script:CampusPausePath=Join-Path $Root 'monitor-paused'
$script:CampusAuthMutexName='Local\'+[IO.Path]::GetFileName($Root)
$Config=@{clash_config_path=''}; $CheckIntervalSec=20; $FailThreshold=2
$HttpProbeTargets=@(@{url='http://fixture.invalid/';status=204;body=''}); $ProbeTimeoutMs=100
$script:coreUp=$true; $script:adapterUp=$true; $script:campus=$true; $script:forwards=$true
$script:gui=$true; $script:patches=0; $script:lanWrites=0; $script:starts=0; $script:stops=0
$script:lan=[pscustomobject]@{Flags=3;Server='127.0.0.1:7897';Bypass='localhost';Pac=''}
function Check($ok,$message) { if (!$ok) { throw $message } }
function Read-VergePreferences { [pscustomobject]@{runtime='fixture.yaml';port=7897;tun=$true;proxy=$true;pac=$false} }
function Get-SelectedVergeExecutable { 'fixture\clash-verge.exe' }
function Get-VergeGui { $script:gui }
function Get-Service { [pscustomobject]@{Status='Running'} }
function Get-LocalClashController { if ($script:coreUp) { [pscustomobject]@{config_path='fixture.yaml'} } }
function Invoke-ClashApi($Controller,$Method='GET',$Payload) {
    if ($Method -ne 'GET') { $script:patches++; throw 'Unexpected controller write.' }
    [pscustomobject]@{mode='rule';tun=@{enable=$true;device='Mihomo'};'mixed-port'=7897}
}
function Test-ClashTunActive { $script:adapterUp }
function Test-VergePort { $true }
function Read-LanSettings { $script:lan.PSObject.Copy() }
function Set-LanSettings($Value) { $script:lanWrites++; $script:lan=$Value }
function Test-InternetHttp($Targets,$TimeoutMs,$Proxy) { $script:forwards -and $null -ne $Proxy -and $Proxy.Address.Port -eq 7897 }
function Open-VergeGui { $script:starts++ }
function Stop-VergeForLogin { $script:stops++ }
function Get-PhysicalLink { 'Campus' }
function Test-CampusProxyRestoreReady { $script:campus }
function Test-Internet { $script:campus }
function Restore-OwnedAdapter { $true }
function Get-CampusPreferences { [pscustomobject]@{DefaultAccount='';ProxyEnabled=$true} }
function Set-CampusStatus($Phase,$Message) { $script:phase=$Phase; $script:detail=$Message }
function Write-NetworkLog {}
function Invoke-CommandFile {}
function Send-Toast {}
function Journal([int]$Delay) {
    $saved=[pscustomobject]@{Flags=3;Server='127.0.0.1:7897';Bypass='localhost';Pac=''}
    $direct=$saved.PSObject.Copy(); $direct.Flags=1
    $state=@{version=2;exe='fixture\clash-verge.exe';runtime='fixture.yaml';port=7897;configured_port=7897;mode='rule';tun=$true;
        service_running=$true;restart_gui=$true;rebuild_proxy=$false;pac_mode=$false;restore_failures=33;
        retry_after=[DateTimeOffset]::UtcNow.ToUnixTimeSeconds()+$Delay;lan=(Convert-LanSnapshot ($saved|ConvertTo-Json -Compress));
        direct_lan=(Convert-LanSnapshot ($direct|ConvertTo-Json -Compress))}
    Save-AuthNetworkState $NetworkStatePath $state
}
try {
    Journal 110
    [void](Invoke-MonitorPass)
    Check (![IO.File]::Exists($NetworkStatePath) -and $script:phase -eq 'online' -and $script:lanWrites -eq 0) 'A fully restored live session stayed pending solely because its write cooldown had not expired.'

    $script:coreUp=$false; Journal 0
    [void](Invoke-MonitorPass)
    Check ([IO.File]::Exists($NetworkStatePath) -and $script:phase -eq 'online' -and $script:detail -match '转发') 'A missing control reply concealed verified proxy traffic or discarded the saved mode.'
    Check ($script:idlePhase -eq 'proxy-wait' -and (Invoke-SingleConnection)) 'The embedded task or the resident lost connectivity or stopped retrying the original settings.'
    $script:forwards=$false
    [void](Invoke-MonitorPass)
    Check ($script:phase -eq 'proxy-wait' -and $script:detail -match '控制器' -and $script:detail -notmatch '控制器和 TUN') 'Missing forwarding and missing controller were reported as healthy or as a generic TUN wait.'
    $script:forwards=$true; $script:coreUp=$true
    Check (Restore-AuthNetworkContext $NetworkStatePath) 'A responding controller could not retire its journal during cooldown.'

    $script:adapterUp=$false; $script:lan.Flags=1; Journal 0
    [void](Invoke-MonitorPass)
    Check ($script:lanWrites -eq 1 -and $script:lan.Flags -eq 3 -and [IO.File]::Exists($NetworkStatePath)) 'Delayed TUN prevented restoring the independent Windows proxy or erased the missing adapter.'
    Check ($script:phase -eq 'online' -and $script:detail -match '转发' -and $script:detail -match 'TUN') 'The working system proxy and delayed TUN adapter were not distinguished.'
    $script:adapterUp=$true; $script:campus=$false
    Check (!(Restore-AuthNetworkContext $NetworkStatePath) -and [IO.File]::Exists($NetworkStatePath)) 'Secondary-route traffic retired the saved settings ahead of direct campus proof.'
    $script:campus=$true
    [IO.File]::WriteAllText($script:CampusPausePath,'')
    Check (!(Restore-AuthNetworkContext $NetworkStatePath) -and [IO.File]::Exists($NetworkStatePath)) 'Manual mode was ignored during read-only settlement.'
    [IO.File]::Delete($script:CampusPausePath)
    Check (Restore-AuthNetworkContext $NetworkStatePath) 'The newly registered TUN adapter was ignored during cooldown.'
    Check ($script:starts -eq 0 -and $script:stops -eq 0 -and $script:patches -eq 0 -and $script:lanWrites -eq 1) 'A passive recheck modified a running Verge or rewrote already active LAN settings.'
    $script:adapterUp=$false; $script:forwards=$false; $script:lan.Flags=1
    Journal 0
    $state=[IO.File]::ReadAllText($NetworkStatePath)|ConvertFrom-Json
    $state.rebuild_proxy=$true; $state.pac_mode=$true; Save-AuthNetworkState $NetworkStatePath $state
    function Invoke-ClashApi($Controller,$Method='GET',$Payload) {
        if ($Method -eq 'PATCH' -and $Payload.tun.enable) { $script:patches++; $script:adapterUp=$true }
        [pscustomobject]@{mode='rule';tun=@{enable=$script:adapterUp};'mixed-port'=7897}
    }
    Check (!(Restore-AuthNetworkContext $NetworkStatePath) -and $script:patches -eq 1 -and $script:adapterUp) 'A pending PAC prevented independent restoration of the TUN setting.'
    $script:lan.Flags=5
    Check (!(Restore-AuthNetworkContext $NetworkStatePath) -and [IO.File]::Exists($NetworkStatePath)) 'An empty PAC address was reported as restored.'
    $script:lan.Pac='http://127.0.0.1/fixture.pac'
    Check ((Restore-AuthNetworkContext $NetworkStatePath) -and $script:patches -eq 1) 'A late PAC did not finish the same journal without reapplying TUN.'
    'PASS: readiness during backoff, unavailable controller with and without forwarding, independent Windows proxy, delayed TUN, strict campus proof and manual pause.'
} finally {
    [IO.File]::Delete($NetworkStatePath); [IO.File]::Delete($script:CampusPausePath); [IO.Directory]::Delete($Root)
}
