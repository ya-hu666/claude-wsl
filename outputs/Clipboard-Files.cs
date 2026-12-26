// Compiled by Windows PowerShell 5.1. This channel never reads clipboard text or images.
namespace ClaudeFilePaste
{
    using System;
    using System.Collections.Generic;
    using System.Diagnostics;
    using System.IO;
    using System.Linq;
    using System.Runtime.InteropServices;
    using System.Security.Cryptography;
    using System.Text;
    using System.Text.RegularExpressions;
    using System.Threading;
    using System.Threading.Tasks;
    using System.Web.Script.Serialization;
    using Microsoft.Win32.SafeHandles;

    public sealed class Batch
    {
        const string Version = "file-paste-1";
        const string DistroHome = @"\\wsl.localhost\Claude-WSL\home\claude";
        const string GuestHome = "/home/claude/";
        static readonly UTF8Encoding Utf8 = new UTF8Encoding(false, true);
        readonly byte[] buffer = new byte[1024 * 1024];
        readonly string[] sources;
        readonly bool cut;
        readonly List<Entry> list = new List<Entry>();
        public readonly string Id = DateTime.Now.ToString("yyyyMMdd-HHmmss") + "-" + Guid.NewGuid().ToString("N");
        public string[] Paths { get; private set; }
        public string Target { get; private set; }
        public long Bytes;
        public int Items;
        public volatile bool Cancel;
        public volatile bool DeliveringAttachment;
        public volatile string Phase = "正在确认粘贴位置";
        public Func<bool> StillActive = delegate { return true; };
        public Func<string, string, bool> AcceptTarget;
        string managerPrefix;

        sealed class Entry
        {
            public int Index;
            public string Source, Name, Hash;
            public bool Folder;
            public long Length, Modified;
            public ulong FileId;
            public uint Volume;
        }

