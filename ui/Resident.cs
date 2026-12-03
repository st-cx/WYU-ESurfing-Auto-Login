using System;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Net;
using System.Net.NetworkInformation;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using Microsoft.Win32.SafeHandles;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Runtime.Serialization.Json;

[assembly: AssemblyVersion("1.9.1.0")]
[assembly: AssemblyFileVersion("1.9.1.0")]
namespace CampusRecovery {
    public sealed class WorkerChannel {
        [DllImport("kernel32.dll",SetLastError=true)]
        static extern bool GetNamedPipeServerProcessId(SafePipeHandle pipe,out uint pid);
        [DllImport("kernel32.dll",SetLastError=true)]
        static extern bool GetNamedPipeClientProcessId(SafePipeHandle pipe,out uint pid);
        readonly NamedPipeClientStream pipe;
        readonly ManualResetEvent acknowledged=new ManualResetEvent(false);
        volatile bool complete;
        WorkerChannel(NamedPipeClientStream client) { pipe=client; }
        internal static NamedPipeServerStream Listen(string name) {
            var acl=new PipeSecurity();
            acl.SetAccessRuleProtection(true,false);
            acl.AddAccessRule(new PipeAccessRule(new SecurityIdentifier(WellKnownSidType.NetworkSid,null),PipeAccessRights.FullControl,AccessControlType.Deny));
            using (var identity=WindowsIdentity.GetCurrent())
                acl.AddAccessRule(new PipeAccessRule(identity.User,PipeAccessRights.FullControl,AccessControlType.Allow));
            return new NamedPipeServerStream(name,PipeDirection.InOut,1,PipeTransmissionMode.Byte,PipeOptions.Asynchronous,4096,4096,acl);
        }
        internal static bool FromChild(NamedPipeServerStream server,int expected) {
            uint peer;
            return GetNamedPipeClientProcessId(server.SafePipeHandle,out peer) && peer==(uint)expected;
        }
        public static WorkerChannel Connect(string token,int parent) {
            Guid id;
            if (parent<=0 || !Guid.TryParseExact(token,"N",out id)) throw new ArgumentException("Invalid resident identity");
            var client=new NamedPipeClientStream(".","CampusNet-"+token,PipeDirection.InOut,PipeOptions.Asynchronous);
            try {
                client.Connect(10000);
                uint peer;
                if (!GetNamedPipeServerProcessId(client.SafePipeHandle,out peer) || peer!=(uint)parent) throw new IOException("Unexpected resident identity");
                var channel=new WorkerChannel(client);
                var listener=new Thread(channel.WatchParent); listener.IsBackground=true; listener.Start();
                return channel;
            } catch { client.Dispose(); throw; }
        }
        void WatchParent() {
            try {
                using (var reader=new StreamReader(pipe,Encoding.UTF8,false,1024,true)) {
                    string message;
                    while ((message=reader.ReadLine())!=null) {
                        if (message=="wake") StatusTray.RequestWake();
                        else if (message=="received") acknowledged.Set();
                    }
                }
            } catch(IOException) {} catch(ObjectDisposedException) {}
            acknowledged.Set();
            if (!complete && !Environment.HasShutdownStarted) Environment.Exit(0);
        }
        public void SendPlan(string json) {
            complete=true;
            using (var writer=new StreamWriter(pipe,new UTF8Encoding(false),1024,true)) writer.WriteLine(json);
            acknowledged.WaitOne(5000);
        }
    }
    public sealed class CheckTarget {
        public string Url { get; set; }
        public string Body { get; set; }
        public int Status { get; set; }
    }
    // Supplied by a successful worker pass; never contains account records or controller credentials.
    public sealed class IdlePlan {
        public string Phase { get; set; }
        public string Adapter { get; set; }
        public string Signature { get; set; }
        public int Interval { get; set; }
        public int Timeout { get; set; }
        public CheckTarget[] Targets { get; set; }
        public bool ProxyEnabled { get; set; }
        public long VergeStamp { get; set; }
        public string VergeExe { get; set; }
        public int GuiPid { get; set; }
        public bool Proxy { get; set; }
        public bool Pac { get; set; }
        public bool Tun { get; set; }
        public bool TunObserved { get; set; }
        public int Port { get; set; }
        public int ProxyReviewSeconds { get; set; }
        public bool ForwardingAtHandoff { get; set; }
        public bool TunAtHandoff { get; set; }

