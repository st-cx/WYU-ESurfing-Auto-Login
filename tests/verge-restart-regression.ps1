param([string]$RepoRoot = (Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference='Stop'
. (Join-Path $RepoRoot 'network.ps1')
function Test-CampusProxyRestoreReady { return $true }
Initialize-CampusNative
$scratch=Join-Path ([IO.Path]::GetTempPath()) ('campus-verge-life-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($scratch)
$journal=Join-Path $scratch 'recovery.json'
$script:CampusAuthMutexName='Local\'+[IO.Path]::GetFileName($scratch)
function Assert($Ok,[string]$Message) { if (-not $Ok) { throw $Message } }
function Set-CampusStatus {}
function Get-VergeExecutable { return 'fixture\clash-verge.exe' }
function Read-VergePreferences { return [pscustomobject]@{runtime='fixture.yaml';port=7897;proxy=$true;tun=$true;pac=$false} }
function Get-VergeGui { return $script:gui }
function Test-VergePort { return $script:listener }
function Test-InternetHttp { return $false }
function Test-ClashTunActive { return $script:tun }
function Read-LanSettings { return $script:lan }
function Disable-LanProxy { $script:lan.Flags=1 }
function Set-LanSettings($Value) { $script:lan=$Value }
function Get-LocalClashController { if ($script:gui) {return [pscustomobject]@{config_path='fixture.yaml'}} }
function Invoke-ClashApi($Controller,[string]$Method='GET',$Payload) {
    if ($Method -eq 'PATCH' -and $Payload.ContainsKey('tun')) { $script:tun=$Payload.tun.enable }
    return [pscustomobject]@{mode='rule';tun=[pscustomobject]@{enable=$script:tun}}
}
function Get-Service { return [pscustomobject]@{Status=$script:service} }
function Start-Service { $script:service='Running' }
function Stop-VergeForLogin {
    Assert ([IO.File]::Exists($journal)) 'The first change occurred before the recovery journal existed.'
    $script:gui=$false; $script:listener=$false; $script:tun=$false; $script:service='Stopped'
}
function Open-VergeGui {
    if ($script:badStart) { throw 'Simulated startup error' }
    $script:gui=$true; $script:listener=$true; $script:tun=$true
}
try {
    foreach ($flags in @(3,5,1)) {
        $script:gui=$true; $script:listener=$true; $script:tun=($flags -ne 1); $script:service='Running'
        $script:lan=[pscustomobject]@{Flags=$flags;Server='127.0.0.1:7897';Bypass='localhost';Pac='http://127.0.0.1:7897/fixture-private.pac'}
        $script:badStart=$false
        Enter-AuthNetworkContext $journal
        Assert (-not $script:gui -and -not $script:tun -and -not $script:listener -and $script:lan.Flags -eq 1) 'Clash, TUN or the effective system proxy remained active.'
        Assert (-not [IO.File]::ReadAllText($journal).Contains('fixture-private')) 'PAC data leaked into the recovery journal.'
        $script:lan.Flags=3; $script:gui=$true # Simulate a late autostart.
        Update-AuthNetworkContext $journal
        Assert (-not $script:gui -and $script:lan.Flags -eq 1) 'A late proxy restart was ignored.'
        $script:badStart=$true
        Assert (-not (Restore-AuthNetworkContext $journal) -and [IO.File]::Exists($journal)) 'A failed restart lost its journal.'
        $script:badStart=$false
        Assert (-not (Restore-AuthNetworkContext $journal) -and -not $script:gui) 'Second caller ignored persisted retry cooldown.'
        $retry=[IO.File]::ReadAllText($journal) | ConvertFrom-Json
        $retry.retry_after=0; Save-AuthNetworkState $journal $retry
        Assert (Restore-AuthNetworkContext $journal) 'A retry failed to restore the proxy.'
        Assert ($script:gui -and $script:listener -and $script:service -eq 'Running' -and $script:tun -eq ($flags -ne 1)) 'The original runtime was not restored.'
        Assert ($script:lan.Flags -eq $flags -and -not [IO.File]::Exists($journal)) 'Original LAN flags were not restored.'
    }
    Write-Output 'PASS: system proxy, PAC, TUN and initially disabled states survive late autostart and interrupted restoration.'
    $script:gui=$false; $script:listener=$false; $script:tun=$false
    $script:lan.Flags=1
    Enter-AuthNetworkContext $journal -RepairProxy
    Assert (Restore-AuthNetworkContext $journal) 'Clash, missing after resume, was not restarted.'
    Assert ($script:gui -and $script:tun -and ($script:lan.Flags -band 2)) 'Requested system proxy/TUN were not rebuilt on resume.'
    Write-Output 'PASS: a missing proxy application and its disabled OS proxy are recovered from the saved Verge preferences.'
    foreach ($checkDuringLogin in @($true,$false)) {
        $script:lan=[pscustomobject]@{Flags=3;Server='127.0.0.1:7897';Bypass='localhost';Pac=''}
        Enter-AuthNetworkContext $journal
        $script:lan=[pscustomobject]@{Flags=5;Server='127.0.0.1:1888';Bypass='new-bypass';Pac='http://127.0.0.1/new-user-choice.pac'}
        if ($checkDuringLogin) {
            Update-AuthNetworkContext $journal
            Assert ($script:lan.Flags -eq 1) 'The new PAC should remain suspended only while authentication is in progress.'
        }
        Assert (Restore-AuthNetworkContext $journal) 'Restoration with an updated LAN preference failed.'
        Assert ($script:lan.Flags -eq 5 -and $script:lan.Pac -like '*new-user-choice*' -and $script:lan.Bypass -eq 'new-bypass') 'A PAC changed by the user during login was overwritten by the older snapshot.'
    }
    Write-Output 'PASS: user-edited PAC, bypass and flags survive a guard check and final Verge restoration.'

    $script:lan=[pscustomobject]@{Flags=3;Server='http=127.0.0.1:7897;https=localhost:7897';Bypass='keep-me';Pac=''}
    $script:port=7897; $script:okPort=7900; $script:gui=$true; $script:tun=$true; $script:stops=0; $script:opens=0
    function Invoke-ClashApi { [pscustomobject]@{'mixed-port'=$script:port; mode='rule'; tun=@{enable=$true}} }
    function Test-VergePort([int]$Port) { return $Port -eq $script:port }
    function Test-InternetHttp($Targets,$TimeoutMs,$Proxy) { return ($Proxy -and $Proxy.Address.Port -eq $script:okPort) }
    function Stop-VergeForLogin { $script:stops++; throw 'Unexpected restart' }
    function Open-VergeGui { $script:opens++ }
    function Get-Process { return @() }
    $saved=New-VergeRecoveryState 'fixture\clash-verge.exe' $false
    $saved.restore_failures=4 # Also exercise a recovery journal written by the previous release.
    Save-AuthNetworkState $journal $saved
    $script:port=7900
    Assert (Restore-AuthNetworkContext $journal) 'Port drift blocked the recovery of a running core.'
    Assert ($script:lan.Server -ceq 'http=127.0.0.1:7900;https=localhost:7900' -and $script:lan.Bypass -ceq 'keep-me') 'The old local port was incorrectly restored.'
    $script:tun=$false
    Assert (Test-VergeHealth @() 100 '') 'A working Windows proxy was labeled broken while the TUN adapter was registering.'
    $script:lan.Server='127.0.0.1:7897'
    Assert (Repair-OnlineVerge @() 100 '') 'A stale Windows route was not switched to the verified live controller port.'
    Assert ($script:lan.Server -ceq '127.0.0.1:7900') 'Confirmed active port was not written.'
    $script:okPort=0
    foreach ($i in 1..3) { Assert (-not (Repair-OnlineVerge @() 100 '')) 'A failed upstream probe was reported as healthy.' }
    $script:lan.Server='127.0.0.1:7777'; $script:okPort=7900
    Assert (-not (Repair-OnlineVerge @() 100 '') -and $script:lan.Server -ceq '127.0.0.1:7777') 'Overwrote a manually selected proxy.'
    $script:gui=$false
    function Test-CampusProxyRestoreReady { return $false }
    [void](Repair-OnlineVerge @() 100 '')
    Assert ($script:opens -eq 0) 'Missing GUI launched without direct campus proof.'
    function Test-CampusProxyRestoreReady { return $true }
    [void](Repair-OnlineVerge @() 100 '')
    Assert ($script:opens -eq 1 -and $script:stops -eq 0) 'Proxy-only checks restarted a working proxy or failed to launch a missing one.'
    Write-Output 'PASS: live fallback port, delayed TUN, upstream timeout, saved settings, manual endpoints and missing GUI are handled without a restart loop.'
} finally {
    if ([IO.File]::Exists($journal)) { [IO.File]::Delete($journal) }
    [IO.Directory]::Delete($scratch)
}
