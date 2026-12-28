using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Threading;
using System.Windows.Automation;
using Microsoft.Win32;

namespace GlobalProtectorWiFi {
    public sealed class LoginProfile {
        public string Portal="", Username="", Password="";
        public bool Remember;
        public LoginProfile Copy(){return new LoginProfile{Portal=Portal,Username=Username,Password=Password,Remember=Remember};}
    }
    public static class LoginRules {
        public static string PortalKey(string text) {
            string value=(text??"").Trim(); Uri uri;
            if(!value.Contains("://"))value="https://"+value;
            if(!Uri.TryCreate(value,UriKind.Absolute,out uri) || uri.Scheme!="https" || String.IsNullOrEmpty(uri.Host) || !String.IsNullOrEmpty(uri.UserInfo) || uri.AbsolutePath!="/" || !String.IsNullOrEmpty(uri.Query) || !String.IsNullOrEmpty(uri.Fragment))throw new ArgumentException("VPN 门户地址格式不正确。");
            return uri.IdnHost.ToLowerInvariant()+(uri.IsDefaultPort?"":":"+uri.Port);
        }
        public static void Validate(LoginProfile profile) {
            if(profile==null || String.IsNullOrWhiteSpace(profile.Portal))throw new ArgumentException("请填写 VPN 门户地址。");
            PortalKey(profile.Portal);
            if(String.IsNullOrWhiteSpace(profile.Username) || profile.Username.Length>256)throw new ArgumentException("请填写账号。");
            if(String.IsNullOrWhiteSpace(profile.Password) || profile.Password.Length>1024)throw new ArgumentException("请填写密码。");
        }
        public static bool IsComplete(LoginProfile profile){try{Validate(profile);return true;}catch(ArgumentException){return false;}}
        public static bool PasswordLabelRecognized(string staticText,string fieldDescription) {
            string text=((staticText??"")+" "+(fieldDescription??"")).ToLowerInvariant();
            return text.Contains("password") || text.Contains("密码");
        }
        public static bool KnownNativeCredentialForm(string windowClass,string usernameId,string passwordId,string submitId) {
            return windowClass=="#32770" && usernameId=="1166" && passwordId=="1167" && submitId=="1168";
        }
        public static string Decide(bool trusted,bool portalMatches,bool blocked,int users,int passwords,bool submit,bool connect,bool allowConnect) {
            if(!trusted || !portalMatches || blocked)return "manual";
            if(passwords>0)return users==1 && passwords==1 && submit?"credentials":"manual";
            return connect && allowConnect?"connect":"wait";
        }
    }
    public static class CredentialVault {
        static readonly byte[] Entropy=Encoding.UTF8.GetBytes("GlobalProtectorWiFi.LoginProfile.v1");
        public static void Write(string path,LoginProfile profile) {
            byte[] plain=Encoding.UTF8.GetBytes(new System.Web.Script.Serialization.JavaScriptSerializer().Serialize(profile));
            try {byte[] encrypted=ProtectedData.Protect(plain,Entropy,DataProtectionScope.CurrentUser);Directory.CreateDirectory(Path.GetDirectoryName(path));File.WriteAllBytes(path,encrypted);}
            finally{Array.Clear(plain,0,plain.Length);}
        }
        public static LoginProfile Read(string path) {
            if(!File.Exists(path))return new LoginProfile();
            byte[] plain=ProtectedData.Unprotect(File.ReadAllBytes(path),Entropy,DataProtectionScope.CurrentUser);
            try{return new System.Web.Script.Serialization.JavaScriptSerializer().Deserialize<LoginProfile>(Encoding.UTF8.GetString(plain))??new LoginProfile();}
            finally{Array.Clear(plain,0,plain.Length);}
        }
        internal static string SavedPath {get{return Path.Combine(Program.Root,"login-profile.dpapi");}}
        internal static string HandoffPath(string id){Guid value;if(!Guid.TryParseExact(id,"D",out value))throw new ArgumentException("Invalid session ID.");return Path.Combine(Program.Root,"handoff-"+value.ToString("D")+".dpapi");}
        internal static string CreateHandoff(LoginProfile profile){string id=Guid.NewGuid().ToString("D");Write(HandoffPath(id),profile);return id;}
        internal static LoginProfile ConsumeHandoff(string id){string path=HandoffPath(id);try{return Read(path);}finally{if(File.Exists(path))File.Delete(path);}}
    }
    internal static class ClientIdentity {
        [DllImport("advapi32.dll",SetLastError=true)]static extern bool OpenProcessToken(IntPtr process,uint access,out IntPtr token);
        [DllImport("kernel32.dll")]static extern bool CloseHandle(IntPtr handle);
        internal static bool SameUser(Process process){IntPtr token=IntPtr.Zero;try{if(!OpenProcessToken(process.Handle,8,out token))return false;using(var user=new System.Security.Principal.WindowsIdentity(token))using(var current=System.Security.Principal.WindowsIdentity.GetCurrent())return user.User!=null && user.User.Equals(current.User);}catch{return false;}finally{if(token!=IntPtr.Zero)CloseHandle(token);}}
        internal static string ActivePortal(){using(var key=Registry.CurrentUser.OpenSubKey(@"Software\Palo Alto Networks\GlobalProtect\Settings")){return key==null?"":Convert.ToString(key.GetValue("LastUrl"));}}
        internal static string ClientPath() {
            using(var key=Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Services\PanGPS")) {
                string image=key==null?null:Convert.ToString(key.GetValue("ImagePath"));
                if(String.IsNullOrWhiteSpace(image))throw new InvalidOperationException("未找到 GlobalProtect。");
                image=Environment.ExpandEnvironmentVariables(image).Trim();
                if(image.StartsWith("\""))image=image.Split('"')[1];
                else {int end=image.IndexOf(".exe",StringComparison.OrdinalIgnoreCase);if(end<0)throw new InvalidOperationException("GlobalProtect 路径无效。");image=image.Substring(0,end+4);}
                string result=Path.Combine(Path.GetDirectoryName(image),"PanGPA.exe");
                if(!File.Exists(result))throw new InvalidOperationException("未找到 GlobalProtect 客户端。");return Path.GetFullPath(result);
            }
        }
        internal static bool Trusted(string path) {
            try {
                if(!String.Equals(Path.GetFullPath(path),ClientPath(),StringComparison.OrdinalIgnoreCase))return false;
                using(var cert=new X509Certificate2(X509Certificate.CreateFromSignedFile(path))) {
                    if(cert.Subject.IndexOf("O=Palo Alto Networks",StringComparison.OrdinalIgnoreCase)<0)return false;
                }
                return VerifySignature(path);
            }catch{return false;}
        }
        [StructLayout(LayoutKind.Sequential,CharSet=CharSet.Unicode)]struct FileInfo {public uint Size;[MarshalAs(UnmanagedType.LPWStr)]public string Path;public IntPtr Handle,Subject;}
        [StructLayout(LayoutKind.Sequential)]struct TrustData {public uint Size;public IntPtr Policy,Sip;public uint Ui,Revoke,Choice;public IntPtr File;public uint StateAction;public IntPtr State,Url;public uint Flags,Context;}
        [DllImport("wintrust.dll",ExactSpelling=true,PreserveSig=true)]static extern int WinVerifyTrust(IntPtr window,[In]ref Guid action,[In,Out]ref TrustData data);
        static bool VerifySignature(string path) {
            var file=new FileInfo {Size=(uint)Marshal.SizeOf(typeof(FileInfo)),Path=path};IntPtr pointer=Marshal.AllocHGlobal(Marshal.SizeOf(typeof(FileInfo)));
            var data=new TrustData {Size=(uint)Marshal.SizeOf(typeof(TrustData)),Ui=2,Choice=1,File=pointer,StateAction=1,Flags=0x1000};
            var action=new Guid("00AAC56B-CD44-11d0-8CC2-00C04FC295EE");
            try {Marshal.StructureToPtr(file,pointer,false);return WinVerifyTrust(new IntPtr(-1),ref action,ref data)==0;}
            finally {data.StateAction=2;WinVerifyTrust(new IntPtr(-1),ref action,ref data);Marshal.DestroyStructure(pointer,typeof(FileInfo));Marshal.FreeHGlobal(pointer);}
        }
    }
    internal static class LoginDiagnostics {
        internal static void Event(string stage,object data=null) {
            try{Directory.CreateDirectory(Program.Root);File.AppendAllText(Path.Combine(Program.Root,"login-diagnostic.jsonl"),new System.Web.Script.Serialization.JavaScriptSerializer().Serialize(new{Time=DateTime.Now.ToString("o"),Stage=stage,Data=data})+Environment.NewLine,Encoding.UTF8);}catch{}
        }
        internal static object Capture() {
            var profile=CredentialVault.Read(CredentialVault.SavedPath);
            try {
                bool portalMatch=false;try{portalMatch=LoginRules.PortalKey(profile.Portal)==LoginRules.PortalKey(ClientIdentity.ActivePortal());}catch{}
                var processes=new List<object>();
                foreach(var process in Process.GetProcessesByName("PanGPA"))using(process){
                    var windows=new List<object>();string path=process.MainModule.FileName;
                    foreach(AutomationElement root in AutomationElement.RootElement.FindAll(TreeScope.Children,new PropertyCondition(AutomationElement.ProcessIdProperty,process.Id))){
                        var elements=root.FindAll(TreeScope.Descendants,Condition.TrueCondition).Cast<AutomationElement>().ToArray();
                        string labels=String.Join(" ",elements.Where(x=>x.Current.ControlType==ControlType.Text).Select(x=>x.Current.Name));
                        windows.Add(new {Handle=root.Current.NativeWindowHandle,ClassName=root.Current.ClassName,Visible=!root.Current.IsOffscreen,Enabled=root.Current.IsEnabled,HasPasswordLabel=labels.Contains("密码") || labels.ToLowerInvariant().Contains("password"),HasCertificateLabel=labels.Contains("证书") || labels.ToLowerInvariant().Contains("certificate"),Elements=elements.Select(x=>new {Type=x.Current.ControlType.ProgrammaticName,Class=x.Current.ClassName,Id=x.Current.AutomationId,Enabled=x.Current.IsEnabled,Offscreen=x.Current.IsOffscreen,Password=x.Current.IsPassword,KnownName=new[]{"连接","Connect","登录","Login","确定","OK","继续","Continue","取消","Cancel","用户名","Username","密码","Password"}.Contains(x.Current.Name)?x.Current.Name:""}).ToArray()});
                    }
                    processes.Add(new{Pid=process.Id,SameSession=process.SessionId==Process.GetCurrentProcess().SessionId,SameUser=ClientIdentity.SameUser(process),Trusted=ClientIdentity.Trusted(path),Windows=windows});
                }
                return new {Time=DateTime.Now.ToString("o"),Admin=Program.Admin,ProfileComplete=LoginRules.IsComplete(profile),PortalMatches=portalMatch,Processes=processes};
            }finally{profile.Password="";}
        }
    }
    internal static class NativeLogin {
        const int LoginWindowWaitMinutes=5;
        static readonly string[] ConnectNames={"连接","Connect"};
        static readonly string[] SubmitNames={"连接","Connect","登录","Login","Sign In","Sign in","确定","OK"};
        static bool Match(string value,string[] choices){return choices.Any(x=>String.Equals((value??"").Trim(),x,StringComparison.OrdinalIgnoreCase));}
        static bool Visible(AutomationElement item){try{return item.Current.IsEnabled && !item.Current.IsOffscreen;}catch{return false;}}
        static bool PortalMatches(LoginProfile profile){try{return LoginRules.PortalKey(ClientIdentity.ActivePortal())==LoginRules.PortalKey(profile.Portal);}catch{return false;}}
        static string Label(AutomationElement item){
            var parts=new List<string>();
            try{parts.Add(item.Current.Name);parts.Add(item.Current.HelpText);var label=item.Current.LabeledBy;if(label!=null)parts.Add(label.Current.Name);}catch(ElementNotAvailableException){}
            return String.Join(" ",parts.Where(x=>!String.IsNullOrEmpty(x)));
        }
        static bool Warning(string text){string lower=text.ToLowerInvariant();return new[]{"验证码","动态密码","一次性","安全码","多因素","证书","代理","proxy","certificate","one-time","otp","saml","token","verification code","passcode","security code"," pin"}.Any(x=>lower.Contains(x));}
        internal static string Run(LoginProfile profile,bool allowConnect,CancellationToken cancel,Action<string> notice) {
            bool clicked=false,notified=false;int? boundPid=null;DateTime boundStart=DateTime.MinValue;string trustedPath=null;DateTime until=allowConnect?DateTime.UtcNow.AddMinutes(LoginWindowWaitMinutes):DateTime.MaxValue;var observed=new HashSet<string>();
            try {
                LoginRules.Validate(profile);
                LoginDiagnostics.Event("LOGIN_START",new{AllowConnect=allowConnect});
                while(DateTime.UtcNow<until) {
                    cancel.ThrowIfCancellationRequested();
                    if(!PortalMatches(profile)){LoginDiagnostics.Event("PORTAL_MISMATCH");return "自动登录未执行：当前 VPN 门户与登录设置不一致。";}
                    foreach(var process in Process.GetProcessesByName("PanGPA")) {
                        using(process) {
                            if(process.SessionId!=Process.GetCurrentProcess().SessionId || !ClientIdentity.SameUser(process))continue;
                            string path;try{path=process.MainModule.FileName;}catch{continue;}
                            DateTime started=process.StartTime.ToUniversalTime();
                            if(boundPid!=process.Id || boundStart!=started || !String.Equals(path,trustedPath,StringComparison.OrdinalIgnoreCase)) {
                                if(!ClientIdentity.Trusted(path))return "自动登录未执行：无法验证 GlobalProtect 程序签名。";
                                boundPid=process.Id;boundStart=started;trustedPath=path;
                                LoginDiagnostics.Event("CLIENT_VERIFIED",new{Pid=process.Id});
                            }
                            var roots=AutomationElement.RootElement.FindAll(TreeScope.Children,new PropertyCondition(AutomationElement.ProcessIdProperty,process.Id));
                            foreach(AutomationElement root in roots) {
                                if(!Visible(root))continue;
                                var all=root.FindAll(TreeScope.Descendants,Condition.TrueCondition).Cast<AutomationElement>().Where(Visible).ToArray();
                                bool web=all.Any(x=>x.Current.ControlType==ControlType.Document || x.Current.ClassName=="Internet Explorer_Server");
                                string text=(root.Current.Name??"")+" "+String.Join(" ",all.Where(x=>x.Current.ControlType==ControlType.Text).Select(x=>x.Current.Name));
                                bool blocked=web || Warning(text);
                                var edits=all.Where(x=>x.Current.ControlType==ControlType.Edit).ToArray();
                                var passwords=edits.Where(x=>x.Current.IsPassword).ToArray();
                                var users=edits.Where(x=>!x.Current.IsPassword).ToArray();
                                var buttons=all.Where(x=>x.Current.ControlType==ControlType.Button).ToArray();
                                var submissions=buttons.Where(x=>Match(x.Current.Name,SubmitNames)).ToArray();
                                var connections=buttons.Where(x=>Match(x.Current.Name,ConnectNames)).ToArray();
                                var submit=submissions.Length==1?submissions[0]:null;
                                var connect=connections.Length==1?connections[0]:null;
                                if(passwords.Length==0 && connect!=null && users.Length>0) {
                                    object portalValue;
                                    if(users.Length!=1 || !users[0].TryGetCurrentPattern(ValuePattern.Pattern,out portalValue))blocked=true;
                                    else {try{if(LoginRules.PortalKey(((ValuePattern)portalValue).Current.Value)!=LoginRules.PortalKey(profile.Portal))blocked=true;}catch{blocked=true;}}
                                }
                                bool knownNative=users.Length==1 && passwords.Length==1 && submit!=null && LoginRules.KnownNativeCredentialForm(root.Current.ClassName,users[0].Current.AutomationId,passwords[0].Current.AutomationId,submit.Current.AutomationId);
                                if(passwords.Length>0 && (Warning(Label(passwords[0])) || !knownNative && !LoginRules.PasswordLabelRecognized(text,Label(passwords[0]))))blocked=true;
                                if(users.Length==1 && Warning(Label(users[0])))blocked=true;
                                string decision=LoginRules.Decide(true,PortalMatches(profile),blocked,users.Length,passwords.Length,submit!=null,connect!=null,allowConnect && !clicked);
                                string signature=root.Current.NativeWindowHandle+":"+users.Length+":"+passwords.Length+":"+submissions.Length+":"+connections.Length+":"+blocked+":"+decision;
                                if(observed.Add(signature))LoginDiagnostics.Event("WINDOW",new{Handle=root.Current.NativeWindowHandle,Class=root.Current.ClassName,Web=web,Blocked=blocked,Users=users.Length,Passwords=passwords.Length,SubmitButtons=submissions.Length,ConnectButtons=connections.Length,Decision=decision});
                                if(decision=="manual") {
                                    if(!web && passwords.Length==0 && blocked){if(!notified){notice("请先在 GlobalProtect 中手动处理当前窗口；助手未提交凭据。");notified=true;}continue;}
                                    return "此窗口需手动处理；自动登录已停止。";
                                }
                                if(decision=="credentials") {
                                    if(users[0].Current.ProcessId!=process.Id || passwords[0].Current.ProcessId!=process.Id || submit.Current.ProcessId!=process.Id)return "登录控件不属于预期进程，未发送凭据。";
                                    object u,p,b;
                                    if(!users[0].TryGetCurrentPattern(ValuePattern.Pattern,out u) || !passwords[0].TryGetCurrentPattern(ValuePattern.Pattern,out p) || !submit.TryGetCurrentPattern(InvokePattern.Pattern,out b))return "登录窗口不支持安全填写，请手动登录。";
                                    if(((ValuePattern)u).Current.IsReadOnly || ((ValuePattern)p).Current.IsReadOnly)return "登录窗口不可编辑，请手动登录。";
                                    cancel.ThrowIfCancellationRequested();if(!PortalMatches(profile))return "VPN 门户已变化，未提交凭据。";
                                    LoginDiagnostics.Event("FILL_USERNAME");((ValuePattern)u).SetValue(profile.Username);cancel.ThrowIfCancellationRequested();
                                    if(!PortalMatches(profile))return "VPN 门户已变化，未填写密码。";
                                    LoginDiagnostics.Event("FILL_PASSWORD");((ValuePattern)p).SetValue(profile.Password);cancel.ThrowIfCancellationRequested();
                                    if(!PortalMatches(profile))return "VPN 门户已变化，未提交登录。";
                                    ((InvokePattern)b).Invoke();LoginDiagnostics.Event("LOGIN_SUBMITTED");return "已提交登录，等待 GlobalProtect 连接。";
                                }
                                if(decision=="connect") {object pattern;if(connect.TryGetCurrentPattern(InvokePattern.Pattern,out pattern)){cancel.ThrowIfCancellationRequested();((InvokePattern)pattern).Invoke();clicked=true;LoginDiagnostics.Event("CONNECT_CLICKED");}}
                            }
                        }
                    }
                    if(cancel.WaitHandle.WaitOne(600))cancel.ThrowIfCancellationRequested();
                }
                LoginDiagnostics.Event("WINDOW_TIMEOUT");return "已等待 "+LoginWindowWaitMinutes+" 分钟，尚未出现可自动填写的登录窗口。";
            }catch(OperationCanceledException){LoginDiagnostics.Event("LOGIN_CANCELLED");return "";}catch(Exception e){LoginDiagnostics.Event("LOGIN_EXCEPTION",new{Type=e.GetType().Name,HResult=e.HResult});return "自动登录失败："+e.GetType().Name+"。请查看登录诊断日志。";}
        }
    }