        bool MatchesResponse(InterfaceSnapshot card, IWebProxy proxy) {
            foreach (var target in Targets) {
                try {
                    var uri=new Uri(target.Url);
                    if (proxy==null ? InterfaceHttpProbe.VerifySnapshot(card,uri,target.Status,target.Body,Timeout)
                                    : InterfaceHttpProbe.VerifyRouted(uri,target.Status,target.Body,Timeout,proxy)) return true;
                } catch (Exception error) { Trace.WriteLine(error.GetType().Name); }
            }
            return false;
        }
        bool GuiUnchanged() {
            if (GuiPid>0) {
                try { using (var p=Process.GetProcessById(GuiPid)) return !p.HasExited && p.ProcessName.Equals("clash-verge",StringComparison.OrdinalIgnoreCase); }
                catch (ArgumentException) { return false; }
            }
            return true;
        }
        internal bool Healthy(InterfaceSnapshot card) {
            if (!String.Equals(Signature,card.Signature,StringComparison.Ordinal)) return false;
            if (Phase!="online" && Phase!="proxy-wait") return true;
            if (!MatchesResponse(card,null)) return false;
            if (Phase=="proxy-wait" && ProxyReviewSeconds==0) return true;
            if (!ProxyEnabled || String.IsNullOrEmpty(VergeExe) || (!Proxy && !Tun)) return true;
            if (!GuiUnchanged()) return false;
            bool forwards=ProxyForwards(card);
            return Phase=="proxy-wait" ? forwards==ForwardingAtHandoff : forwards;
        }
        bool ProxyForwards(InterfaceSnapshot card) {
            if (!Proxy) {
                if (Phase=="proxy-wait" && !ForwardingAtHandoff && !TunAtHandoff && !card.Tun) return false;
                if (TunObserved && !card.Tun) return false;
                foreach (var target in Targets)
                    if (InterfaceHttpProbe.VerifyRouted(new Uri(target.Url),target.Status,target.Body,Timeout,null)) return true;
                return false;
            }
            var lan=LanProxy.Read();
            if ((lan.Flags & (Pac ? 4 : 2))==0) return false;
            int port=Pac ? Port : LanProxy.HttpPort(lan.Server);
            return port>0 && MatchesResponse(card,new WebProxy("http://127.0.0.1:"+port));
        }
    }

