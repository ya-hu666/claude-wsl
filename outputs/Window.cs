// The window around the control panel. Compiled by Window.ps1 with the C# 5 compiler of Windows.
using System;
using System.Diagnostics;
using System.Drawing;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Forms;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.WinForms;

namespace ClaudeWsl
{
    public sealed class PanelWindow : Form
    {
        const string Name_ = "Claude-WSL";
        [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
        [DllImport("user32.dll")] static extern bool ShowWindow(IntPtr window, int command);
        [DllImport("user32.dll")] static extern bool SetForegroundWindow(IntPtr window);
        [DllImport("shell32.dll", CharSet = CharSet.Unicode)] static extern int SetCurrentProcessExplicitAppUserModelID(string id);
        [DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr window, int attribute, ref int value, int size);

        readonly string root, data;
        readonly bool dark;
        readonly WebView2 view = new WebView2();
        readonly Label text = new Label();
        string url, job = "";
        Exception failure;

        // Returns when the window is closed. Throws when this computer cannot show it.
        // url: a panel that already runs. Empty: start one, which ends with this process.
        public static void Open(string root, string url, bool dark)
        {
            SetProcessDPIAware();
            SetCurrentProcessExplicitAppUserModelID("ClaudeWSL.Panel");
            Application.EnableVisualStyles();
            Application.SetCompatibleTextRenderingDefault(false);
            bool first;
            // One window for each folder. A second start only brings it to the front.
            var name = "Claude-WSL-" + BitConverter.ToString(System.Security.Cryptography.SHA256.Create().ComputeHash(Encoding.UTF8.GetBytes(root.ToLowerInvariant())), 0, 8);
            using (var signal = new EventWaitHandle(false, EventResetMode.AutoReset, name, out first))
            {
                if (!first) { signal.Set(); return; }
                using (var window = new PanelWindow(root, url, dark))
                {
                    var wait = ThreadPool.RegisterWaitForSingleObject(signal, (s, t) =>
                    {
                        try { window.BeginInvoke((Action)window.ToFront); } catch (InvalidOperationException) { }
                    }, null, -1, false);
                    Application.Run(window);
                    wait.Unregister(null);
                    if (window.failure != null) throw window.failure;
                }
            }
        }

        PanelWindow(string root, string url, bool dark)
        {
            this.root = root; this.url = url; this.dark = dark;
            data = Path.Combine(Path.GetTempPath(), "claude-wsl-window-" + Process.GetCurrentProcess().Id);
            float scale;
            // Not of this window, which would create it before its size is known.
            using (var g = Graphics.FromHwnd(IntPtr.Zero)) scale = g.DpiX / 96;
            var area = Screen.PrimaryScreen.WorkingArea;
            Text = Name_ + "（正在打开）";
            Font = new Font("Microsoft YaHei UI", 10);
            AutoScaleMode = AutoScaleMode.None;
            BackColor = dark ? Color.FromArgb(0x12, 0x18, 0x1b) : Color.FromArgb(0xf3, 0xf5, 0xf6);
            ForeColor = dark ? Color.FromArgb(0xe6, 0xec, 0xef) : Color.FromArgb(0x18, 0x21, 0x26);
            StartPosition = FormStartPosition.CenterScreen;
            MinimumSize = new Size(Math.Min((int)(640 * scale), area.Width), Math.Min((int)(480 * scale), area.Height));
            Size = new Size(Math.Min((int)(1040 * scale), area.Width), Math.Min((int)(760 * scale), area.Height));
            try { Icon = Icon.ExtractAssociatedIcon(Path.Combine(Environment.SystemDirectory, "wsl.exe")); } catch (Exception) { }
            text.Dock = view.Dock = DockStyle.Fill;
            text.TextAlign = ContentAlignment.MiddleCenter;
            text.Padding = new Padding((int)(40 * scale));
            text.Text = "正在打开……";
            view.Visible = false;
            view.DefaultBackgroundColor = BackColor;
            Controls.Add(view);
            Controls.Add(text);
        }
        protected override void OnHandleCreated(EventArgs e)
        {
            base.OnHandleCreated(e);
            var on = dark ? 1 : 0;
            try { DwmSetWindowAttribute(Handle, 20, ref on, 4); } catch (Exception) { }
        }
        protected override async void OnShown(EventArgs e)
        {
            base.OnShown(e);
            ToFront();
            try
            {
                if (string.IsNullOrEmpty(url)) await StartPanel();
            }
            catch (Exception problem)
            {
                // The browser would not get any further either.
                Text = Name_;
                text.Text = "界面没有打开。\n\n" + problem.Message + "\n\n请关掉这个窗口，再重新打开 Claude-WSL。";
                return;
            }
            try { await ShowPage(); }
            catch (Exception problem) { failure = problem; Close(); }
        }
        void ToFront()
        {
            // Windows hides the first window of a process that was started hidden, so it is shown again.
            ShowWindow(Handle, WindowState == FormWindowState.Minimized ? 9 : 5);
            // Windows may refuse the focus, but not the place above the other windows.
            TopMost = true; TopMost = false;
            SetForegroundWindow(Handle);
        }
        protected override void OnFormClosing(FormClosingEventArgs e)
        {
            if (job != "" && e.CloseReason == CloseReason.UserClosing && MessageBox.Show(this,
                "“" + job + "”还没有完成，现在关闭会中断它。\n\n确定要关闭吗？", Name_, MessageBoxButtons.YesNo, MessageBoxIcon.Warning, MessageBoxDefaultButton.Button2) != DialogResult.Yes)
                e.Cancel = true;
            base.OnFormClosing(e);
        }
        protected override void OnFormClosed(FormClosedEventArgs e)
        {
            base.OnFormClosed(e);
            Hide();
            view.Dispose();
            // Its processes need a moment to let go of the files.
            for (var i = 0; i < 15 && Directory.Exists(data); i++)
            {
                try { Directory.Delete(data, true); } catch (Exception) { Thread.Sleep(200); }
            }
        }

        // ---- the panel and what it needs
        static string FindNode()
        {
            return (Environment.GetEnvironmentVariable("PATH") ?? "").Split(';').Where(p => p.Trim() != "")
                .Select(p => { try { return Path.Combine(p.Trim().Trim('"'), "node.exe"); } catch (ArgumentException) { return ""; } }).FirstOrDefault(File.Exists);
        }
        static ProcessStartInfo Hidden(string file, string arguments)
        {
            return new ProcessStartInfo(file, arguments)
            {
                UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8
            };
        }
        // Small jobs of Assist.ps1. They say what went wrong on the error output.
        Task Assist(string task)
        {
            var shell = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            var info = Hidden(shell, "-NoProfile -ExecutionPolicy Bypass -File \"" + Path.Combine(root, "outputs", "Assist.ps1") + "\" " + task);
            return Task.Run(() =>
            {
                using (var process = Process.Start(info))
                {
                    process.OutputDataReceived += (s, e) => { };
                    process.BeginOutputReadLine();
                    // curl also writes its progress here.
                    var error = process.StandardError.ReadToEnd().Split('\n').Select(l => l.Trim()).LastOrDefault(l => l != "");
                    process.WaitForExit();
                    if (process.ExitCode != 0) throw new Exception(error ?? "退出码 " + process.ExitCode);
                }
            });
        }
        async Task StartPanel()
        {
            var node = FindNode();
            if (node == null)
            {
                text.Text = "第一次使用，正在下载界面需要的组件（约 30 MB）。\n\n请保持窗口打开，通常需要几分钟。";
                await Assist("node");
                node = FindNode();
                if (node == null) throw new Exception("没有找到 Node.js。");
                text.Text = "正在打开……";
            }
            var info = Hidden(node, "\"" + Path.Combine(root, "panel", "server.cjs") + "\"");
            info.EnvironmentVariables["CLAUDE_WSL_WINDOW"] = Process.GetCurrentProcess().Id.ToString();
            var address = new TaskCompletionSource<string>();
            var errors = new StringBuilder();
            var panel = new Process { StartInfo = info, EnableRaisingEvents = true };
            // Both are read for as long as the panel runs. A full pipe would stop it.
            panel.OutputDataReceived += (s, e) => { if (e.Data != null && e.Data.StartsWith("http://127.0.0.1:")) address.TrySetResult(e.Data.Trim()); };
            panel.ErrorDataReceived += (s, e) => { if (errors.Length < 2000) errors.AppendLine(e.Data); };
            panel.Exited += (s, e) => { Thread.Sleep(200); address.TrySetException(new Exception(("界面程序已退出。\n" + errors).Trim())); };
            panel.Start();
            panel.BeginOutputReadLine();
            panel.BeginErrorReadLine();
            if (await Task.WhenAny(address.Task, Task.Delay(30000)) != address.Task) throw new Exception("界面程序没有响应。");
            url = await address.Task;
        }

        // ---- the page
        static bool HasRuntime()
        {
            try { return !string.IsNullOrEmpty(CoreWebView2Environment.GetAvailableBrowserVersionString()); }
            catch (WebView2RuntimeNotFoundException) { return false; }
        }
        async Task ShowPage()
        {
            if (!HasRuntime())
            {
                text.Text = "正在安装显示窗口需要的 Microsoft WebView2。\n\n请保持窗口打开，通常需要几分钟。";
                await Assist("webview2");
                text.Text = "正在打开……";
            }
            // The page is on this computer, so no proxy has to be asked.
            var environment = await CoreWebView2Environment.CreateAsync(null, data, new CoreWebView2EnvironmentOptions("--no-proxy-server", "zh-CN"));
            await view.EnsureCoreWebView2Async(environment);
            var core = view.CoreWebView2;
            var settings = core.Settings;
            settings.AreDevToolsEnabled = settings.AreBrowserAcceleratorKeysEnabled = settings.IsStatusBarEnabled = false;
            settings.IsGeneralAutofillEnabled = settings.IsPasswordAutosaveEnabled = settings.AreDefaultScriptDialogsEnabled = false;
            var origin = new Uri(url).GetLeftPart(UriPartial.Authority) + "/";
            core.NavigationStarting += (s, e) => { if (!e.Uri.StartsWith(origin)) e.Cancel = true; };
            core.NewWindowRequested += (s, e) => { e.Handled = true; };
            core.WebMessageReceived += (s, e) => { job = e.TryGetWebMessageAsString() ?? ""; };
            core.ProcessFailed += (s, e) => { if (e.ProcessFailedKind == CoreWebView2ProcessFailedKind.RenderProcessExited) core.Reload(); };
            // Only what a text field needs. The rest belongs to a browser.
            core.ContextMenuRequested += (s, e) =>
            {
                var wanted = new[] { "undo", "redo", "cut", "copy", "paste", "selectAll" };
                for (var i = e.MenuItems.Count - 1; i >= 0; i--) if (!wanted.Contains(e.MenuItems[i].Name)) e.MenuItems.RemoveAt(i);
                if (e.MenuItems.Count == 0) e.Handled = true;
            };
            core.ScriptDialogOpening += (s, e) =>
            {
                var deferral = e.GetDeferral();
                BeginInvoke((Action)(() =>
                {
                    var ask = e.Kind == CoreWebView2ScriptDialogKind.Confirm;
                    if (MessageBox.Show(this, e.Message, Name_, ask ? MessageBoxButtons.OKCancel : MessageBoxButtons.OK, ask ? MessageBoxIcon.Question : MessageBoxIcon.Information) == DialogResult.OK) e.Accept();
                    deferral.Complete();
                }));
            };
            var loaded = new TaskCompletionSource<bool>();
            core.NavigationCompleted += (s, e) =>
            {
                if (e.IsSuccess) loaded.TrySetResult(true); else loaded.TrySetException(new Exception("页面没有打开：" + e.WebErrorStatus));
            };
            core.Navigate(url);
            await loaded.Task;
            view.Visible = true;
            text.Visible = false;
            Text = Name_;
            view.Focus();
        }
    }
}