        [StructLayout(LayoutKind.Sequential)]
        struct FileInfoNative
        {
            public uint Attributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME Created, Accessed, Updated;
            public uint Volume, SizeHigh, SizeLow, Links, IdHigh, IdLow;
        }
        [DllImport("kernel32.dll", SetLastError = true)]
        static extern bool GetFileInformationByHandle(SafeFileHandle file, out FileInfoNative info);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr security,
                                                uint disposition, uint flags, IntPtr template);
        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        struct StreamInfo
        {
            public long Size;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 296)] public string Name;
        }
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern IntPtr FindFirstStreamW(string file, int infoLevel, out StreamInfo data, int flags);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool FindNextStreamW(IntPtr handle, out StreamInfo data);
        [DllImport("kernel32.dll")] static extern bool FindClose(IntPtr handle);

        static void Check(bool ok, string reason)
        {
            if (!ok) throw new InvalidDataException(reason);
        }

        public Batch(string[] paths, bool move)
        {
            Check(paths != null && paths.Length > 0 && paths.Length <= 100000, "没有可粘贴的本地文件");
            sources = (string[])paths.Clone();
            cut = move;
        }

        void Active()
        {
            if (Cancel || !StillActive()) throw new OperationCanceledException();
        }

        static FileAttributes Attributes(string path)
        {
            FileAttributes a = File.GetAttributes(path);
            Check((a & (FileAttributes.ReparsePoint | FileAttributes.Offline | FileAttributes.Device |
                        (FileAttributes)0x440000)) == 0, "不支持链接或未下载的云端文件");
            return a;
        }

        // Do not lose alternate streams (including origin metadata) on a move.
        static void CheckStreams(string path, bool directory)
        {
            StreamInfo info;
            IntPtr handle = FindFirstStreamW(path, 0, out info, 0);
            if (handle == new IntPtr(-1))
            {
                Check(directory && Marshal.GetLastWin32Error() == 38, "无法确认文件的附加数据，原件保留");
                return;
            }
            try
            {
                do { Check(info.Name == "::$DATA", "含附加数据流，请改用复制"); }
                while (FindNextStreamW(handle, out info));
                Check(Marshal.GetLastWin32Error() == 38, "无法检查附加数据流");
            }
            finally { FindClose(handle); }
        }

        void Inspect(Entry e, bool again)
        {
            var a = Attributes(e.Source);
            Check(((a & FileAttributes.Directory) != 0) == e.Folder, "来源类型发生变化");
            if (cut)
            {
                Check((a & FileAttributes.Encrypted) == 0, "不能移动加密文件");
                CheckStreams(e.Source, e.Folder);
            }
            using (var h = CreateFile(e.Source, 0, 7, IntPtr.Zero, 3, 0x02200000, IntPtr.Zero))
            {
                FileInfoNative info = new FileInfoNative();
                Check(!h.IsInvalid && GetFileInformationByHandle(h, out info) &&
                      (info.Attributes & (uint)FileAttributes.ReparsePoint) == 0, "无法核对源文件身份");
                long length = ((long)info.SizeHigh << 32) | info.SizeLow;
                ulong id = ((ulong)info.IdHigh << 32) | info.IdLow;
                long time = ((long)info.Updated.dwHighDateTime << 32) | (uint)info.Updated.dwLowDateTime;
                if (again)
                    Check(e.FileId == id && e.Volume == info.Volume && e.Modified == time &&
                          e.Length == length, "复制期间原文件已更改");
                else
                {
                    e.FileId = id; e.Volume = info.Volume; e.Modified = time; e.Length = length;
                }
            }
        }

        static void CheckParents(string path, string stop)
        {
            for (string p = Path.GetDirectoryName(path); p != null; p = Path.GetDirectoryName(p))
            {
                Attributes(p);
                if (p.Equals(stop, StringComparison.OrdinalIgnoreCase)) return;
            }
            throw new InvalidDataException("路径不在预期目录内");
        }

        void Scan(string source, int index, string name)
        {
            Active();
            Check(!name.Any(c => c < 32 || c == 127) && Utf8.GetByteCount(name) <= 4096,
                  "文件名包含控制字符或路径过长");
            Entry e = new Entry { Source = source, Name = name, Index = index,
                                  Folder = (Attributes(source) & FileAttributes.Directory) != 0 };
            Inspect(e, false);
            list.Add(e);
            if (e.Folder)
                foreach (var child in Directory.EnumerateFileSystemEntries(source))
                    Scan(child, index, name + "/" + Path.GetFileName(child));
        }

        public void Prepare()
        {
            Phase = "正在检查文件";
            var selected = new HashSet<string>(sources, StringComparer.OrdinalIgnoreCase);
            Check(selected.Count == sources.Length, "不能重复选择同一文件");
            for (int i = 0; i < sources.Length; ++i)
            {
                string path = sources[i];
                Check(Regex.IsMatch(path, @"^[a-zA-Z]:\\[^\\]") && path.IndexOf(':', 2) < 0 &&
                      Path.GetFullPath(path) == path && Path.GetFileName(path).Length > 0 &&
                      new DriveInfo(path.Substring(0, 3)).DriveType == DriveType.Fixed,
                      "仅支持本地磁盘上的普通文件和文件夹");
                for (string parent = Path.GetDirectoryName(path); parent != null; parent = Path.GetDirectoryName(parent))
                    Check(!selected.Contains(parent), "不能同时选择文件及其父目录");
                CheckParents(path, Path.GetPathRoot(path));
                Scan(path, i, Path.GetFileName(path));
            }
        }

        static void Line(Stream stream, string value)
        {
            var bytes = Encoding.ASCII.GetBytes(value + "\n");
            stream.Write(bytes, 0, bytes.Length);
        }

        string Hash(string path, long length, Stream output)
        {
            using (var file = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read))
            using (var sha = SHA256.Create())
            {
                Check(file.Length == length, "文件大小发生变化");
                while (length > 0)
                {
                    Active();
                    int n = file.Read(buffer, 0, (int)Math.Min(buffer.Length, length));
                    Check(n > 0, "文件传输中断");
                    sha.TransformBlock(buffer, 0, n, null, 0);
                    if (output != null) { output.Write(buffer, 0, n); Interlocked.Add(ref Bytes, n); }
                    length -= n;
                }
                sha.TransformFinalBlock(buffer, 0, 0);
                return BitConverter.ToString(sha.Hash).Replace("-", "").ToLowerInvariant();
            }
        }

        public void Write(Stream stream)
        {
            Phase = "正在传输";
            Line(stream, Version + " " + Id + (cut ? " cut " : " copy ") + sources.Length);
            foreach (var e in list)
            {
                Active();
                Inspect(e, true);
                Line(stream, (e.Folder ? "D " : "F ") + e.Index + " " + (e.Folder ? 0 : e.Length) + " " +
                     Convert.ToBase64String(Utf8.GetBytes(e.Name)));
                if (!e.Folder)
                {
                    e.Hash = Hash(e.Source, e.Length, stream);
                    Line(stream, "H " + e.Hash);
                }
                Interlocked.Increment(ref Items);
            }
            Line(stream, "E");
            stream.Flush();
        }

        public void VerifySources()
        {
            Phase = "正在复核 Windows 原件";
            foreach (string path in sources) CheckParents(path, Path.GetPathRoot(path));
            foreach (var e in list)
            {
                Active();
                Inspect(e, true);
                if (!e.Folder) Check(Hash(e.Source, e.Length, null) == e.Hash, "原件已更改");
            }
            foreach (string path in sources) CheckParents(path, Path.GetPathRoot(path));
            var expected = new HashSet<string>(list.Select(e => e.Source), StringComparer.Ordinal);
            foreach (var e in list)
            {
                Active();
                Inspect(e, true);
                if (e.Folder) foreach (var child in Directory.EnumerateFileSystemEntries(e.Source))
                    Check(expected.Contains(child), "目录出现了新文件");
            }
        }

        public void VerifyDestination(string[] roots)
        {
            Phase = "正在核验 Linux 副本";
            Check(roots.Length == sources.Length && roots.Distinct().Count() == roots.Length, "目标清单不完整");
            var all = new HashSet<string>(StringComparer.Ordinal);
            var folders = new List<string>();
            foreach (var e in list)
            {
                Active();
                int slash = e.Name.IndexOf('/');
                string dest = roots[e.Index] + (slash < 0 ? "" : e.Name.Substring(slash).Replace('/', '\\'));
                Check(all.Add(dest), "重复的目标文件");
                Check(((Attributes(dest) & FileAttributes.Directory) != 0) == e.Folder, "文件类型不同");
                if (e.Folder) folders.Add(dest);
                else Check(Hash(dest, e.Length, null) == e.Hash, "文件内容校验失败");
            }
            foreach (var folder in folders)
                foreach (var entry in Directory.EnumerateFileSystemEntries(folder))
                    Check(all.Contains(entry), "目标目录不一致");
        }

        string[] MapPaths(string[] paths)
        {
            string prefix = managerPrefix ?? GuestHome + (Target == "desktop" ? "Desktop/" :
                            (cut ? "ClipboardFiles/" : "Downloads/Imports/") + Id + "/");
            Check(paths != null && paths.Length == sources.Length, "路径清单不完整");
            var roots = new string[paths.Length];
            for (int i = 0; i < paths.Length; ++i)
            {
                Check(paths[i].StartsWith(prefix, StringComparison.Ordinal), "目标目录不符");
                string leaf = paths[i].Substring(prefix.Length);
                Check(leaf.Length > 0 && leaf.IndexOfAny(Path.GetInvalidFileNameChars()) < 0 &&
                      !leaf.EndsWith(".") && !leaf.EndsWith(" "), "非法目标名称");
                string original = Path.GetFileName(sources[i]);
                int dot = original.LastIndexOf('.');
                if (dot < 1) dot = original.Length;
                Check(leaf == original || Regex.IsMatch(leaf, "^" +
                      Regex.Escape(original.Substring(0, dot)) + @" \([0-9]+\)" +
                      Regex.Escape(original.Substring(dot)) + "$"), "目标文件名不符");
                roots[i] = DistroHome + paths[i].Substring(GuestHome.Length - 1).Replace('/', '\\');
                if (cut) CheckParents(roots[i], DistroHome);
            }
            return roots;
        }

        public sealed class Reply
        {
            public string status { get; set; }
            public string id { get; set; }
            public string version { get; set; }
            public string target { get; set; }
            public string title { get; set; }
            public string folder { get; set; }
            public string[] paths { get; set; }
            public int? errno { get; set; }
        }

        Reply Read(Process peer, string status)
        {
            string line = peer.StandardOutput.ReadLine();
            Active();
            Check(line != null && line.Length < 8388608, "接收中断，请检查工作区连接和安装版本");
            var r = new JavaScriptSerializer { MaxJsonLength = 8388608 }.Deserialize<Reply>(line);
            Check(r != null, "无效的接收结果");
            if (r.status == "partial") throw new InvalidDataException("部分文件已保存，请核对目标目录。Windows 原件已保留");
            Check(r.status == status && (status == "ready" ? r.version == Version : r.id == Id),
                  r.errno == 28 ? "Linux 磁盘空间不足" :
                  status == "ready" ? "未识别可粘贴的位置，请检查当前窗口或输入状态" :
                  status == "delivered" ? "应用未接收文件，请检查保存位置" : "Linux 未确认完整保存");
            Active();
            return r;
        }

        public void Run(string gateway, string mode, string token)
        {
            Check(System.Net.IPAddress.Parse(gateway).AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork &&
                  Regex.IsMatch(mode, @"\A(trial|remote|terminal|gui)\z") &&
                  Regex.IsMatch(token, @"\A([a-f0-9]{32}|none)\z"), "无效的会话");
            using (var peer = new Process())
            {
                peer.StartInfo = new ProcessStartInfo {
                    FileName = Path.Combine(Environment.SystemDirectory, "wsl.exe"),
                    Arguments = "-d Claude-WSL -u root --cd / --exec /usr/local/sbin/claude-workspace run " +
                                System.Net.IPAddress.Parse(gateway) +
                                " /usr/local/libexec/claude-clipboard-files " + mode + " " + token,
                    UseShellExecute = false, CreateNoWindow = true, RedirectStandardInput = true,
                    RedirectStandardOutput = true, RedirectStandardError = true,
                    StandardOutputEncoding = Utf8, StandardErrorEncoding = Utf8
                };
                peer.StartInfo.EnvironmentVariables["WSL_UTF8"] = "1";
                peer.Start();
                var errors = peer.StandardError.ReadToEndAsync();
                using (var watchdog = new Timer(delegate {
                    if (Cancel) { try { if (!peer.HasExited) peer.Kill(); } catch (InvalidOperationException) { } }
                }, null, 200, 200))
                try
                {
                    var ready = Read(peer, "ready");
                    Target = ready.target;
                    Check(AcceptTarget(Target, ready.title), "目标窗口不匹配");
                    Check(new[] { "terminal", "manager", "attachment", "desktop" }.Contains(Target), "未知粘贴目标");
                    if (Target == "manager")
                    {
                        managerPrefix = ready.folder + "/";
                        Check(managerPrefix.StartsWith(GuestHome, StringComparison.Ordinal), "请选择主目录内的文件夹");
                        foreach (string part in ready.folder.Split('/').Skip(1))
                            Check(part.Length > 0 && part.IndexOfAny(Path.GetInvalidFileNameChars()) < 0 &&
                                  !part.EndsWith(".") && !part.EndsWith(" "), "目录名称无法核验");
                    }
                    Prepare();
                    Stream stream = peer.StandardInput.BaseStream;
                    Write(stream);
                    Read(peer, "staged");
                    Line(stream, "publish " + Id);
                    stream.Flush();
                    Reply saved = Read(peer, "stored");
                    string[] roots = MapPaths(saved.paths);
                    Paths = saved.paths;
                    if (cut) VerifyDestination(roots);
                    Active();
                    Phase = "正在粘贴";
                    // A web page may change its title in its paste handler. The
                    // guest still checks focus and title before offering the URIs.
                    DeliveringAttachment = Target == "attachment";
                    Line(stream, "deliver " + Id);
                    stream.Flush();
                    Read(peer, "delivered");
                    peer.StandardInput.Close();
                    Check(peer.WaitForExit(5000) && peer.ExitCode == 0 && errors.Wait(2000), "接收程序退出异常");
                    if (cut)
                    {
                        VerifyDestination(MapPaths(saved.paths));
                        VerifySources();
                    }
                    Active();
                }
                finally
                {
                    try { peer.StandardInput.Close(); } catch (IOException) { }
                    if (!peer.WaitForExit(2500)) peer.Kill();
                }
            }
        }
    }
}