    internal static class Resident {
        static readonly string Root=AppDomain.CurrentDomain.BaseDirectory;
        static readonly string[] SettingsFiles={"config.json","campus-settings.json","default-account.txt","alternate-credential.xml"};
        static readonly string VergeSettings=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
            @"io.github.clash-verge-rev.clash-verge-rev\verge.yaml");
        static readonly string LegacyJournal=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            @"CampusNetAuto\proxy-recovery.json");
        internal static readonly int Session=Process.GetCurrentProcess().SessionId;
        static readonly UTF8Encoding Utf8=new UTF8Encoding(false);
        static int lostEvents;

        static void Log(string message) {
            try {
                Directory.CreateDirectory(Path.Combine(Root,"logs"));
                File.AppendAllText(Path.Combine(Root,@"logs\watchdog.log"),DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss")+" "+message+Environment.NewLine,Utf8);
            } catch (IOException) { }
        }
        static void Commit(string file,string text) {
            string tmp=Path.Combine(Root,Guid.NewGuid().ToString("N")+".tmp");
            try { File.WriteAllText(tmp,text,Utf8); FileCommit.Replace(tmp,Path.Combine(Root,file)); }
            finally { if(File.Exists(tmp)) File.Delete(tmp); }
        }
        static void Changed(string name) {
            if (name==MonitorControl.FileName) { StatusTray.RequestWake(); return; }
            foreach (string file in SettingsFiles) if (String.Equals(name,file,StringComparison.OrdinalIgnoreCase)) {
                StatusTray.NotifyChange(); return;
            }
            if (name=="command.txt" || name=="adapter-recovery.txt" || name=="proxy-recovery.json") StatusTray.NotifyChange();
        }
        static long FileStamp(string path) { return File.GetLastWriteTimeUtc(path).Ticks; }
        static string SettingsStamp() {
            var stamp=new StringBuilder();
            foreach (string file in SettingsFiles) {
                var info=new FileInfo(Path.Combine(Root,file));
                if (info.Exists) stamp.Append(info.Length).Append(':').Append(info.LastWriteTimeUtc.Ticks);
                stamp.Append('|');
            }
            return stamp.ToString();
        }
        static bool HasWork(IdlePlan plan) {
            if (File.Exists(Path.Combine(Root,"command.txt")) || File.Exists(Path.Combine(Root,"adapter-recovery.txt"))) return true;
            if (plan.Phase!="online" && plan.ProxyReviewSeconds==0) return false;
            bool journal=File.Exists(Path.Combine(Root,"proxy-recovery.json")) || File.Exists(LegacyJournal);
            return plan.Phase=="online" ? journal : !journal;
        }
        static IdlePlan RunWorker(bool routine) {
            string script=Path.Combine(Root,"watchdog.ps1");
            string ps=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),@"WindowsPowerShell\v1.0\powershell.exe");
            string token=Guid.NewGuid().ToString("N");
            int parent; using (var self=Process.GetCurrentProcess()) parent=self.Id;
            var info=new ProcessStartInfo(ps,"-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \""+script+"\" -ResidentWorker -ResidentPipe "+token+" -ResidentParent "+parent+(routine?" -Routine":""));
            info.WorkingDirectory=Root; info.UseShellExecute=false; info.CreateNoWindow=true;
            using (var pipe=WorkerChannel.Listen("CampusNet-"+token))
            using (var child=new Process {StartInfo=info, EnableRaisingEvents=true}) {
                var workerExited = new TaskCompletionSource<bool>();
                child.Exited += delegate { workerExited.TrySetResult(true); };
                child.Start();
                try {
                    using (var cancelConnection = new CancellationTokenSource(30000)) {
                        var connection = pipe.WaitForConnectionAsync(cancelConnection.Token);
                        if (Task.WhenAny(connection, workerExited.Task).GetAwaiter().GetResult() == workerExited.Task)
                            cancelConnection.Cancel();
                        try { connection.GetAwaiter().GetResult(); }
                        catch (OperationCanceledException error) {
                            string reason = child.HasExited ? "Worker exited before connecting (" + child.ExitCode + ")" : "Worker connection timed out";
                            throw new IOException(reason, error);
                        }
                    }
                    if (!WorkerChannel.FromChild(pipe,child.Id)) throw new IOException("Unexpected worker identity");
                    using (var reader=new StreamReader(pipe,Utf8,false,1024,true))
                    using (var writer=new StreamWriter(pipe,Utf8,1024,true)) {
                        writer.AutoFlush=true;
                        var response=reader.ReadLineAsync();
                        using (var received=((IAsyncResult)response).AsyncWaitHandle) {
                            while (WaitHandle.WaitAny(new WaitHandle[]{received,StatusTray.Signal})==1) {
                                if (StatusTray.TakeWake()) { try { writer.WriteLine("wake"); } catch(IOException) {} }
                            }
                        }
                        string result=response.Result;
                        if (result==null) throw new InvalidDataException("worker did not return a plan");
                        writer.WriteLine("received");
                        if (!child.WaitForExit(10000) || child.ExitCode!=0) throw new InvalidDataException("worker did not exit normally");
                        IdlePlan plan;
                        using (var json=new MemoryStream(Utf8.GetBytes(result)))
                            plan=(IdlePlan)new DataContractJsonSerializer(typeof(IdlePlan)).ReadObject(json);
                        if (plan==null || (plan.Phase!="online" && plan.Phase!="away" && plan.Phase!="waiting" && plan.Phase!="paused" && plan.Phase!="proxy-wait") ||
                            String.IsNullOrEmpty(plan.Adapter) || plan.Targets==null) throw new InvalidDataException("invalid monitoring plan");
                        return plan;
                    }
                } finally { if (!child.HasExited) { child.Kill(); child.WaitForExit(); } }
            }
        }
        static void Run() {
            using (var watcher=new FileSystemWatcher(Root)) {
                watcher.NotifyFilter=NotifyFilters.FileName|NotifyFilters.LastWrite;
                watcher.Changed+=delegate(object s,FileSystemEventArgs e){ Changed(e.Name); };
                watcher.Created+=delegate(object s,FileSystemEventArgs e){ Changed(e.Name); };
                watcher.Deleted+=delegate(object s,FileSystemEventArgs e){ Changed(e.Name); };
                watcher.Renamed+=delegate(object s,RenamedEventArgs e){ Changed(e.OldName); Changed(e.Name); };
                watcher.Error+=delegate { Interlocked.Exchange(ref lostEvents,1); StatusTray.NotifyChange(); };
                watcher.EnableRaisingEvents=true;
                NetworkAddressChangedEventHandler changed=delegate { StatusTray.NotifyChange(); };
                NetworkChange.NetworkAddressChanged+=changed;
                try {
                    IdlePlan plan=null; bool routine=false;
                    long nextCheck=0, nextProxyReview=0; string fileStamp=""; int retrySeconds=3;
                    bool pauseAcknowledged=false;
                    var clock=Stopwatch.StartNew();
                    for (;;) {
                        try {
                            if (MonitorControl.IsPaused(Root) && !File.Exists(Path.Combine(Root,"adapter-recovery.txt"))) {
                                plan=null; routine=false;
                                if (!pauseAcknowledged) {
                                    if (!MonitorControl.AuthenticationIdle()) { StatusTray.Wait(300); continue; }
                                    Commit("status.txt","paused"+Environment.NewLine+MonitorControl.Instructions);
                                    Log("已暂停监测，等待手动恢复"); pauseAcknowledged=true;
                                }
                                StatusTray.Wait(60000); continue;
                            }
                            if (pauseAcknowledged) {
                                pauseAcknowledged=false; StatusTray.TakeWake(); Log("已恢复监测");
                            }
                            if (plan==null) {
                                fileStamp=SettingsStamp();
                                plan=RunWorker(routine); routine=plan.Phase=="online";
                                retrySeconds=3;
                                nextCheck=clock.ElapsedMilliseconds+1000L*Math.Max(1,plan.Interval);
                                int seconds=plan.ProxyReviewSeconds>0 ? Math.Min(plan.ProxyReviewSeconds,120) : 60;
                                nextProxyReview=clock.ElapsedMilliseconds+seconds*1000L;
                            }
                            if (plan.Phase=="paused" || MonitorControl.IsPaused(Root)) { plan=null; continue; }
                            bool verifyCore=plan.Phase=="proxy-wait" || (plan.Tun && !plan.Proxy && !plan.TunObserved);
                            long deadline=verifyCore?Math.Min(nextCheck,nextProxyReview):nextCheck;
                            int delay=(int)Math.Min(Int32.MaxValue,Math.Max(0,deadline-clock.ElapsedMilliseconds));
                            var before=DateTime.UtcNow;
                            if (fileStamp==SettingsStamp() && !HasWork(plan)) StatusTray.Wait(delay);
                            bool wake=StatusTray.TakeWake() || (DateTime.UtcNow-before).TotalMilliseconds>delay+12000.0;
                            bool edited=fileStamp!=SettingsStamp();
                            bool review=wake || Interlocked.Exchange(ref lostEvents,0)!=0 || edited ||
                                (verifyCore && clock.ElapsedMilliseconds>=nextProxyReview) ||
                                (plan.ProxyEnabled && plan.VergeStamp!=FileStamp(VergeSettings)) || HasWork(plan);
                            if (!review) {
                                var card=InterfaceHttpProbe.Snapshot(plan.Adapter);
                                review=card.Signature!=plan.Signature || (plan.ProxyReviewSeconds>0 && card.Tun!=plan.TunAtHandoff);
                                // Unrelated virtual-interface notifications do not multiply HTTP probes or postpone their deadline.
                                if (!review && clock.ElapsedMilliseconds>=nextCheck) {
                                    review=!plan.Healthy(card);
                                    nextCheck=clock.ElapsedMilliseconds+1000L*Math.Max(1,plan.Interval);
                                }
                            }
                            if (review) {
                                if (edited) Thread.Sleep(160); // Coalesce the create/write/rename notifications of one settings save.
                                routine=!wake && plan.Phase=="online"; plan=null;
                            }
                        } catch(Exception e) {
                            Log("监测检查将在 "+retrySeconds+" 秒后重试："+e.GetType().Name);
                            plan=null; StatusTray.Wait(retrySeconds*1000);
                            retrySeconds=Math.Min(retrySeconds*2,60);
                        }
                    }
                } finally { NetworkChange.NetworkAddressChanged-=changed; }
            }
        }
        static void RunSession(Action<Action> showTray) {
            // Start monitoring when the session exists. Explorer can finish loading after authentication.
            int pid; using (var self=Process.GetCurrentProcess()) pid=self.Id;
            Action<bool> receipt=delegate(bool shown) {
                try { Commit("ready.txt","1.9.1|"+pid+"|"+shown+"|"+DateTime.UtcNow.Ticks); }
                catch(Exception error) { Log("联网进程暂时无法写入就绪回执："+error.GetType().Name); }
            };
            receipt(false);
            StatusTray.StartAsync(showTray,receipt,delegate(Exception error) {
                Log("托盘尚未就绪，联网监测继续，稍后重新显示："+error.GetType().Name);
            });
            Run();
        }
        [STAThread]
        static int Main() {
            using (var single=new Mutex(false,@"Global\CampusNetWatchdogMutex")) {
                try { try { if (!single.WaitOne(0)) return 0; } catch(AbandonedMutexException) { }
                    Log("===== 校园网看门狗启动 v1.9.1 =====");
                    Commit("status.txt","check"+Environment.NewLine+"正在检查校园网连接");
                    RunSession(delegate(Action ready) { StatusTray.Show(Path.Combine(Root,"status.txt"),ready); });
                    return 0;
                } catch(Exception error) { Log("托盘监测启动异常："+error.GetType().Name); return 1; }
            }
        }
    }
}
