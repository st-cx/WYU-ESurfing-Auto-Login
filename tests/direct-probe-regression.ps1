param([string]$RepoRoot=(Split-Path -Parent $PSScriptRoot))
$ErrorActionPreference='Stop'
. (Join-Path $RepoRoot 'network.ps1')
function Assert-Probe($Condition,[string]$Message) { if (-not $Condition) { throw $Message } }
Initialize-CampusDirectProbe
Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Text;
using System.Threading;
public sealed class CampusBoundHttpFixture : IDisposable {
    readonly TcpListener listener = new TcpListener(IPAddress.Loopback, 0);
    readonly Thread worker;
    volatile bool stopped;
    public volatile string Reply = "";
    public volatile int Requests;
    public int Port { get { return ((IPEndPoint)listener.LocalEndpoint).Port; } }
    public CampusBoundHttpFixture() {
        listener.Start(); worker=new Thread(Run); worker.IsBackground=true; worker.Start();
    }
    void Run() {
        while (!stopped) {
            try {
                using (TcpClient client=listener.AcceptTcpClient()) {
                    client.ReceiveTimeout=1000;
                    using (NetworkStream stream=client.GetStream()) {
                        var reader=new StreamReader(stream,Encoding.ASCII,false,1024,true);
                        string line;
                        do { line=reader.ReadLine(); } while (!String.IsNullOrEmpty(line));
                        Requests++;
                        byte[] data=Encoding.ASCII.GetBytes(Reply);
                        stream.Write(data,0,data.Length);
                    }
                }
            } catch (IOException) {} catch (SocketException) { if (stopped) return; }
              catch (ObjectDisposedException) { return; }
        }
    }
    public void Dispose() { stopped=true; listener.Stop(); worker.Join(1500); }
}
'@
$fixture=[CampusBoundHttpFixture]::new()
Add-Type -Path (Join-Path $PSScriptRoot 'fixtures/CampusDnsFixture.cs')
$resolver=[CampusDnsFixture]::new()
try {
    $url='http://127.0.0.1:'+$fixture.Port+'/internet-check'
    $good=@{url=$url;status=200;body='verified'}
    $empty=@{url=$url;status=204;body=''}
    Assert-Probe (-not (Get-CampusProbeInterface ('missing-nic-'+[guid]::NewGuid().ToString('N')))) 'Missing NIC resolved to an unrelated adapter.'
    $loop=[Net.NetworkInformation.NetworkInterface]::LoopbackInterfaceIndex
    # Only interface discovery is simulated. The bound Windows TCP socket and HTTP replies are real.
    function Get-CampusProbeInterface([string]$AdapterName) {
        switch ($AdapterName) {
            'Fixture NIC' { [pscustomobject]@{InterfaceIndex=$loop;Addresses=[Net.IPAddress[]]@([Net.IPAddress]::Loopback)} }
            'Fixture DNS' { [pscustomobject]@{InterfaceIndex=$loop;Addresses=[Net.IPAddress[]]@([Net.IPAddress]::Loopback);DnsServers=@($resolver.Endpoint)} }
            'Wrong NIC index' { [pscustomobject]@{InterfaceIndex=2147483646;Addresses=[Net.IPAddress[]]@([Net.IPAddress]::Loopback)} }
            'Other NIC address' { [pscustomobject]@{InterfaceIndex=$loop;Addresses=[Net.IPAddress[]]@([Net.IPAddress]::Parse('192.0.2.86'))} }
        }
    }
    $script:genericCalls=0
    function Test-InternetHttp { param($Targets,$TimeoutMs) $script:genericCalls++; return $true }
    $fixture.Reply="HTTP/1.1 200 OK`r`nContent-Length: 8`r`nConnection: close`r`n`r`nverified"
    Assert-Probe (Test-CampusDirectInternet -AdapterName 'Fixture NIC' -Targets @($good) -TimeoutMs 1200) 'Bound IPv4 request did not reach the loopback server.'
    $snapshot=[CampusRecovery.InterfaceSnapshot]::new()
    $snapshot.Index=$loop; $snapshot.Sources=[Net.IPAddress[]]@([Net.IPAddress]::Loopback)
    Assert-Probe ([CampusRecovery.InterfaceHttpProbe]::VerifySnapshot($snapshot,[uri]$url,200,'verified',1200)) 'The resident snapshot path missed a verified response.'
    $before=$fixture.Requests
    foreach($nic in @('','missing NIC','Wrong NIC index','Other NIC address')) {
        Assert-Probe (-not (Test-CampusDirectInternet -AdapterName $nic -Targets @($good) -TimeoutMs 300)) 'Wrong or missing interface incorrectly used a working route.'
    }
    Assert-Probe ($fixture.Requests -eq $before -and $script:genericCalls -eq 0) 'An invalid interface reached another interface or the generic probe.'
    $fixture.Reply="HTTP/1.1 302 Found`r`nLocation: /`r`nContent-Length: 8`r`n`r`nverified"
    Assert-Probe (-not (Test-CampusDirectInternet 'Fixture NIC' @($good))) 'A captive portal redirect was accepted.'
    Assert-Probe (-not [CampusRecovery.InterfaceHttpProbe]::VerifySnapshot($snapshot,[uri]$url,200,'verified',1200)) 'The resident fast path accepted a captive portal redirect.'
    $fixture.Reply="HTTP/1.1 200 OK`r`nContent-Length: 14`r`n`r`nlogin required"
    Assert-Probe (-not (Test-CampusDirectInternet 'Fixture NIC' @($good))) 'A portal body with HTTP 200 was accepted.'
    $fixture.Reply="HTTP/1.1 200 OK`r`nTransfer-Encoding: chunked`r`n`r`n4`r`nveri`r`n4`r`nfied`r`n0`r`n`r`n"
    Assert-Probe (Test-CampusDirectInternet 'Fixture NIC' @($good)) 'Valid chunked response was rejected.'
    $fixture.Reply="HTTP/1.1 204 No Content`r`nConnection: close`r`n`r`n"
    Assert-Probe (Test-CampusDirectInternet 'Fixture NIC' @($good,$empty)) 'Valid 204 was not recognized after a wrong-status probe.'
    $fixture.Reply="HTTP/1.1 204 No Content`r`nContent-Length: 1`r`n`r`nx"
    Assert-Probe (-not (Test-CampusDirectInternet 'Fixture NIC' @($empty))) 'A 204 with a portal payload was accepted.'
    $fixture.Reply="HTTP/1.1 200 OK`r`nContent-Length: 8`r`nConnection: close`r`n`r`nverified"
    $before=$fixture.Requests
    Assert-Probe (Wait-InternetHttp -AdapterName 'Fixture NIC' -Targets @($good) -TimeoutMs 500 -TimeoutSec 5) 'Named-interface waiter failed.'
    Assert-Probe ($fixture.Requests -ge $before+2 -and $script:genericCalls -eq 0) 'Named-interface waiter accepted a single or unrelated probe.'
    Assert-Probe (-not (Wait-InternetHttp -AdapterName '' -Targets @($good) -TimeoutMs 250 -TimeoutSec 1)) 'An explicitly empty adapter fell back to the generic probe.'
    Assert-Probe (Wait-InternetHttp -Targets @($good) -TimeoutSec 4) 'The original waiter changed behavior without an adapter.'
    Assert-Probe ($script:genericCalls -eq 2) 'The generic waiter should require its existing two successful probes.'
    Write-Output 'PASS: interface-bound IPv4 and source selection, portal/status/body rejection, and consecutive direct probes.'
    $nameTarget=@{url=('http://campus-check.invalid:'+$fixture.Port+'/check');status=200;body='verified'}
    Assert-Probe (Test-CampusDirectInternet 'Fixture DNS' @($nameTarget) 1800) 'The adapter-specific DNS alias did not reach the real HTTP fixture.'
    $before=$fixture.Requests
    foreach ($mode in 'wrong-id','unrelated','fake','malformed') {
        $resolver.Mode=$mode
        Assert-Probe (-not (Test-CampusDirectInternet 'Fixture DNS' @($nameTarget) 900)) ('Unexpected DNS reply authorized connectivity: '+$mode)
    }
    $resolver.Mode='alias'
    $fixture.Reply="HTTP/1.1 302 Found`r`nLocation: /login`r`nContent-Length: 0`r`n`r`n"
    Assert-Probe (-not (Test-CampusDirectInternet 'Fixture DNS' @($nameTarget) 900)) 'A valid adapter DNS result bypassed the captive portal check.'
    Assert-Probe ($resolver.Requests -ge 6 -and $fixture.Requests -eq $before+1) 'Invalid lookup data reached the HTTP service.'
    Write-Output 'PASS: actual bound UDP DNS and TCP HTTP, including aliases, fake addresses, unrelated/malformed answers and portal handling.'
} finally { $resolver.Dispose(); $fixture.Dispose() }