    public static class DisconnectRules {
        public static bool IsDisconnectControl(string name) {
            switch ((name ?? "").Trim().ToLowerInvariant()) {
                case "disconnect":
                case "disconnect vpn":
                case "断开":
                case "断开连接":
                case "断开 vpn 连接":
                case "中斷連線":
                    return true;
                default:
                    return false;
            }
        }
    }

    internal static class NativeDisconnect {
        // Use the official client's normal user action. A policy prompt is left
        // open for the user; the caller independently verifies that VPN is down.
        internal static int Request() {
            try {
                string path=ClientIdentity.ClientPath();
                if(!ClientIdentity.Trusted(path)) { LoginDiagnostics.Event("DISCONNECT_CLIENT_UNTRUSTED");return 2; }
                int session;
                using(var current=Process.GetCurrentProcess()) session=current.SessionId;
                using(var opener=Process.Start(path)) { }
                var deadline=Stopwatch.StartNew();
                while(deadline.Elapsed.TotalSeconds<8) {
                    foreach(var process in Process.GetProcessesByName("PanGPA"))using(process) {
                        if(process.SessionId!=session || !ClientIdentity.SameUser(process))continue;
                        string actual;
                        try { actual=process.MainModule.FileName; } catch { continue; }
                        if(!String.Equals(actual,path,StringComparison.OrdinalIgnoreCase))continue;
                        var roots=AutomationElement.RootElement.FindAll(TreeScope.Children,new PropertyCondition(AutomationElement.ProcessIdProperty,process.Id));
                        var buttons=new List<AutomationElement>();
                        var buttonKind=new PropertyCondition(AutomationElement.ControlTypeProperty,ControlType.Button);
                        foreach(AutomationElement root in roots) {
                            if(!root.Current.IsEnabled || root.Current.IsOffscreen)continue;
                            foreach(AutomationElement button in root.FindAll(TreeScope.Descendants,buttonKind)) {
                                if(button.Current.ProcessId==process.Id && button.Current.IsEnabled && !button.Current.IsOffscreen && DisconnectRules.IsDisconnectControl(button.Current.Name))
                                    buttons.Add(button);
                            }
                        }
                        if(buttons.Count!=1)continue;
                        object action;
                        if(!buttons[0].TryGetCurrentPattern(InvokePattern.Pattern,out action))continue;
                        ((InvokePattern)action).Invoke();
                        LoginDiagnostics.Event("DISCONNECT_CLICKED");
                        return 0;
                    }
                    Thread.Sleep(400);
                }
                LoginDiagnostics.Event("DISCONNECT_CONTROL_UNAVAILABLE");
                return 2;
            } catch(Exception e) {
                LoginDiagnostics.Event("DISCONNECT_EXCEPTION",new{Type=e.GetType().Name,HResult=e.HResult});
                return 2;
            }
        }
    }
}