namespace ClaudeFilePaste
{
    using System;
    using System.Diagnostics;
    using System.Drawing;
    using System.IO;
    using System.Linq;
    using System.Runtime.InteropServices;
    using System.Runtime.InteropServices.ComTypes;
    using System.Text;
    using System.Threading;
    using System.Threading.Tasks;
    using System.Windows.Forms;
    using ComData = System.Runtime.InteropServices.ComTypes.IDataObject;
    using Timer = System.Windows.Forms.Timer;

    static class Shell
    {
        [DllImport("ole32.dll")] static extern int OleGetClipboard(out ComData data);
        [DllImport("ole32.dll")] static extern void ReleaseStgMedium(ref STGMEDIUM medium);
        [DllImport("user32.dll")] public static extern uint GetClipboardSequenceNumber();
        [DllImport("user32.dll")] public static extern bool IsClipboardFormatAvailable(uint format);
        [DllImport("user32.dll")] static extern IntPtr GetClipboardOwner();
        [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr handle, out int pid);

        public static string Owner(IntPtr h)
        {
            int pid;
            if (h == IntPtr.Zero || GetWindowThreadProcessId(h, out pid) == 0) return "";
            using (Process p = Process.GetProcessById(pid)) return p.ProcessName.ToLowerInvariant();
        }

