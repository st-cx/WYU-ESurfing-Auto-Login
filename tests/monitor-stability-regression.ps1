param([string]$RepoRoot=(Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference='Stop'
. (Join-Path $RepoRoot 'monitor.ps1')
$sessionCheck=(Get-Item Function:Test-CampusSessionUsable).ScriptBlock
function Check($Ok,[string]$Message) { if (!$Ok) { throw $Message } }
function Get-AuthenticationLock { return $true }
function Release-AuthenticationLock {}
function Restore-OwnedAdapter { return $true }
function Get-CampusPreferences { [pscustomobject]@{DefaultAccount='';ProxyEnabled=$false} }
function Get-PhysicalLink { 'Campus' }
function Invoke-CommandFile {}
function Test-Internet { $script:bound }
function Test-CampusSessionUsable { $script:usable }
function Get-PendingCampusProxyPaths { if ($script:pending) { 'fixture-journal' } }
function Restore-AuthNetworkContext { $script:restores++; $script:pending=$false; $true }
function Invoke-CampusRecovery { $script:repairs++; $false }
function Set-CampusStatus($Phase,$Message) { $script:phases += $Phase }
function Send-Toast { $script:toasts++ }
$CheckIntervalSec=20; $FailThreshold=2; $Config=@{}
$script:phases=@(); $script:bound=$true; $script:usable=$false
[void](Invoke-MonitorPass)
$script:phases=@(); $script:bound=$false
[void](Invoke-MonitorPass)
Check ($script:phases.Count -eq 0 -and !$script:repairs -and !$script:toasts) 'One missed probe changed the previously healthy tray or interrupted the connection.'
$script:usable=$true; $script:pending=$true
foreach ($round in 1..4) { [void](Invoke-MonitorPass) }
[void](Invoke-SingleConnection)
Check (!$script:repairs -and !$script:restores -and !$script:toasts -and $script:pending) 'A working routed session was interrupted or allowed to restart Verge without strict campus proof.'
$script:bound=$true
[void](Invoke-MonitorPass)
Check ($script:restores -eq 1 -and !$script:pending) 'Fresh verified campus internet did not release the pending proxy.'
$script:bound=$false; $script:usable=$false
[void](Invoke-MonitorPass); [void](Invoke-MonitorPass)
Check ($script:repairs -eq 1 -and $script:toasts -eq 1) 'An actual outage with no usable connection was ignored.'
Write-Output 'PASS: transient misses keep the healthy tray, a working session stays up, and only strict campus evidence restores Verge.'

function Get-CampusProbeInterface { [pscustomobject]@{InterfaceIndex=7} }
function Get-NetAdapter { foreach ($n in 7,8) { [pscustomobject]@{ifIndex=$n;Status='Up'} } }
function Get-NetRoute { foreach ($n in $script:routes) { [pscustomobject]@{InterfaceIndex=$n} } }
function Get-NetConnectionProfile { [pscustomobject]@{IPv4Connectivity=$script:profile} }
function Test-InternetHttp { $script:routed }
$AdapterName='Fixture LAN'; $script:routed=$true; $script:profile='Internet'; $script:routes=@(7)
Check (& $sessionCheck) 'A working campus-only physical route was not protected.'
$script:routes=@(7,8)
Check (-not (& $sessionCheck)) 'A working second physical route concealed an offline campus network.'
$script:routes=@(8)
Check (-not (& $sessionCheck)) 'Traffic on another interface was attributed to the campus card.'
$script:routes=@(7); $script:profile='LocalNetwork'
Check (-not (& $sessionCheck)) 'A local-only Windows profile was mistaken for a working session.'
$script:profile='Internet'; $script:routed=$false
Check (-not (& $sessionCheck)) 'A stale Windows Internet flag suppressed real offline recovery.'
Write-Output 'PASS: protecting existing traffic requires the campus physical route, Windows Internet status and a fresh HTTP response.'

$manual=New-Item -ItemType Directory -Path (Join-Path ([IO.Path]::GetTempPath()) ('campus-manual-'+[guid]::NewGuid().ToString('N')))
$script:CampusPausePath=Join-Path $manual.FullName 'monitor-paused'
try {
    [IO.File]::WriteAllText($script:CampusPausePath,'')
    $script:passes=0; $script:pending=$true
    function Test-Internet { $script:passes++; return $true }
    function Invoke-CommandFile { throw 'Automation took control while manual mode was active.' }
    [void](Invoke-MonitorPass)
    [void](Invoke-SingleConnection)
    Check ($script:passes -eq 0 -and $script:pending -and $script:idlePhase -eq 'paused') 'A paused worker probed or restored the proxy.'
} finally {
    [IO.File]::Delete($script:CampusPausePath)
    [IO.Directory]::Delete($manual.FullName)
}
function Invoke-CommandFile {}
[void](Invoke-MonitorPass)
Check ($script:passes -eq 1 -and !$script:pending -and $script:idlePhase -eq 'online') 'Resume failed to recheck the campus before releasing the pending proxy.'
Write-Output 'PASS: paused resident and embedded logon paths leave pending state and manual login alone until resume.'
