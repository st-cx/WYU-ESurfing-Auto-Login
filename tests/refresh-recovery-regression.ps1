param([string]$RepoRoot=(Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference='Stop'
. (Join-Path $RepoRoot 'monitor.ps1')
$ast=[Management.Automation.Language.Parser]::ParseFile((Join-Path $RepoRoot 'watchdog.ps1'),[ref]$null,[ref]$null)
foreach($name in 'Get-LoginSample','Test-SameLoginSample','Invoke-LoginClick','Invoke-CampusRecovery',
        'Invoke-CampusAdapterReset','Set-AdapterResetStamp','Update-CampusErrorPage') {
    $def=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $name},$true)
    if($def){. ([scriptblock]::Create($def.Extent.Text))}
}
Add-Type -TypeDefinition @'
using System;
namespace CampusRecovery {
    public sealed class SamplePoint {public int X,Y;public bool IsEmpty {get{return X==0 && Y==0;}}}
    public static class LoginScreen {
        public static string Page,Other,LastRead;
        public static int Refreshes,WrongRefresh,TooSoon;
        public static long NowTicks,LastClick;
        public static SamplePoint Read(IntPtr h,object glyph,double x,double y) {
            LastRead=h==(IntPtr)42?Page:Other;
            return LastRead=="screen"?new SamplePoint{X=267,Y=533}:new SamplePoint();
        }
        public static bool RefreshVerified(IntPtr h,object glyph,double x,double y) {
            if(h!=(IntPtr)42 || Page!="refresh"){WrongRefresh++;return false;}
            if(LastClick!=0 && NowTicks-LastClick<TimeSpan.TicksPerSecond*3)TooSoon++;
            LastClick=NowTicks;
            Refreshes++;return true;
        }
        public static void Reveal(IntPtr h){}
        public static void Minimize(IntPtr h){}
    }
}
'@
function Assert($ok,[string]$why){if(-not $ok){throw $why}}
function Get-Date {return $script:clock}
function Start-Sleep([int]$Milliseconds,[int]$Seconds) {
    $script:clock=$script:clock.AddMilliseconds($Milliseconds+1000*$Seconds)
    if(($script:clock-$script:began).TotalSeconds -gt 150){throw 'Scripted recovery did not stop.'}
}
function Get-CampusWindows {
    [CampusRecovery.LoginScreen]::Page=& $script:scene
    [CampusRecovery.LoginScreen]::NowTicks=$script:clock.Ticks
    return @([intptr]42,[intptr]43)
}
function Get-PhysicalLink {if($script:clock -ge $script:leave){return 'Away'};return 'Campus'}
function Test-Internet {
    if($script:clock -ge $script:connectedDuringProbe){[CampusRecovery.LoginScreen]::Other='connected'}
    return $script:clock -ge $script:onlineAt
}
function Get-AuthenticationLock {return $true}
function Release-AuthenticationLock {}
function Restore-AuthNetworkContext {return $true}
function Update-CampusPreferences {$script:CampusPreferences=[pscustomobject]@{ProxyEnabled=$false;DefaultAccount=''};return $true}
function Update-LoginGuard {}
function Restart-Client([switch]$ForceRestart){if($ForceRestart){$script:forced++}}
function Wait-AdapterUp {return (Get-PhysicalLink) -eq 'Campus'}
function Repair-NicAdapter {$script:bounces++;$script:bouncedAt=$script:clock;return $script:repairWorks}
function Confirm-CampusAccount {$script:checks++;return $script:validAccount}
function Send-RecognizedLogin { $script:logins++;return $true }
function Wait-AuthSettle {return $true}
function Set-CampusStatus {}
function Send-Toast {}
function Write-CampusFile($Path,$Body){[IO.File]::WriteAllText($Path,$Body)}
function Log {}
$Root=Join-Path ([IO.Path]::GetTempPath()) ('campus-refresh-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($Root)
$LogDir=$Root
$AdapterResetPath=Join-Path $Root 'adapter-last-reset.txt'
$NetworkStatePath=Join-Path $Root 'none.json'
$AutoNetworkStatePath=Join-Path $Root 'other.json'
$NicBounceCooldown=180
function Reset-Scenario {
    $script:clock=[datetime]::SpecifyKind([datetime]'2026-01-01 12:00:00',[DateTimeKind]::Utc)
    $script:began=$script:clock
    $script:leave=[datetime]::MaxValue;$script:onlineAt=[datetime]::MaxValue;$script:connectedDuringProbe=[datetime]::MaxValue
    $script:pageRecovery=$null;$script:retryClient=$false;$script:lastBounce=[datetime]::MinValue
    $script:lastBounceReady=$false;$script:readMisses=0;$script:accountPending=$false
    $script:forced=0;$script:bounces=0;$script:logins=0;$script:checks=0;$script:validAccount=$true;$script:repairWorks=$true
    [CampusRecovery.LoginScreen]::Refreshes=0;[CampusRecovery.LoginScreen]::WrongRefresh=0
    [CampusRecovery.LoginScreen]::LastClick=0;[CampusRecovery.LoginScreen]::TooSoon=0
    [CampusRecovery.LoginScreen]::Other='covered'
    if([IO.File]::Exists($AdapterResetPath)){[IO.File]::Delete($AdapterResetPath)}
}
try{
    Reset-Scenario
    $LoginReadyTimeout=45
    $script:scene={
        $age=($script:clock-$script:began).TotalSeconds
        if([CampusRecovery.LoginScreen]::Refreshes -ge 3){return 'screen'}
        if($script:bounces -gt 0 -and $age -lt 3){return 'covered'}
        return 'refresh'
    }
    Assert (Invoke-CampusRecovery) 'The official refresh page never reached the verified login form.'
    Assert ($script:bounces -eq 1 -and ($script:bouncedAt-$script:began).TotalSeconds -lt 5) 'Recognized refresh must promptly reset the adapter once.'
    Assert ([CampusRecovery.LoginScreen]::Refreshes -eq 3 -and [CampusRecovery.LoginScreen]::WrongRefresh -eq 0 -and [CampusRecovery.LoginScreen]::TooSoon -eq 0 -and $script:checks -eq 1 -and $script:logins -eq 1) 'Refreshes must be spaced, target verified controls and hand off exactly once to account verification.'
    Write-Output 'PASS: a verified error page resets the adapter once, receives repeated refresh clicks and transitions to the normal guarded login.'

    Reset-Scenario
    $LoginReadyTimeout=8;$script:scene={return 'refresh'}
    Assert (-not (Invoke-CampusRecovery)) 'An unchanged refresh page cannot claim internet access.'
    $first=[CampusRecovery.LoginScreen]::Refreshes
    Assert ($script:bounces -eq 1 -and $first -gt 0 -and $script:logins -eq 0) 'The first round should only reset and refresh.'
    [void](Invoke-CampusRecovery)
    Assert ($script:bounces -eq 1 -and [CampusRecovery.LoginScreen]::Refreshes -gt $first -and $script:forced -eq 0) 'The next round must continue refreshing without restarting the adapter or client again.'
    $previous=[CampusRecovery.LoginScreen]::Refreshes
    $script:pageRecovery=$null;$script:lastBounce=[datetime]::MinValue;$script:lastBounceReady=$false
    [void](Invoke-CampusRecovery)
    Assert ($script:bounces -eq 1 -and [CampusRecovery.LoginScreen]::Refreshes -gt $previous) 'A fresh runner must honor the shared adapter cooldown.'
    Write-Output 'PASS: refresh work continues across round and process boundaries without repeating the NIC reset.'

    Reset-Scenario
    $LoginReadyTimeout=9
    $script:scene={
        $age=($script:clock-$script:began).TotalSeconds
        if($age -lt 5){return 'no-glyph'}
        if($age -lt 12){return 'covered'}
        if($age -lt 17){return 'error'}
        if([CampusRecovery.LoginScreen]::Refreshes -gt 0){return 'screen'}
        return 'refresh'
    }
    Assert (-not (Invoke-CampusRecovery) -and $script:bounces -eq 0) 'A partially seen or covered window cannot trigger a blind reset.'
    [void](Invoke-CampusRecovery)
    Assert ($script:bounces -eq 1 -and ($script:bouncedAt-$script:began).TotalSeconds -lt 14) 'Transient occlusion and a round boundary lost the earlier painted observations when the error panel became identifiable.'
    Assert (Invoke-CampusRecovery) 'The preserved error-page observation failed to hand off to the login form.'
    Assert ($script:bounces -eq 1 -and $script:logins -eq 1 -and [CampusRecovery.LoginScreen]::WrongRefresh -eq 0) 'Error text, covered frames and fields cannot be clicked as refresh controls.'
    Write-Output 'PASS: painted/covered frames persist across rounds, a re-identified error panel can repair Ethernet and only its actual refresh control is clicked.'

    foreach($case in 'online','away','connected','connected-other','loading','covered','no-glyph','unrelated','account'){
        Reset-Scenario
        $LoginReadyTimeout=25
        if($case -eq 'online'){$script:onlineAt=$script:clock}
        if($case -eq 'away'){$script:leave=$script:clock}
        if($case -eq 'connected-other'){[CampusRecovery.LoginScreen]::Other='connected'}
        $script:validAccount=$false
        $script:scene={
            switch($case){
                'connected' {return 'connected'}
                'loading' {return 'loading'}
                'covered' {return 'covered'}
                'no-glyph' {return 'no-glyph'}
                'unrelated' {return 'unknown'}
                'account' {return 'screen'}
                default {return 'refresh'}
            }
        }
        [void](Invoke-CampusRecovery)
        Assert ($script:bounces -eq 0 -and [CampusRecovery.LoginScreen]::Refreshes -eq 0 -and $script:logins -eq 0) ('Unsafe action for '+$case)
    }
    Reset-Scenario
    $LoginReadyTimeout=30;$script:scene={return 'refresh'}
    $script:leave=$script:clock.AddSeconds(2)
    [void](Invoke-CampusRecovery)
    Assert ([CampusRecovery.LoginScreen]::Refreshes -eq 0 -and $script:logins -eq 0) 'A pending refresh must stop if the device leaves campus.'
    Reset-Scenario
    $script:scene={return 'refresh'};$script:onlineAt=$script:clock.AddSeconds(2)
    Assert (Invoke-CampusRecovery) 'Direct reconnection must finish recovery.'
    Assert ([CampusRecovery.LoginScreen]::Refreshes -eq 0 -and $script:logins -eq 0) 'A pending refresh must stop when the direct connection comes back.'
    Reset-Scenario
    $script:scene={return 'refresh'};$script:connectedDuringProbe=$script:clock.AddMilliseconds(500)
    [void](Invoke-CampusRecovery)
    Assert ($script:bounces -eq 0 -and [CampusRecovery.LoginScreen]::Refreshes -eq 0) 'The connected window appearing during a direct HTTP probe must cancel an already queued adapter reset.'
    Write-Output 'PASS: online, away, already connected, obscured, unsupported, loading and missing credentials cannot cause unsafe clicks or repeated resets.'

    Reset-Scenario
    $script:repairWorks=$false;$script:scene={return 'refresh'}
    [void](Invoke-CampusRecovery);[void](Invoke-CampusRecovery)
    Assert ($script:bounces -eq 1 -and [CampusRecovery.LoginScreen]::Refreshes -eq 0) 'A failed adapter reset must honor cooldown and must not start clicking refresh as if the link were ready.'

    & {
        $definition=$ast.Find({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Repair-NicAdapter'},$true)
        . ([scriptblock]::Create($definition.Extent.Text))
        $AdapterName='Ethernet [fixture]'
        $wired=[pscustomobject]@{Name=$AdapterName;Status='Up';InterfaceGuid=[guid]::NewGuid()}
        $other=[pscustomobject]@{Name='Other adapter';Status='Up';InterfaceGuid=[guid]::NewGuid()}
        $script:physical=@($other);$script:disabled=@()
        function Get-NetAdapter([switch]$Physical) {
            if(-not $Physical){throw 'The reset considered nonphysical adapters.'}
            return $script:physical
        }
        function Disable-NetAdapter {
            [CmdletBinding(SupportsShouldProcess)]param([Parameter(ValueFromPipeline)]$InputObject)
            process{$script:disabled+=$InputObject.InterfaceGuid}
        }
        function Restore-OwnedAdapter {return $true}
        Assert (-not (Repair-NicAdapter) -and $script:disabled.Count -eq 0) 'An absent configured physical NIC must not cause another adapter to be reset.'
        $script:physical=@($other,$wired)
        Assert ((Repair-NicAdapter) -and $script:disabled.Count -eq 1 -and $script:disabled[0] -eq $wired.InterfaceGuid) 'Only the exact named physical NIC may be passed to Disable-NetAdapter.'
    }
    Write-Output 'PASS: a failed reset cannot refresh early, and only the configured physical adapter is passed to the Windows reset operation.'
}finally{
    foreach($file in [IO.Directory]::GetFiles($Root)){[IO.File]::Delete($file)}
    [IO.Directory]::Delete($Root)
}
