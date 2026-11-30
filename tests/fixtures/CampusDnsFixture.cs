using System;
using System.Collections.Generic;
using System.Net;
using System.Net.Sockets;
using System.Threading;

// A loopback-only DNS fixture for campus-check.invalid. The HTTP server lives on 127.0.0.1.
public sealed class CampusDnsFixture : IDisposable {
    readonly UdpClient socket = new UdpClient(new IPEndPoint(IPAddress.Loopback,0));
    readonly Thread worker;
    public volatile string Mode = "alias";
    public int Requests;
    public IPEndPoint Endpoint { get { return (IPEndPoint)socket.Client.LocalEndPoint; } }
    public CampusDnsFixture() {
        worker = new Thread(Run); worker.IsBackground = true; worker.Start();
    }
    static void AddAddress(List<byte> reply,byte[] owner,byte[] ip) {
        reply.AddRange(owner);
        reply.AddRange(new byte[]{0,1,0,1,0,0,0,30,0,4});
        reply.AddRange(ip);
    }
    void Run() {
        try {
            while (true) {
                var sender = new IPEndPoint(IPAddress.Any,0);
                byte[] query = socket.Receive(ref sender);
                if (query.Length < 18) continue;
                Interlocked.Increment(ref Requests);
                var reply = new List<byte>(query);
                reply[2]=0x81; reply[3]=0x80;
                byte[] name = {192,12}, other = {3,99,100,110,192,12}, local={127,0,0,1};
                switch (Mode) {
                    case "alias":
                        reply[7]=2; reply.AddRange(name);
                        reply.AddRange(new byte[]{0,5,0,1,0,0,0,30,0,6}); reply.AddRange(other);
                        AddAddress(reply,other,local); break;
                    case "unrelated":
                        reply[7]=1; AddAddress(reply,other,local); break;
                    case "fake":
                        reply[7]=1; AddAddress(reply,name,new byte[]{198,18,0,4}); break;
                    case "wrong-id":
                        reply[0]^=1; reply[7]=1; AddAddress(reply,name,local); break;
                    case "malformed":
                        reply[7]=1; reply.AddRange(new byte[]{255,255}); break;
                }
                byte[] data=reply.ToArray(); socket.Send(data,data.Length,sender);
            }
        } catch (ObjectDisposedException) { } catch (SocketException) { }
    }
    public void Dispose() { socket.Close(); worker.Join(1000); }
}
