using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Threading;

namespace CampusRecovery {
    public sealed class InterfaceSnapshot {
        public string Signature = "missing";
        public int Index;
        public IPAddress[] Sources = new IPAddress[0];
        public IPEndPoint[] Servers = new IPEndPoint[0];
        public bool Tun;
        internal readonly HashSet<IPAddress> Local = new HashSet<IPAddress>();
    }
    public static class InterfaceHttpProbe {
        const int MaxBody = 4096;
        const int MaxHeaders = 16384;
        // Winsock IP_UNICAST_IF takes an IPv4 interface index in network byte order.
        const SocketOptionName UnicastInterface = (SocketOptionName)31;

        static void BindInterface(Socket socket, IPAddress source, int index) {
            socket.SetSocketOption(SocketOptionLevel.IP, UnicastInterface, IPAddress.HostToNetworkOrder(index));
            socket.Bind(new IPEndPoint(source, 0));
        }

        static bool UsableAddress(IPAddress address, IPAddress source, HashSet<IPAddress> local) {
            if (address.AddressFamily != AddressFamily.InterNetwork) return false;
            byte[] bytes = address.GetAddressBytes();
            // A TUN fake-IP from the benchmarking range only works through that TUN.
            return bytes[0] != 0 && bytes[0] < 224 && !(bytes[0] == 198 && (bytes[1] == 18 || bytes[1] == 19)) &&
                (IPAddress.IsLoopback(source) || (!IPAddress.IsLoopback(address) && !local.Contains(address)));
        }

        static int Word(byte[] packet, int offset, int end) {
            if (offset < 0 || offset + 2 > end) throw new InvalidDataException();
            return (packet[offset] << 8) | packet[offset + 1];
        }

        static string DnsName(byte[] packet, ref int offset, int end) {
            var name = new StringBuilder();
            int p = offset, resume = -1;
            for (int step = 0; step < 128 && p < end; step++) {
                int n = packet[p++];
                if (n == 0) { offset = resume < 0 ? p : resume; return name.ToString(); }
                if ((n & 192) == 192) {
                    if (p >= end) break;
                    int next = ((n & 63) << 8) | packet[p++];
                    if (next >= p - 2) break;
                    if (resume < 0) resume = p;
                    p = next;
                } else {
                    if (n > 63 || p + n > end || name.Length + n + 1 > 254) break;
                    if (name.Length > 0) name.Append('.');
                    name.Append(Encoding.ASCII.GetString(packet,p,n));
                    p += n;
                }
            }
            throw new InvalidDataException();
        }

        static void AddDnsAnswers(List<IPAddress> found, byte[] packet, int end, int id, string host) {
            if (end < 12 || Word(packet,0,end) != id || (Word(packet,2,end) & 0xfa0f) != 0x8000 ||
                Word(packet,4,end) != 1 || Word(packet,6,end) > 128) return;
            int p = 12;
            var names = StringComparer.OrdinalIgnoreCase;
            if (!names.Equals(DnsName(packet,ref p,end),host) || Word(packet,p,end) != 1 || Word(packet,p+2,end) != 1) return;
            p += 4;
            var aliases = new Dictionary<string,string>(names);
            var records = new List<KeyValuePair<string,IPAddress>>();
            for (int i = 0; i < Word(packet,6,end); i++) {
                string owner = DnsName(packet,ref p,end);
                int type = Word(packet,p,end), zone = Word(packet,p+2,end), length = Word(packet,p+8,end);
                p += 10;
                if (p + length > end) throw new InvalidDataException();
                if (zone == 1 && type == 5) {
                    int next = p;
                    string alias = DnsName(packet,ref next,end);
                    if (next != p + length) throw new InvalidDataException();
                    aliases[owner] = alias;
                } else if (zone == 1 && type == 1 && length == 4) {
                    records.Add(new KeyValuePair<string,IPAddress>(owner,new IPAddress(new byte[]{packet[p],packet[p+1],packet[p+2],packet[p+3]})));
                }
                p += length;
            }
            var seen = new HashSet<string>(names);
            while (seen.Add(host)) {
                string next;
                if (!aliases.TryGetValue(host,out next)) break;
                host = next;
            }
            foreach (var record in records) if (seen.Contains(record.Key) && !found.Contains(record.Value)) found.Add(record.Value);
        }