        public static ComData CutSource(System.Windows.Forms.IDataObject data)
        {
            using (var effect = data.GetData("Preferred DropEffect", false) as MemoryStream)
            {
                if (effect == null || effect.Length != 4 || BitConverter.ToUInt32(effect.ToArray(), 0) != 2)
                    return null;
            }
            ComData source;
            if (Owner(GetClipboardOwner()) != "explorer" || OleGetClipboard(out source) != 0 || source == null)
                throw new InvalidDataException("不能确认剪切来源，请在资源管理器中重新复制");
            return source;
        }

        // Only Explorer may remove the originals. Never follow a failure with
        // a local File.Delete, a second notification or a replay on restart.
        public static void Complete(ComData source)
        {
            foreach (string name in new[] { "Performed DropEffect", "Paste Succeeded" })
            {
                var format = new FORMATETC { cfFormat = unchecked((short)DataFormats.GetFormat(name).Id),
                    dwAspect = DVASPECT.DVASPECT_CONTENT, lindex = -1, tymed = TYMED.TYMED_HGLOBAL };
                var medium = new STGMEDIUM { tymed = TYMED.TYMED_HGLOBAL, unionmember = Marshal.AllocHGlobal(4) };
                try
                {
                    Marshal.WriteInt32(medium.unionmember, 2);
                    // Shell data objects can reject fRelease=false with E_NOTIMPL.
                    // After success only the receiver may release this HGLOBAL.
                    source.SetData(ref format, ref medium, true);
                }
                catch { ReleaseStgMedium(ref medium); throw; }
            }
        }
    }

