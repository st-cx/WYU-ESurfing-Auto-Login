using System;
using System.ComponentModel;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Threading;

// An off-screen HWND with its own message pump and WM_PRINTCLIENT rendering.
// The images are drawn from basic shapes; no user screenshots or vendor artwork are embedded.
public sealed class TianyiRefreshWindow : IDisposable {
    delegate IntPtr Procedure(IntPtr h,uint msg,IntPtr w,IntPtr l);
    [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)] struct WindowClass {
        public uint style; public Procedure proc; public int classExtra,windowExtra;
        public IntPtr module,icon,cursor,background; public string menu,name;
    }
    [StructLayout(LayoutKind.Sequential)] struct Msg {
        public IntPtr window; public uint message; public IntPtr w,l; public uint time; public int x,y; public uint privateData;
    }
    [DllImport("user32",CharSet=CharSet.Unicode,SetLastError=true)] static extern ushort RegisterClass(ref WindowClass c);
    [DllImport("user32",CharSet=CharSet.Unicode)] static extern bool UnregisterClass(string name,IntPtr module);
    [DllImport("user32",CharSet=CharSet.Unicode,SetLastError=true)] static extern IntPtr CreateWindowEx(int ext,string cls,string title,uint style,int x,int y,int width,int height,IntPtr parent,IntPtr menu,IntPtr module,IntPtr param);
    [DllImport("kernel32",CharSet=CharSet.Unicode)] static extern IntPtr GetModuleHandle(string name);
    [DllImport("user32",CharSet=CharSet.Unicode)] static extern IntPtr DefWindowProc(IntPtr h,uint msg,IntPtr w,IntPtr l);
    [DllImport("user32")] static extern int GetMessage(out Msg m,IntPtr h,uint first,uint last);
    [DllImport("user32",CharSet=CharSet.Unicode)] static extern IntPtr DispatchMessage(ref Msg m);
    [DllImport("user32")] static extern bool PostMessage(IntPtr h,uint msg,IntPtr w,IntPtr l);
    [DllImport("user32")] static extern bool ShowWindow(IntPtr h,int mode);
    [DllImport("user32")] static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32")] static extern void PostQuitMessage(int code);
    [DllImport("user32")] static extern IntPtr SetThreadDpiAwarenessContext(IntPtr context);
    readonly object gate=new object();
    readonly ManualResetEvent ready=new ManualResetEvent(false);
    readonly Thread thread;
    readonly Rectangle button;
    const string ClassName="wkeWebWindow";
    Procedure proc;
    Bitmap frame,next;
    int threshold,clicks,refreshes;
    bool pressed;
    Exception error;
    public IntPtr Handle {get;private set;}
    public int ClickCount {get {return Interlocked.CompareExchange(ref clicks,0,0);}}
    public int RefreshCount {get {return Interlocked.CompareExchange(ref refreshes,0,0);}}
    public Point LastClick {get;private set;}
    public bool Visible {get {return IsWindowVisible(Handle);}}
    public void Hide(){ShowWindow(Handle,0);}
    public TianyiRefreshWindow(Bitmap initialFrame,Rectangle refreshButton) {
        frame=new Bitmap(initialFrame); button=refreshButton;
        thread=new Thread(Run); thread.IsBackground=true;thread.Start();
        if(!ready.WaitOne(5000))throw new TimeoutException("Test window did not start.");
        if(error!=null)throw new InvalidOperationException("Test window could not start.",error);
    }
    public void SetFrame(Bitmap bitmap) {
        lock(gate){var old=frame;frame=new Bitmap(bitmap);old.Dispose();}
    }
    public void AfterRefresh(int count,Bitmap nextFrame) {
        lock(gate){if(next!=null)next.Dispose();next=new Bitmap(nextFrame);threshold=count;}
    }
    void Run() {
        IntPtr module=GetModuleHandle(null);bool registered=false;
        try {
            SetThreadDpiAwarenessContext((IntPtr)(-4)); proc=WndProc;
            WindowClass c=new WindowClass{proc=proc,module=module,name=ClassName};
            if(RegisterClass(ref c)==0)throw new Win32Exception(); registered=true;
            Handle=CreateWindowEx(0x08000080,ClassName,"",0x90000000,-25000,-25000,frame.Width,frame.Height,IntPtr.Zero,IntPtr.Zero,module,IntPtr.Zero);
            if(Handle==IntPtr.Zero)throw new Win32Exception();ready.Set();
            Msg m;while(GetMessage(out m,IntPtr.Zero,0,0)>0)DispatchMessage(ref m);
        } catch(Exception ex){error=ex;ready.Set();}
        finally{if(registered)UnregisterClass(ClassName,module);}
    }
    IntPtr WndProc(IntPtr h,uint msg,IntPtr w,IntPtr l) {
        if(msg==0x317||msg==0x318){
            using(var g=Graphics.FromHdc(w)){
                g.PageUnit=GraphicsUnit.Pixel;
                lock(gate)g.DrawImage(frame,new Rectangle(0,0,frame.Width,frame.Height),0,0,frame.Width,frame.Height,GraphicsUnit.Pixel);
            }
            return (IntPtr)1;
        }
        if(msg==0x201||msg==0x202){
            int packed=l.ToInt32();var point=new Point(packed&65535,(packed>>16)&65535);
            if(msg==0x201)pressed=button.Contains(point);
            else {
                LastClick=point;Interlocked.Increment(ref clicks);
                if(pressed&&button.Contains(point)){
                    int n=Interlocked.Increment(ref refreshes);
                    lock(gate){if(next!=null&&n>=threshold){frame.Dispose();frame=next;next=null;}}
                }
                pressed=false;
            }
            return IntPtr.Zero;
        }
        if(msg==2){PostQuitMessage(0);return IntPtr.Zero;}
        return DefWindowProc(h,msg,w,l);
    }
    public static Bitmap ErrorFrame(bool showRefresh) {
        var b=new Bitmap(533,914);
        using(var g=Graphics.FromImage(b))
        using(var brush=new SolidBrush(Color.FromArgb(40,151,30)))
        using(var pen=new Pen(brush,7))
        using(var type=new Font("Microsoft YaHei UI",18,GraphicsUnit.Pixel))
        using(var question=new Font("Arial",39,FontStyle.Bold,GraphicsUnit.Pixel)) {
            g.Clear(Color.White);g.SmoothingMode=SmoothingMode.AntiAlias;
            g.DrawString("网络检测未通过",type,Brushes.Black,195,535);
            if(showRefresh){
                g.DrawArc(pen,87,650,38,38,16,306);
                g.FillPolygon(brush,new[]{new Point(126,647),new Point(126,663),new Point(109,663)});
                g.DrawString("重新探测",type,brush,67,704);
            }
            g.FillEllipse(brush,242,645,48,48);
            g.DrawString("?",question,Brushes.White,253,646,StringFormat.GenericTypographic);
            g.DrawString("帮助指引",type,brush,226,704);
            using(var lens=new Pen(brush,6)){g.DrawEllipse(lens,404,648,35,35);}
            g.FillPolygon(brush,new[]{new Point(431,679),new Point(437,674),new Point(449,685),new Point(449,693),new Point(442,693)});
            g.DrawString("自助排障",type,brush,385,704);
        }
        return b;
    }
    public static Bitmap ConnectedFrame() {
        var b=new Bitmap(533,914);
        using(var g=Graphics.FromImage(b))
        using(var brush=new SolidBrush(Color.FromArgb(35,158,28)))
        using(var pen=new Pen(brush,3.3f))
        using(var fine=new Pen(brush,2))
        using(var type=new Font("Microsoft YaHei UI",18,GraphicsUnit.Pixel)){
            g.Clear(Color.White);g.SmoothingMode=SmoothingMode.AntiAlias;
            g.DrawBezier(pen,18,292,24,284,38,284,44,292);
            g.DrawBezier(pen,22,299,26,292,36,292,40,299);
            g.DrawBezier(pen,26,304,28,300,34,300,36,304);g.FillEllipse(brush,28,307,6,4);
            g.FillRectangle(brush,28,346,6,6);g.DrawEllipse(pen,18.5f,353,25,25);
            g.FillEllipse(brush,30,364,2.5f,3.5f);
            g.DrawEllipse(pen,18.5f,415.5f,25,25);g.DrawArc(fine,23,420,16.5f,18,138,268);
            g.DrawLine(fine,31,431,31,426);
            g.DrawString("已连接",type,Brushes.Black,60,286);
            g.DrawString("在线时长",type,Brushes.Black,60,351);
            g.DrawString("速率",type,Brushes.Black,60,417);
        }
        return b;
    }
    public void Dispose() {
        if(Handle!=IntPtr.Zero)PostMessage(Handle,0x10,IntPtr.Zero,IntPtr.Zero);
        if(!thread.Join(3000))throw new TimeoutException("Test window did not close.");
        frame.Dispose(); if(next!=null)next.Dispose();ready.Dispose();
    }
}