        static List<IPAddress> ResolveOnInterface(string host, IPEndPoint[] servers, IPAddress source, int index,
                                                   HashSet<IPAddress> local, Stopwatch elapsed, int timeout) {
            var found = new List<IPAddress>();
            IPAddress literal;
            if (IPAddress.TryParse(host,out literal)) { if (UsableAddress(literal,source,local)) found.Add(literal); return found; }
            host = host.TrimEnd('.');
            var query = new List<byte>(new byte[12]);
            byte[] nonce = new byte[2];
            using (var rng = RandomNumberGenerator.Create()) { rng.GetBytes(nonce); }
            query[0]=nonce[0]; query[1]=nonce[1]; query[2]=1; query[5]=1;
            foreach (string label in host.Split('.')) {
                if (label.Length == 0 || label.Length > 63 || query.Count > 266) return found;
                query.Add((byte)label.Length); query.AddRange(Encoding.ASCII.GetBytes(label));
            }
            query.AddRange(new byte[]{0,0,1,0,1});
            // A connected UDP socket selects one configured resolver and accepts replies only from it.
            foreach (var server in servers ?? new IPEndPoint[0]) {
                int budget = Math.Min(Math.Max(100,timeout/5),timeout/2 - (int)elapsed.ElapsedMilliseconds);
                if (budget <= 0) break;
                if (!UsableAddress(server.Address,source,local)) continue;
                try {
                    using (var dns = new Socket(AddressFamily.InterNetwork,SocketType.Dgram,ProtocolType.Udp)) {
                        dns.ReceiveTimeout=budget; dns.SendTimeout=budget;
                        BindInterface(dns,source,index); dns.Connect(server);
                        dns.Send(query.ToArray());
                        byte[] reply = new byte[4096];
                        int size = dns.Receive(reply);
                        AddDnsAnswers(found,reply,size,(nonce[0]<<8)|nonce[1],host);
                    }
                    found.RemoveAll(delegate(IPAddress a){ return !UsableAddress(a,source,local); });
                    if (found.Count > 0) return found;
                } catch (SocketException) { } catch (IOException) { }
            }
            // Keeps hosts-file and Windows-only DNS configurations usable when the adapter has no answering resolver.
            int remaining = timeout - (int)elapsed.ElapsedMilliseconds;
            if (remaining > 0) {
                var lookup = Dns.GetHostAddressesAsync(host);
                if (lookup.Wait(remaining)) foreach (var a in lookup.Result)
                    if (UsableAddress(a,source,local) && !found.Contains(a)) found.Add(a);
            }
            return found;
        }

        static string Line(Stream stream, ref int budget) {
            var line = new StringBuilder();
            while (--budget >= 0) {
                int c = stream.ReadByte();
                if (c < 0) throw new EndOfStreamException();
                if (c == 10) return line.ToString().TrimEnd('\r');
                line.Append((char)c);
            }
            throw new InvalidDataException();
        }

        static bool CopyBody(Stream source, MemoryStream body, long length) {
            if (length < 0 || length > MaxBody - body.Length) return false;
            byte[] buffer = new byte[512];
            while (length > 0) {
                int n = source.Read(buffer, 0, (int)Math.Min(length, buffer.Length));
                if (n <= 0) return false;
                body.Write(buffer, 0, n);
                length -= n;
            }
            return true;
        }

        static bool Response(Stream stream, int status, string expected) {
            int budget = MaxHeaders;
            var parts = Line(stream, ref budget).Split(new char[]{' '}, StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length < 2 || (parts[0] != "HTTP/1.0" && parts[0] != "HTTP/1.1") ||
                parts[1] != status.ToString(CultureInfo.InvariantCulture)) return false;
            long length = -1;
            bool chunked = false;
            string header;
            while ((header = Line(stream, ref budget)).Length != 0) {
                int colon = header.IndexOf(':');
                if (colon <= 0) return false;
                string key = header.Substring(0, colon).Trim();
                string value = header.Substring(colon+1).Trim();
                if (key.Equals("Content-Length", StringComparison.OrdinalIgnoreCase)) {
                    if (length >= 0 || !Int64.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out length) || length > MaxBody) return false;
                } else if (key.Equals("Transfer-Encoding", StringComparison.OrdinalIgnoreCase)) {
                    if (chunked || !value.Equals("chunked", StringComparison.OrdinalIgnoreCase)) return false;
                    chunked = true;
                } else if (key.Equals("Content-Encoding", StringComparison.OrdinalIgnoreCase) && !value.Equals("identity", StringComparison.OrdinalIgnoreCase)) return false;
            }
            if (chunked && length >= 0) return false;
            using (var body = new MemoryStream()) {
                if (chunked) {
                    while (true) {
                        string size = Line(stream, ref budget).Split(';')[0];
                        int n;
                        if (!Int32.TryParse(size, NumberStyles.AllowHexSpecifier, CultureInfo.InvariantCulture, out n) || n < 0) return false;
                        if (n == 0) break;
                        if (!CopyBody(stream, body, n) || Line(stream, ref budget).Length != 0) return false;
                    }
                } else if (length >= 0) {
                    if (!CopyBody(stream, body, length)) return false;
                } else {
                    var buffer = new byte[512];
                    int n;
                    while ((n = stream.Read(buffer, 0, buffer.Length)) > 0) {
                        if (body.Length + n > MaxBody) return false;
                        body.Write(buffer, 0, n);
                    }
                }
                body.Position = 0;
                using (var reader = new StreamReader(body, new UTF8Encoding(false,true), true)) {
                    return String.Equals(reader.ReadToEnd(), expected, StringComparison.Ordinal);
                }
            }
        }

