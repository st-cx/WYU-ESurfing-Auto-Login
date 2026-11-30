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
    do { if (& $Test) { return }; Start-Sleep -Milliseconds 70 } while ([datetime]::UtcNow -lt $end)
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
using System.Reflection;
using CampusRecovery;
class Harness {
    static void Main() {
        var type=typeof(IdlePlan).Assembly.GetType("CampusRecovery.Resident",true);
        type.GetMethod("Run",BindingFlags.Static|BindingFlags.NonPublic).Invoke(null,null);
    }
}
'@)
    $compiler=@('Framework64','Framework') | ForEach-Object {Join-Path $env:WINDIR ("Microsoft.NET\$_\v4.0.30319\csc.exe")} | Where-Object {[IO.File]::Exists($_)} | Select-Object -First 1
    $app=Join-Path $dir 'Fixture.exe'
    & $compiler /nologo /target:winexe ('/r:'+$exe) ('/out:'+$app) $cs
    Assert ($LASTEXITCODE -eq 0) 'Harness compilation failed.'
    [IO.File]::WriteAllText((Join-Path $dir 'watchdog.ps1'),@'
param([switch]$ResidentWorker,[switch]$Routine,[string]$ResidentPipe,[int]$ResidentParent)
$ErrorActionPreference='Stop'
if (-not $ResidentWorker) {exit 2}
[void][Reflection.Assembly]::Load([IO.File]::ReadAllBytes((Join-Path $PSScriptRoot 'CampusNetMonitor.exe')))
$channel=[CampusRecovery.WorkerChannel]::Connect($ResidentPipe,$ResidentParent)
[IO.File]::AppendAllText((Join-Path $PSScriptRoot 'starts.txt'),($PID.ToString()+[Environment]::NewLine))
$command=Join-Path $PSScriptRoot 'command.txt'
if ([IO.File]::Exists($command)) {
    $value=[IO.File]::ReadAllText($command); [IO.File]::Delete($command)
    if ($value -eq 'hold') {Start-Sleep -Seconds 90}
}
$plan=@{Phase='waiting';Adapter='missing-fixture-adapter';Signature='missing';Interval=1;Timeout=100;Targets=@();ProxyEnabled=$false}
$channel.SendPlan(($plan|ConvertTo-Json -Compress))
'@)
    $fixture=Start-Process -FilePath $app -WindowStyle Hidden -PassThru
    Wait-For { (Starts) -eq 1 }
    Start-Sleep -Seconds 3
    Assert ((Starts) -eq 1) 'An idle adapter launched periodic PowerShell workers.'
    $settings=Join-Path $dir 'config.json'
    [IO.File]::WriteAllText($settings,'{}')
    Wait-For { (Starts) -ge 2 }
    Start-Sleep -Seconds 2
    Assert ((Starts) -eq 2) ('One configuration write was lost or repeatedly relaunched the worker; starts='+(Starts))
    [IO.File]::WriteAllText((Join-Path $dir 'command.txt'),'hold')
    Wait-For { (Starts) -eq 3 }
    $child=Get-Process -Id ([int][IO.File]::ReadAllLines((Join-Path $dir 'starts.txt'))[-1])
    $fixture.Kill(); $fixture.WaitForExit()
    Assert ($child.WaitForExit(8000)) 'Stopping the host left its old worker running.'
    Write-Output 'PASS: real resident and child IPC, quiet idle intervals, settings and command events, and worker exit with its parent.'
} finally {
    foreach($p in $fixture,$child){ if($p) { if(!$p.HasExited){$p.Kill();[void]$p.WaitForExit(5000)}; $p.Dispose() } }
    foreach ($f in [IO.Directory]::GetFiles($dir)) {[IO.File]::Delete($f)}
    if ([IO.Directory]::Exists((Join-Path $dir 'logs'))) {
        foreach($f in [IO.Directory]::GetFiles((Join-Path $dir 'logs'))) {[IO.File]::Delete($f)}
        [IO.Directory]::Delete((Join-Path $dir 'logs'))
    }
    [IO.Directory]::Delete($dir)
}