    // This is a message-only window. No keyboard hook or clipboard content
    // inspection is needed to decide when the file shortcuts are relevant.
    public sealed class Host : NativeWindow, IDisposable
    {
        [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
        delegate void ForegroundChange(IntPtr hook, uint ev, IntPtr hwnd, int obj, int child, uint threadId, uint time);
        [DllImport("user32.dll")] static extern IntPtr SetWinEventHook(uint first, uint last, IntPtr module,
            ForegroundChange callback, uint processId, uint threadId, uint flags);
        [DllImport("user32.dll")] static extern bool UnhookWinEvent(IntPtr hook);
        [DllImport("user32.dll")] static extern bool AddClipboardFormatListener(IntPtr hwnd);
        [DllImport("user32.dll")] static extern bool RemoveClipboardFormatListener(IntPtr hwnd);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        static extern int GetWindowText(IntPtr window, StringBuilder text, int len);
        [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr window, int id, uint modifiers, uint key);
        [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr window, int id);
        const int Paste = 311, TerminalPaste = 312, Fallback = 313;
        static readonly uint XfceFiles = (uint)DataFormats.GetFormat("Claude-WSL.XfceFiles").Id;
        readonly string gateway, mode, token;
        readonly Thread thread;
        readonly Timer timer = new Timer();
        readonly NotifyIcon tray = new NotifyIcon();
        readonly Mutex gate = new Mutex(false, @"Local\ClaudeWSL-FilePaste");
        volatile bool stopped;
        bool owned, handling;
        IntPtr window;
        string title;
        uint sequence;
        DateTime started, hide;
        long lastBytes;
        DateTime lastProgress;
        Batch job;
        Task work;
        ComData source;
        string[] originals;
        string journal;

        public Host(string gateway, string mode, string token)
        {
            this.gateway = gateway;
            this.mode = mode;
            this.token = token;
            thread = new Thread(Loop) { IsBackground = true, Name = "Claude-WSL file paste" };
            thread.SetApartmentState(ApartmentState.STA);
            thread.Start();
        }

        void Loop()
        {
            IntPtr hook = IntPtr.Zero;
            ForegroundChange change = delegate { InvalidateTarget(); };
            try
            {
                Application.OleRequired();
                CreateHandle(new CreateParams { Caption = "Claude-WSL file paste", Parent = new IntPtr(-3) });
                // EVENT_SYSTEM_FOREGROUND, out of context. Release shortcuts as soon
                // as focus leaves the session, including a switch away and back.
                hook = SetWinEventHook(3, 3, IntPtr.Zero, change, 0, 0, 0);
                if (hook == IntPtr.Zero || !AddClipboardFormatListener(Handle)) return;
                tray.Icon = SystemIcons.Application;
                tray.Text = "Claude-WSL";
                tray.MouseClick += delegate { if (job != null) job.Cancel = true; };
                timer.Interval = 100;
                timer.Tick += delegate {
                    try { Tick(); }
                    catch (Exception) { Disarm(); if (job != null) job.Cancel = true; }
                };
                timer.Start();
                Application.Run();
            }
            finally
            {
                if (hook != IntPtr.Zero) UnhookWinEvent(hook);
                GC.KeepAlive(change);
                if (Handle != IntPtr.Zero) RemoveClipboardFormatListener(Handle);
                Disarm();
                if (owned) gate.ReleaseMutex();
                gate.Dispose();
                timer.Dispose();
                tray.Dispose();
                if (Handle != IntPtr.Zero) DestroyHandle();
            }
        }

        public void Dispose()
        {
            stopped = true;
            thread.Join(3500);
        }

        public static bool Matches(string mode, string token, string process, string caption)
        {
            if (mode == "terminal")
                return (process == "windowsterminal" || process == "conhost" || process == "openconsole") &&
                       caption.Contains("Claude-WSL [" + token + "]");
            if (mode == "remote")
                return process == "mstsc" && caption.StartsWith("Local-Desktop", StringComparison.OrdinalIgnoreCase);
            if (process != "msrdc" && process != "mstsc" && process != "wslg") return false;
            if (caption.StartsWith("Claude-WSL Desktop (Trial)", StringComparison.Ordinal)) return mode == "trial";
            return mode == "gui" && caption.Length > 0 &&
                   (caption.EndsWith(" (Claude-WSL)", StringComparison.Ordinal) ||
                    caption.EndsWith(" [Claude-WSL]", StringComparison.Ordinal));
        }

        static string Title(IntPtr handle)
        {
            var text = new StringBuilder(2048);
            GetWindowText(handle, text, text.Capacity);
            return text.ToString();
        }

        bool Active()
        {
            return !stopped && window != IntPtr.Zero && window == GetForegroundWindow() &&
                sequence == Shell.GetClipboardSequenceNumber() &&
                ((job != null && job.DeliveringAttachment) || title == Title(window));
        }

        void Disarm()
        {
            if (window == IntPtr.Zero) return;
            foreach (int id in new[] { Paste, TerminalPaste, Fallback }) UnregisterHotKey(Handle, id);
            window = IntPtr.Zero;
        }

        void InvalidateTarget()
        {
            if (job != null) job.Cancel = true;
            Disarm();
        }

        void Tick()
        {
            // Explorer can pump window messages during OLE calls.
            if (handling) return;
            if (job != null)
            {
                if (work.IsCompleted)
                {
                    handling = true;
                    try { Finish(); } finally { handling = false; }
                    return;
                }
                DateTime now = DateTime.UtcNow;
                long size = Interlocked.Read(ref job.Bytes);
                if (size != lastBytes) { lastProgress = now; lastBytes = size; }
                if (!Active() || (now - lastProgress).TotalMinutes > 5) job.Cancel = true;
                if ((now - started).TotalSeconds > 1.2)
                {
                    if (!tray.Visible) Notice("正在粘贴文件，单击托盘图标取消。");
                    tray.Text = String.Format("{0} · {1} 项 · {2:N1} MB · 单击取消", job.Phase, job.Items, size / 1048576.0);
                }
                return;
            }
            if (stopped) { Application.ExitThread(); return; }
            if (tray.Visible && DateTime.UtcNow >= hide) tray.Visible = false;
            if (window != IntPtr.Zero && Active()) return;
            Disarm();
            // Keep Ctrl+V local in Xfce when the bridge published its own CF_HDROP.
            if (!Shell.IsClipboardFormatAvailable(15) || Shell.IsClipboardFormatAvailable(XfceFiles)) return;
            IntPtr h = GetForegroundWindow();
            string caption = Title(h);
            if (!Matches(mode, token, Shell.Owner(h), caption)) return;
            window = h;
            title = caption;
            sequence = Shell.GetClipboardSequenceNumber();
            // MOD_NOREPEAT. Releasing on a focus change keeps normal text paste untouched.
            bool registered = RegisterHotKey(Handle, Fallback, 0x4003, 0x56);
            if (mode != "gui") registered |= RegisterHotKey(Handle, TerminalPaste, 0x4006, 0x56);
            registered |= RegisterHotKey(Handle, Paste, 0x4002, 0x56);
            if (!registered) Disarm();
        }

        void Notice(string message)
        {
            tray.Text = "Claude-WSL";
            tray.Visible = true;
            tray.ShowBalloonTip(6000, "Claude-WSL", message.Length < 245 ? message : message.Substring(0, 240) + "…",
                                ToolTipIcon.Info);
            hide = DateTime.UtcNow.AddSeconds(10);
        }

        protected override void WndProc(ref Message m)
        {
            if (m.Msg == 0x031D && window != IntPtr.Zero && sequence != Shell.GetClipboardSequenceNumber())
                InvalidateTarget();
            if (m.Msg != 0x0312) { base.WndProc(ref m); return; }
            if (handling || job != null || !Active()) return;
            handling = true;
            try
            {
                try { owned = gate.WaitOne(0); }
                catch (AbandonedMutexException) { owned = true; }
                if (!owned) { Notice("文件操作或安装正在进行，请稍后再试。"); return; }
                var data = Clipboard.GetDataObject();
                originals = data == null ? null : data.GetData(DataFormats.FileDrop, false) as string[];
                if (originals == null || originals.Length == 0) throw new InvalidDataException("请先复制文件");
                source = Shell.CutSource(data);
                if (!Active()) throw new InvalidDataException("剪贴板发生变化，请重新粘贴");
                if (source != null)
                {
                    var state = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                                             "Claude-WSL-Backup", "clipboard");
                    Directory.CreateDirectory(state);
                    string fingerprint;
                    using (var sha = System.Security.Cryptography.SHA256.Create())
                        fingerprint = BitConverter.ToString(sha.ComputeHash(Encoding.UTF8.GetBytes(
                            String.Join("\0", originals)))).Replace("-", "");
                    journal = Path.Combine(state, "move-" + sequence + "-" + fingerprint + ".txt");
                    if (File.Exists(journal)) throw new InvalidDataException("此次剪切已处理，请核对原件与保存位置");
                }
                int key = m.WParam.ToInt32();
                job = new Batch(originals, source != null);
                job.StillActive = Active;
                job.AcceptTarget = delegate(string target, string guestTitle) {
                    if (mode == "gui" && (String.IsNullOrEmpty(guestTitle) ||
                        (title != guestTitle + " (Claude-WSL)" && title != guestTitle + " [Claude-WSL]"))) return false;
                    return key == Fallback || (target == "terminal" ?
                        key == TerminalPaste || (mode == "terminal" && key == Paste) : key == Paste);
                };
                started = lastProgress = DateTime.UtcNow;
                lastBytes = 0;
                work = Task.Run(delegate { job.Run(gateway, mode, token); });
            }
            catch (Exception ex)
            {
                Release();
                Notice(ex is InvalidDataException ? ex.Message : "无法读取文件列表，请重新复制。");
            }
            finally { handling = false; }
        }

