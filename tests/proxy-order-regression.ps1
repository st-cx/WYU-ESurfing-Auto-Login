param([string]$RepoRoot=(Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference='Stop'
. (Join-Path $RepoRoot 'network.ps1')
. (Join-Path $RepoRoot 'monitor.ps1')
function Assert($Match,[string]$Message) { if (-not $Match) { throw $Message } }
function Get-AuthenticationLock { return $true }
function Release-AuthenticationLock {}
function Restore-OwnedAdapter { return $true }
function Get-PhysicalLink { return $script:link }
function Test-CampusDirectInternet { return $script:campus }
function Test-InternetHttp { return $true } # A second connection is already online.
function Test-Internet { return $script:campus }
function Get-CampusPreferences { return [pscustomobject]@{ProxyEnabled=$true;DefaultAccount=''} }
function Restore-VergeContext { $script:starts++; if (-not $script:campus -or $script:link -ne 'Campus') { $script:premature++ } }
function Get-SelectedVergeExecutable { return $null }
function Test-VergeHealth { return $true }
function Set-CampusStatus {}
function Invoke-CommandFile {}
function Send-Toast {}
function Log {}
function Invoke-CampusRecovery { $script:attempts++; return $false }

$Root=Join-Path ([IO.Path]::GetTempPath()) ('campus-proxy-order-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($Root)
$NetworkStatePath=Join-Path $Root 'proxy-recovery.json'
$AutoNetworkStatePath=Join-Path $Root 'old-recovery.json'
$script:CampusRestoreNetworkConfig=@{adapter_name='Fixture Ethernet';campus_guard=$false}
$Config=@{clash_config_path=''}; $FailThreshold=1; $CheckIntervalSec=20; $AwayCheckIntervalSec=300
$script:campus=$false; $script:link='Campus'; $script:starts=0; $script:attempts=0; $script:premature=0
try {
    [IO.File]::WriteAllText($NetworkStatePath,'{"version":2,"restore_failures":0}')
    Assert (-not (Restore-AuthNetworkContext $NetworkStatePath)) 'An offline cleanup started Verge before the campus network was usable.'
    Assert ([IO.File]::Exists($NetworkStatePath) -and $script:starts -eq 0) 'The saved proxy state must survive an offline cleanup.'
    [void](Invoke-MonitorPass)
    $away=$false
    [void](Invoke-SingleConnection -OffCampus ([ref]$away))
    Assert ($script:attempts -eq 2 -and $script:starts -eq 0) 'A pending proxy must never block campus authentication or start while offline.'
    $script:campus=$true; $script:link='Away'
    [void](Invoke-MonitorPass)
    Assert ([IO.File]::Exists($NetworkStatePath) -and $script:starts -eq 0) 'A different network must not release the pending proxy.'
    $script:link='Campus'
    [void](Invoke-MonitorPass)
    [void](Invoke-MonitorPass)
    Assert ($script:starts -eq 1 -and -not [IO.File]::Exists($NetworkStatePath) -and $script:premature -eq 0) 'Only verified campus internet may release Verge, once.'
    Write-Output 'PASS: a pending Verge restart waits through failed authentication, process re-entry and other networks, and is released only on verified campus internet.'
} finally {
    foreach($path in $NetworkStatePath,$AutoNetworkStatePath){ if([IO.File]::Exists($path)){[IO.File]::Delete($path)} }
    [IO.Directory]::Delete($Root)
}
