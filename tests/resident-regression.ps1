param([string]$RepoRoot=(Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference='Stop'
. (Join-Path $RepoRoot 'tools/setup.ps1')
$dir=Join-Path ([IO.Path]::GetTempPath()) ('campus-resident-test-'+[guid]::NewGuid().ToString('N'))
[void][IO.Directory]::CreateDirectory($dir)
$fixture=$null; $child=$null
function Assert($Ok,[string]$Message) { if (-not $Ok) { throw $Message } }
function Starts { $f=Join-Path $dir 'starts.txt'; if ([IO.File]::Exists($f)) { return [IO.File]::ReadAllLines($f).Length }; return 0 }
function Wait-For([scriptblock]$Test) {
    $end=[datetime]::UtcNow.AddSeconds(12)
    do {
        if ($fixture.HasExited) {
            $errorFile=Join-Path $dir 'fixture-error.txt'
            $detail=if ([IO.File]::Exists($errorFile)) { [IO.File]::ReadAllText($errorFile) }
            throw ('Resident fixture exited ('+$fixture.ExitCode+'). '+$detail)
        }
        try { if (& $Test) { return } } catch [IO.IOException] {}
        Start-Sleep -Milliseconds 70
    } while ([datetime]::UtcNow -lt $end)
    $log=Join-Path $dir 'logs/watchdog.log'
    $why=if ([IO.File]::Exists($log)) { Get-Content -LiteralPath $log -Tail 3 }
    throw ('Timed out waiting for '+$Test+'. Worker starts='+(Starts)+', host exited='+$fixture.HasExited+'. '+($why -join ' '))
}
try {
    $exe=Join-Path $dir 'CampusNetMonitor.exe'
    [IO.File]::WriteAllBytes($exe,(New-CampusResidentImage $RepoRoot))
    # Invoke the same host loop in its own process, without the global mutex or any desktop UI.
    $cs=Join-Path $dir 'Harness.cs'
    [IO.File]::WriteAllText($cs,@'
using System;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using CampusRecovery;
class Harness {
    [DllImport("kernel32.dll")]
    static extern uint GetErrorMode();
    [DllImport("kernel32.dll")]
    static extern uint SetErrorMode(uint mode);

    static void Main() {
        const uint NoGeneralProtectionFaultErrorBox = 0x0002;
        SetErrorMode(GetErrorMode() | NoGeneralProtectionFaultErrorBox);
        AppDomain.CurrentDomain.UnhandledException += delegate(object sender, UnhandledExceptionEventArgs args) {
            var path = Path.Combine(AppDomain.CurrentDomain.BaseDirectory, "fixture-error.txt");
            File.WriteAllText(path, args.ExceptionObject.ToString());
        };
        var type=typeof(IdlePlan).Assembly.GetType("CampusRecovery.Resident",true);
        Action<Action> show=delegate(Action ready) {
            if (!File.Exists(Path.Combine(AppDomain.CurrentDomain.BaseDirectory,"desktop-ready")))
                throw new InvalidOperationException("Fixture shell still starting");
            ready(); System.Threading.Thread.Sleep(System.Threading.Timeout.Infinite);
        };
        type.GetMethod("RunSession",BindingFlags.Static|BindingFlags.NonPublic).Invoke(null,new object[]{show});
    }
}
'@)
    $compiler=@('Framework64','Framework') | ForEach-Object {Join-Path $env:WINDIR ("Microsoft.NET\$_\v4.0.30319\csc.exe")} | Where-Object {[IO.File]::Exists($_)} | Select-Object -First 1
    $app=Join-Path $dir 'Fixture.exe'
    & $compiler /nologo /target:winexe ('/r:'+$exe) ('/out:'+$app) $cs
    Assert ($LASTEXITCODE -eq 0) 'Harness compilation failed.'
    [IO.File]::Copy((Join-Path $RepoRoot 'verge.ps1'),(Join-Path $dir 'verge.ps1'))
    [IO.File]::Copy((Join-Path $RepoRoot 'ui/login-glyph.png'),(Join-Path $dir 'login-glyph.png'))
    [IO.File]::WriteAllText((Join-Path $dir 'watchdog.ps1'),@'
param([switch]$ResidentWorker,[switch]$Routine,[string]$ResidentPipe,[int]$ResidentParent)
$ErrorActionPreference='Stop'
if (-not $ResidentWorker) {exit 2}
$earlyExit=Join-Path $PSScriptRoot 'exit-before-connect.txt'
if ([IO.File]::Exists($earlyExit)) {
    [IO.File]::Delete($earlyExit)
    exit 7
}
. (Join-Path $PSScriptRoot 'verge.ps1')
Initialize-CampusNative
$glyph=[Drawing.Bitmap]::new((Join-Path $PSScriptRoot 'login-glyph.png')); $glyph.Dispose()
$channel=[CampusRecovery.WorkerChannel]::Connect($ResidentPipe,$ResidentParent)
[IO.File]::AppendAllText((Join-Path $PSScriptRoot 'starts.txt'),($PID.ToString()+[Environment]::NewLine))
$command=Join-Path $PSScriptRoot 'command.txt'
if ([IO.File]::Exists($command)) {
    $value=[IO.File]::ReadAllText($command); [IO.File]::Delete($command)
    if ($value -eq 'hold') {Start-Sleep -Seconds 90}
}
$plan=@{Phase='waiting';Adapter='missing-fixture-adapter';Signature='missing';Interval=1;Timeout=100;Targets=@();ProxyEnabled=$false}
$journal=Join-Path $PSScriptRoot 'proxy-recovery.json'
if ($value -eq 'review-pending') {
    [IO.File]::WriteAllText($journal,'{}')
    $plan.Phase='proxy-wait'; $plan.Interval=100; $plan.ProxyReviewSeconds=3
    $plan.TunAtHandoff=[CampusRecovery.InterfaceHttpProbe]::Snapshot($plan.Adapter).Tun
} elseif ([IO.File]::Exists($journal)) { [IO.File]::Delete($journal) }
$channel.SendPlan(($plan|ConvertTo-Json -Compress))
'@)
    $earlyExit=Join-Path $dir 'exit-before-connect.txt'
    [IO.File]::WriteAllText($earlyExit,'')
    $fixture=Start-Process -FilePath $app -WindowStyle Hidden -PassThru
    Wait-For { (Starts) -eq 1 }
    Assert (![IO.File]::Exists($earlyExit)) 'The first worker did not exit before connecting.'
    $receipt=Join-Path $dir 'ready.txt'
    Wait-For { [IO.File]::ReadAllText($receipt).Split('|')[2] -eq 'False' }
    [IO.File]::WriteAllText((Join-Path $dir 'desktop-ready'),'1')
    Wait-For { $fields=[IO.File]::ReadAllText($receipt).Split('|'); $fields[2] -eq 'True' -and [int]$fields[1] -eq $fixture.Id }
    Start-Sleep -Seconds 3
    Assert ((Starts) -eq 1) 'An idle adapter launched periodic PowerShell workers.'
    $settings=Join-Path $dir 'config.json'
    [IO.File]::WriteAllText($settings,'{}')
    Wait-For { (Starts) -ge 2 }
    Start-Sleep -Seconds 2
    Assert ((Starts) -eq 2) ('One configuration write was lost or repeatedly relaunched the worker; starts='+(Starts))
    $marker=Join-Path $dir 'monitor-paused'
    [IO.File]::WriteAllText($marker,'')
    Wait-For { [IO.File]::ReadAllLines((Join-Path $dir 'status.txt'))[0] -eq 'paused' }
    [IO.File]::WriteAllText($settings,'{"fixture":true}')
    Start-Sleep -Seconds 2
    Assert ((Starts) -eq 2) 'Changing settings during manual login started a worker.'
    [IO.File]::Delete($marker)
    Wait-For { (Starts) -eq 3 }
    Start-Sleep -Seconds 1
    [IO.File]::WriteAllText((Join-Path $dir 'command.txt'),'review-pending')
    Wait-For { (Starts) -eq 4 }
    Start-Sleep -Milliseconds 350
    Assert ((Starts) -eq 4) 'Pending proxy restoration started an immediate worker loop.'
    Wait-For { (Starts) -eq 5 }
    [IO.File]::WriteAllText((Join-Path $dir 'command.txt'),'hold')
    Wait-For { (Starts) -eq 6 }
    $child=Get-Process -Id ([int][IO.File]::ReadAllLines((Join-Path $dir 'starts.txt'))[-1])
    $fixture.Kill(); $fixture.WaitForExit()
    Assert ($child.WaitForExit(8000)) 'Stopping the host left its old worker running.'
    Write-Output 'PASS: recovery after a worker exits before connecting, child IPC, quiet idle intervals, settings and command events, and worker exit with its parent.'
} finally {
    foreach($p in $fixture,$child){ if($p) { if(!$p.HasExited){$p.Kill();[void]$p.WaitForExit(5000)}; $p.Dispose() } }
    foreach ($f in [IO.Directory]::GetFiles($dir)) {[IO.File]::Delete($f)}
    if ([IO.Directory]::Exists((Join-Path $dir 'logs'))) {
        foreach($f in [IO.Directory]::GetFiles((Join-Path $dir 'logs'))) {[IO.File]::Delete($f)}
        [IO.Directory]::Delete((Join-Path $dir 'logs'))
    }
    [IO.Directory]::Delete($dir)
}