        void Release()
        {
            job = null;
            work = null;
            originals = null;
            if (source != null && Marshal.IsComObject(source)) Marshal.ReleaseComObject(source);
            source = null;
            journal = null;
            if (owned) { gate.ReleaseMutex(); owned = false; }
            Disarm();
        }

        static bool ConfirmedMissing(string path)
        {
            // File.Exists also returns false for access errors and unavailable volumes.
            try { File.GetAttributes(path); }
            catch (FileNotFoundException) { return Directory.Exists(Path.GetDirectoryName(path)); }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            return false;
        }

        void Finish()
        {
            string location = job.Paths == null ? "" : "\n保存位置：" + Path.GetDirectoryName(job.Paths[0]).Replace('\\','/');
            bool notified = false;
            try
            {
                work.GetAwaiter().GetResult();
                if (!Active() || job.Cancel) throw new OperationCanceledException();
                if (job.Paths != null && job.Paths.Length == 1)
                    location = "\n保存位置：" + job.Paths[0];
                if (source == null)
                {
                    Notice((job.Target == "attachment" ? "已保存，请在应用内确认附件。" : "已复制文件。") + location);
                    return;
                }
                // Allow a conservative copy-only deployment without disabling file paste.
                if (Environment.GetEnvironmentVariable("CLAUDE_FILE_PASTE_MOVE") == "0")
                {
                    Notice("已保存到 Linux。已关闭移动，Windows 原件已保留。" + location);
                    return;
                }
                using (var f = new FileStream(journal, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                    byte[] id = Encoding.ASCII.GetBytes(job.Id + " " + job.Target + " pending");
                    f.Write(id, 0, id.Length);
                    f.Flush(true);
                }
                if (!Active()) throw new OperationCanceledException();
                notified = true;
                Shell.Complete(source);
                bool remaining = originals.Any(p => !ConfirmedMissing(p));
                File.AppendAllText(journal, remaining ? " check" : " completed");
                Notice((remaining ? "Linux 已保存，请核对 Windows 原件。" : "已移动文件。") + location +
                    (job.Target == "attachment" ? "\n请在应用中确认附件状态。" : ""));
            }
            catch (Exception ex)
            {
                string msg = ex is InvalidDataException ? ex.Message :
                    ex is OperationCanceledException || job.Cancel ? "粘贴已取消或目标已改变" : "文件传输未完成";
                Notice(msg + (notified ? "，请核对两处文件。" : "，Windows 原件已保留。") + location);
            }
            finally { Release(); }
        }
    }
}