        static bool VerifyEndpoint(Uri target, int status, string expected, IPAddress source, IPAddress remote, int index, int timeout) {
            using (var socket = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp))
            using (var timer = new Timer(delegate { try { socket.Close(); } catch (ObjectDisposedException) {} }, null, timeout, Timeout.Infinite)) {
                BindInterface(socket,source,index);
                socket.Connect(new IPEndPoint(remote, target.Port));
                using (var network = new NetworkStream(socket)) {
                    SslStream tls = null;
                    try {
                        Stream wire = network;
                        if (target.Scheme == Uri.UriSchemeHttps) {
                            tls = new SslStream(network, true);
                            tls.AuthenticateAsClient(target.IdnHost);
                            wire = tls;
                        }
                        string host = target.IdnHost + (target.IsDefaultPort ? "" : ":" + target.Port.ToString(CultureInfo.InvariantCulture));
                        byte[] request = Encoding.ASCII.GetBytes("GET " + target.PathAndQuery + " HTTP/1.1\r\nHost: " + host +
                            "\r\nConnection: close\r\nAccept-Encoding: identity\r\nCache-Control: no-cache\r\n\r\n");
                        wire.Write(request, 0, request.Length);
                        using (var buffered = new BufferedStream(wire, 4096)) { return Response(buffered, status, expected); }
                    } finally { if (tls != null) tls.Dispose(); }
                }
            }
        }

        public static InterfaceSnapshot Snapshot(string name) {
            var state = new InterfaceSnapshot();
            foreach (var card in NetworkInterface.GetAllNetworkInterfaces()) {
                bool up = card.OperationalStatus == OperationalStatus.Up;
                if (up && (String.Equals(card.Description,"Clash Tunnel",StringComparison.OrdinalIgnoreCase) ||
                    String.Equals(card.Description,"Meta Tunnel",StringComparison.OrdinalIgnoreCase) ||
                    card.Description.StartsWith("Mihomo",StringComparison.OrdinalIgnoreCase))) state.Tun=true;
                if (!card.Supports(NetworkInterfaceComponent.IPv4)) continue;
                var props = card.GetIPProperties();
                var addresses = new List<IPAddress>();
                foreach (var ip in props.UnicastAddresses) {
                    state.Local.Add(ip.Address);
                    if (ip.Address.AddressFamily!=AddressFamily.InterNetwork || IPAddress.IsLoopback(ip.Address)) continue;
                    byte[] bytes=ip.Address.GetAddressBytes();
                    if (bytes[0]==0 || (bytes[0]==169 && bytes[1]==254)) continue;
                    if (ip.DuplicateAddressDetectionState==DuplicateAddressDetectionState.Preferred ||
                        ip.DuplicateAddressDetectionState==DuplicateAddressDetectionState.Deprecated) addresses.Add(ip.Address);
                }
                if (!String.Equals(card.Name,name,StringComparison.OrdinalIgnoreCase)) continue;
                var signature=new StringBuilder(card.Id).Append('|').Append(card.OperationalStatus);
                foreach (var ip in addresses) signature.Append('|').Append(ip);
                foreach (var gateway in props.GatewayAddresses) signature.Append('|').Append(gateway.Address);
                var dns = new List<IPEndPoint>();
                foreach (var ip in props.DnsAddresses) {
                    if (ip.AddressFamily==AddressFamily.InterNetwork) { dns.Add(new IPEndPoint(ip,53)); signature.Append('|').Append(ip); }
                }
                var ipv4=props.GetIPv4Properties();
                state.Signature=signature.Append('|').Append(ipv4==null?0:ipv4.Index).ToString();
                if (!up || ipv4==null || card.NetworkInterfaceType==NetworkInterfaceType.Loopback || card.NetworkInterfaceType==NetworkInterfaceType.Tunnel) continue;
                state.Index=ipv4.Index; state.Sources=addresses.ToArray(); state.Servers=dns.ToArray();
            }
            return state;
        }

        public static bool VerifyRouted(Uri target, int status, string expected, int timeout, IWebProxy proxy) {
            var request=(HttpWebRequest)WebRequest.Create(target);
            request.Proxy=proxy; request.AllowAutoRedirect=false; request.KeepAlive=false;
            request.Timeout=timeout; request.ReadWriteTimeout=timeout;
            request.CachePolicy=new System.Net.Cache.RequestCachePolicy(System.Net.Cache.RequestCacheLevel.BypassCache);
            try {
                using (var response=(HttpWebResponse)request.GetResponse())
                using (var reader=new StreamReader(response.GetResponseStream())) {
                    if ((int)response.StatusCode!=status || expected==null || expected.Length>512) return false;
                    char[] data=new char[expected.Length+1];
                    int count=reader.ReadBlock(data,0,data.Length);
                    return count==expected.Length && String.Equals(new string(data,0,count),expected,StringComparison.Ordinal);
                }
            } catch (WebException e) { if(e.Response!=null) e.Response.Close(); return false; }
            catch (IOException) { return false; }
            finally { request.Abort(); }
        }

        public static bool Verify(int index, IPAddress[] sources, IPEndPoint[] servers, Uri target, int status, string expected, int timeout) {
            return Verify(null,index,sources,servers,target,status,expected,timeout);
        }
        public static bool VerifySnapshot(InterfaceSnapshot state, Uri target, int status, string expected, int timeout) {
            return Verify(state,state.Index,state.Sources,state.Servers,target,status,expected,timeout);
        }
        static bool Verify(InterfaceSnapshot state, int index, IPAddress[] sources, IPEndPoint[] servers, Uri target, int status, string expected, int timeout) {
            if (index <= 0 || sources == null || sources.Length == 0 || timeout <= 0 || expected == null || expected.Length > 512 ||
                status < 200 || status >= 300 || !target.IsAbsoluteUri || target.UserInfo.Length != 0 ||
                (target.Scheme != Uri.UriSchemeHttp && target.Scheme != Uri.UriSchemeHttps)) return false;
            var timer = Stopwatch.StartNew();
            var localAddresses = state==null ? new HashSet<IPAddress>() : state.Local;
            var selectedAddresses = state==null ? new HashSet<IPAddress>() : new HashSet<IPAddress>(sources);
            if (state==null) foreach (var card in NetworkInterface.GetAllNetworkInterfaces()) {
                if (!card.Supports(NetworkInterfaceComponent.IPv4)) continue;
                var properties = card.GetIPProperties();
                var ipv4 = properties.GetIPv4Properties();
                foreach (var unicast in properties.UnicastAddresses) {
                    localAddresses.Add(unicast.Address);
                    if (ipv4 != null && ipv4.Index == index && card.OperationalStatus == OperationalStatus.Up)
                        selectedAddresses.Add(unicast.Address);
                }
            }
            if (selectedAddresses.Count == 0) return false;
            foreach (var source in sources) {
                if (source.AddressFamily != AddressFamily.InterNetwork || !selectedAddresses.Contains(source)) continue;
                var remotes = ResolveOnInterface(target.IdnHost,servers,source,index,localAddresses,timer,timeout);
                for (int address = 0; address < remotes.Count; address++) {
                    int remaining = timeout - (int)timer.ElapsedMilliseconds;
                    if (remaining <= 0) return false;
                    int budget = address + 1 < remotes.Count ? Math.Min(remaining,Math.Max(250,remaining*2/3)) : remaining;
                    try { if (VerifyEndpoint(target, status, expected, source, remotes[address], index, budget)) return true; }
                    catch (IOException) {} catch (SocketException) {} catch (ObjectDisposedException) {} catch (System.Security.Authentication.AuthenticationException) {}
                }
            }
            return false;
        }
    }
}
