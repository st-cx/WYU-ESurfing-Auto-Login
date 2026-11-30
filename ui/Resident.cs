using System;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Reflection;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Runtime.Serialization.Json;

[assembly: AssemblyVersion("1.8.0.0")]
[assembly: AssemblyFileVersion("1.8.0.0")]
namespace CampusRecovery {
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
        public int Port { get; set; }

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
            var list=Process.GetProcessesByName("clash-verge");
            try {
                foreach (var p in list) if (p.SessionId==Resident.Session &&
                    String.Equals(p.MainModule.FileName,VergeExe,StringComparison.OrdinalIgnoreCase)) return false;
                return true;
            } finally { foreach (var p in list) p.Dispose(); }
        }
        internal bool Healthy(InterfaceSnapshot card) {
            if (!String.Equals(Signature,card.Signature,StringComparison.Ordinal)) return false;
            if (Phase!="online") return true;
            if (!MatchesResponse(card,null)) return false;
            if (!ProxyEnabled || String.IsNullOrEmpty(VergeExe) || (!Proxy && !Tun)) return true;
            if (!GuiUnchanged()) return false;
            if (GuiPid==0) return true; // A routine check respects a manually closed GUI.
            if (Tun && !card.Tun) return false;
            if (!Proxy) {
                using (var tcp=new TcpClient()) return tcp.ConnectAsync(IPAddress.Loopback,Port).Wait(750) && tcp.Connected;
            }
            var lan=LanProxy.Read();
            if ((lan.Flags & (Pac ? 4 : 2))==0 || (!Pac && !Regex.IsMatch(lan.Server??"",
                @"(?:^|=)(?:127\.0\.0\.1|localhost|\[::1\]):"+Port+@"(?:;|$)",RegexOptions.IgnoreCase))) return false;
            return MatchesResponse(card,new WebProxy("http://127.0.0.1:"+Port));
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
            return File.Exists(Path.Combine(Root,"command.txt")) || File.Exists(Path.Combine(Root,"adapter-recovery.txt")) ||
                (plan.Phase=="online" && (File.Exists(Path.Combine(Root,"proxy-recovery.json")) || File.Exists(LegacyJournal)));
        }
        static IdlePlan RunWorker(bool routine) {
            string script=Path.Combine(Root,"watchdog.ps1");
            string ps=Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System),@"WindowsPowerShell\v1.0\powershell.exe");
            var info=new ProcessStartInfo(ps,"-NoLogo -NoProfile -NonInteractive -ExecutionPolicy Bypass -File \""+script+"\" -ResidentWorker"+(routine?" -Routine":""));
            info.WorkingDirectory=Root; info.UseShellExecute=false; info.CreateNoWindow=true;
            info.RedirectStandardInput=true; info.RedirectStandardOutput=true;
            using (var done=new ManualResetEvent(false))
            using (var child=new Process {StartInfo=info, EnableRaisingEvents=true}) {
                string result=null;
                child.OutputDataReceived+=delegate(object s,DataReceivedEventArgs e) {
                    if (e.Data!=null && e.Data.StartsWith("CAMPUS-IDLE ",StringComparison.Ordinal)) result=e.Data.Substring(12);
                };
                child.Exited+=delegate { done.Set(); };
                child.Start(); child.BeginOutputReadLine();
                while (WaitHandle.WaitAny(new WaitHandle[]{done,StatusTray.Signal})==1) {
                    if (StatusTray.TakeWake()) {
                        try { child.StandardInput.WriteLine("wake"); child.StandardInput.Flush(); } catch(IOException) { }
                    }
                }
                child.WaitForExit(); // also waits for the last asynchronous stdout event.
                if (child.ExitCode!=0 || result==null) throw new InvalidDataException("worker did not return a monitoring plan");
                IdlePlan plan;
                using (var json=new MemoryStream(Convert.FromBase64String(result)))
                    plan=(IdlePlan)new DataContractJsonSerializer(typeof(IdlePlan)).ReadObject(json);
                if (plan==null || (plan.Phase!="online" && plan.Phase!="away" && plan.Phase!="waiting") ||
                    String.IsNullOrEmpty(plan.Adapter) || plan.Targets==null) throw new InvalidDataException("invalid monitoring plan");
                return plan;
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
                    long nextCheck=0; string fileStamp="";
                    var clock=Stopwatch.StartNew();
                    for (;;) {
                        try {
                            if (plan==null) {
                                fileStamp=SettingsStamp();
                                plan=RunWorker(routine); routine=plan.Phase=="online";
                                nextCheck=clock.ElapsedMilliseconds+1000L*Math.Max(1,plan.Interval);
                            }
                            int delay=(int)Math.Min(Int32.MaxValue,Math.Max(0,nextCheck-clock.ElapsedMilliseconds));
                            var before=DateTime.UtcNow;
                            if (fileStamp==SettingsStamp() && !HasWork(plan)) StatusTray.Wait(delay);
                            bool wake=StatusTray.TakeWake() || (DateTime.UtcNow-before).TotalMilliseconds>delay+12000.0;
                            bool edited=fileStamp!=SettingsStamp();
                            bool review=wake || Interlocked.Exchange(ref lostEvents,0)!=0 || edited ||
                                (plan.ProxyEnabled && plan.VergeStamp!=FileStamp(VergeSettings)) || HasWork(plan);
                            if (!review) {
                                var card=InterfaceHttpProbe.Snapshot(plan.Adapter);
                                review=card.Signature!=plan.Signature || (plan.GuiPid>0 && plan.Tun && !card.Tun);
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
                            Log("监测检查稍后重试："+e.GetType().Name);
                            plan=null; StatusTray.Wait(3000);
                        }
                    }
                } finally { NetworkChange.NetworkAddressChanged-=changed; }
            }
        }
        [STAThread]
        static int Main() {
            using (var single=new Mutex(false,@"Global\CampusNetWatchdogMutex")) {
                try { try { if (!single.WaitOne(0)) return 0; } catch(AbandonedMutexException) { }
                    Log("===== 校园网看门狗启动 v1.8.0 =====");
                    Commit("status.txt","check"+Environment.NewLine+"正在检查校园网连接");
                    if (!StatusTray.Start(Path.Combine(Root,"status.txt"))) return 1;
                    using (var self=Process.GetCurrentProcess()) Commit("ready.txt","1.8.0|"+self.Id+"|True|"+DateTime.UtcNow.Ticks);
                    Run(); return 0;
                } catch(Exception error) { Log("托盘监测启动异常："+error.GetType().Name); return 1; }
            }
        }
    }
}
