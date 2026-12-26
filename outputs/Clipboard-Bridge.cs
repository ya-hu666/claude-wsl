using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Web.Script.Serialization;
using System.Windows.Forms;

public static class ClaudeClipboardBridge
{
    [DllImport("user32.dll")] static extern uint GetClipboardSequenceNumber();
    static readonly JavaScriptSerializer Json = new JavaScriptSerializer { MaxJsonLength = 134217728 };
    static string lastHash;
    static long revision;
    static uint sequence;
    static bool ready;
    static StreamWriter log;
    static readonly bool ShareFiles = Environment.GetEnvironmentVariable("CLAUDE_NO_FILE_PASTE") != "1";

    static void Log(string text) { log.WriteLine(DateTime.Now.ToString("s") + " " + text); log.Flush(); }
    static string Hash(string kind, byte[] data)
    {
        using (var sha = SHA256.Create()) { return kind + ":" + Convert.ToBase64String(sha.ComputeHash(data)); }
    }
    static byte[] ReadClipboard(out string kind)
    {
        var data = Clipboard.GetDataObject();
        kind = "init";
        if (data == null || data.GetDataPresent(DataFormats.FileDrop, false)) return null;
        // Use the native bitmap path for screenshots; PNG covers image-only apps.
        if (data.GetDataPresent(DataFormats.Bitmap))
        {
            var image = data.GetData(DataFormats.Bitmap) as Image;
            if (image != null)
            {
                using (image)
                using (var png = new MemoryStream()) { image.Save(png, ImageFormat.Png); kind = "image"; return png.ToArray(); }
            }
        }
        if (data.GetDataPresent("PNG"))
        {
            var stream = data.GetData("PNG") as Stream;
            if (stream != null)
            {
                using (var bytes = new MemoryStream()) { stream.Position = 0; stream.CopyTo(bytes); kind = "image"; return bytes.ToArray(); }
            }
        }
        if (data.GetDataPresent(DataFormats.UnicodeText))
        {
            var value = data.GetData(DataFormats.UnicodeText) as string;
            if (value == null) return null;
            kind = "text"; return Encoding.UTF8.GetBytes(value);
        }
        return null;
    }
    static void Send(Process peer, string kind, byte[] bytes)
    {
        var line = Json.Serialize(new { kind = kind, data = bytes == null ? "" : Convert.ToBase64String(bytes),
                                        revision = revision + 1, files = ShareFiles });
        // Bound writes if a detached Linux reader dies or stops consuming.
        var write = peer.StandardInput.WriteLineAsync(line);
        if (!write.Wait(15000)) throw new TimeoutException("Clipboard write timed out");
        ++revision;
        Log("Windows -> desktop: " + kind);
    }
    static void PollWindows(Process peer, bool attached)
    {
        uint current = GetClipboardSequenceNumber();
        if (ready && current != sequence)
        {
            string kind;
            byte[] bytes;
            try
            {
                bytes = ReadClipboard(out kind);
                if (bytes != null && bytes.Length > (Json.MaxJsonLength - 128) / 4 * 3)
                    throw new InvalidDataException("Oversized clipboard item");
            }
            catch (ExternalException) { return; } // Native clipboard busy.
            catch (Exception error)
            {
                Log("Skipped Windows clipboard item: " + error.GetType().Name);
                if (revision == 0) Send(peer, "init", null);
                sequence = current;
                return;
            }
            uint after = GetClipboardSequenceNumber();
            if (current != after) return; // Clipboard changed while being rendered; retry.
            string hash = bytes == null ? null : Hash(kind, bytes);
            if (attached || hash != lastHash || revision == 0)
            {
                Send(peer, kind, bytes);
                lastHash = hash;
            }
            sequence = after;
        }
    }
    static void SetFiles(DataObject data, object[] names)
    {
        // The peer can supply only relative names, never a Windows drive,
        // network server or distro. Explorer reads the contents on paste.
        const string home = @"\\wsl.localhost\Claude-WSL\home\claude";
        if (!ShareFiles || names == null || names.Length == 0 || names.Length > 4096)
            throw new InvalidDataException("Invalid file list");
        var paths = new string[names.Length];
        var checkedPaths = new HashSet<string>(StringComparer.Ordinal);
        for (int i = 0; i < paths.Length; ++i)
        {
            string path = home;
            string name = names[i] as string;
            if (String.IsNullOrEmpty(name) || name.Length > 4096)
                throw new InvalidDataException("Invalid relative path");
            foreach (string part in name.Split('/'))
            {
                if (part.Length == 0 || part.Length > 255 || part.IndexOfAny(Path.GetInvalidFileNameChars()) >= 0 ||
                    part.EndsWith(".", StringComparison.Ordinal) || part.EndsWith(" ", StringComparison.Ordinal) ||
                    Regex.IsMatch(part, @"\A(CON|PRN|AUX|NUL|(?:COM|LPT)[0-9\u00b9\u00b2\u00b3]) *(?:\.|\z)",
                                  RegexOptions.IgnoreCase | RegexOptions.CultureInvariant))
                    throw new InvalidDataException("Invalid file name");
                path += @"\" + part;
                if (checkedPaths.Add(path) &&
                    (File.GetAttributes(path) & (FileAttributes.ReparsePoint | FileAttributes.Device)) != 0)
                    throw new InvalidDataException("Unsupported file type");
            }
            paths[i] = path;
        }
        data.SetData(DataFormats.FileDrop, false, paths);
        data.SetData("Preferred DropEffect", false, new MemoryStream(BitConverter.GetBytes(1))); // COPY
        data.SetData("Claude-WSL.XfceFiles", false, new MemoryStream(new byte[] { 1 }));
    }
    static void Receive(Dictionary<string, object> message, string kind)
    {
        object number = message["base"];
        if (!(number is int || number is long) || Convert.ToInt64(number) != revision) return;
        var data = new DataObject();
        if (kind == "files")
        {
            SetFiles(data, message["paths"] as object[]);
            // A large list can take time to validate over the WSL share.
            if (sequence != GetClipboardSequenceNumber()) return;
            Clipboard.SetDataObject(data, true, 5, 100);
        }
        else if (kind == "text")
        {
            var bytes = Convert.FromBase64String((string)message["data"]);
            var text = new UTF8Encoding(false, true).GetString(bytes);
            if (text.IndexOf('\0') >= 0) throw new InvalidDataException("Invalid text");
            data.SetText(text, TextDataFormat.UnicodeText);
            Clipboard.SetDataObject(data, true, 5, 100);
        }
        else if (kind == "image")
        {
            var bytes = Convert.FromBase64String((string)message["data"]);
            using (var png = new MemoryStream(bytes))
            using (var image = Image.FromStream(png))
            using (var bitmap = new Bitmap(image))
            {
                data.SetImage(bitmap);
                data.SetData("PNG", false, png);
                png.Position = 0;
                Clipboard.SetDataObject(data, true, 5, 100);
            }
        }
        else throw new InvalidDataException("Unsupported peer format");
        sequence = GetClipboardSequenceNumber();
        // Fingerprint the actual Windows representation, including image normalization.
        string actualKind;
        var actual = ReadClipboard(out actualKind);
        lastHash = actual == null ? null : Hash(actualKind, actual);
        sequence = GetClipboardSequenceNumber();
        Log("Desktop -> Windows: " + kind);
    }
    static Process Start(string gateway, string command)
    {
        return Process.Start(new ProcessStartInfo {
            FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "wsl.exe"),
            Arguments = "-d Claude-WSL -u root --exec /usr/local/sbin/claude-workspace run " + gateway +
                " /usr/bin/env CLAUDE_CLIPBOARD_STDIO=1 " + command,
            UseShellExecute = false, CreateNoWindow = true,
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8
        });
    }

    // A legacy peer sends ready directly. Only the Trial supervisor may
    // announce a private attachment, never a Remote or clipboard process.
    static string Pump(Process peer, Process desktop, bool offer, bool reconnect)
    {
        lastHash = null;
        revision = 0;
        ready = false;
        var pending = peer.StandardOutput.ReadLineAsync();
        var started = Stopwatch.StartNew();
        int busy = 0;
        while (!peer.HasExited && (desktop == null || !desktop.HasExited))
        {
            if (desktop != null && !ready && started.Elapsed.TotalSeconds > 20)
                throw new TimeoutException("Clipboard handshake timed out");
            if (offer && !notified && !ready && started.Elapsed.TotalSeconds > 45)
            {
                // Keep the pipe open. Slow or legacy guests can still greet us.
                NotifyPaused();
            }
            if (ready) PollWindows(peer, desktop != null);
            if (pending.IsCompleted)
            {
                string line = pending.GetAwaiter().GetResult();
                if (line == null) break;
                Dictionary<string, object> message;
                string kind;
                try
                {
                    message = Json.DeserializeObject(line) as Dictionary<string, object>;
                    kind = (string)message["kind"];
                    if (offer && !ready && kind == "unavailable")
                    {
                        NotifyPaused();
                        return null;
                    }
                    if (offer && !ready && kind == "session")
                    {
                        var id = (string)message["id"];
                        if (id == null || !Regex.IsMatch(id, @"\A[a-f0-9]{32}\z"))
                            throw new InvalidDataException("Invalid session");
                        return id;
                    }
                    if (ready && kind != "ready") Receive(message, kind);
                }
                catch (ExternalException)
                {
                    if (++busy <= 5) { Thread.Sleep(75); continue; }
                    Log("Skipped busy clipboard item");
                    kind = null;
                }
                catch (Exception error)
                {
                    // Invalid JSON, unsupported format, Base64, UTF-8 or GDI+
                    // image errors affect just this frame. Never log payloads.
                    Log("Skipped clipboard item: " + error.GetType().Name);
                    kind = null;
                }
                if (!ready && kind == "ready")
                {
                    sequence = GetClipboardSequenceNumber();
                    if (reconnect) Send(peer, "init", null);
                    else sequence = unchecked(sequence - 1);
                    ready = true;
                    Log(reconnect ? "Reconnected" : "Connected");
                }
                busy = 0;
                pending = peer.StandardOutput.ReadLineAsync();
            }
            Thread.Sleep(75);
        }
        return null;
    }

    static void StopPeer(Process peer)
    {
        // Only for a dedicated clipboard child, never the desktop owner.
        try { peer.StandardInput.Close(); } catch (Exception) { }
        if (!peer.WaitForExit(1500)) { peer.Kill(); peer.WaitForExit(1500); }
    }

    static bool notified;
    static void NotifyPaused()
    {
        if (notified) return;
        notified = true;
        Log("Clipboard sharing paused");
        var notice = new Thread(delegate() {
            MessageBox.Show("\u8de8\u7cfb\u7edf\u526a\u8d34\u677f\u540c\u6b65\u6682\u4e0d\u53ef\u7528\u3002" +
                "\u82e5\u6301\u7eed\u65e0\u6cd5\u590d\u539f\uff0c\u8bf7\u4fdd\u5b58\u5de5\u4f5c\u540e\u91cd\u65b0\u6253\u5f00 Xfce \u684c\u9762\u3002",
                "Claude-WSL", MessageBoxButtons.OK, MessageBoxIcon.Information);
        });
        notice.IsBackground = true;
        notice.Start();
    }

    static void Attach(string gateway, Process desktop, string id)
    {
        int[] delays = { 1000, 2500, 5000 };
        // After the session greeting only the supervisor writes to this pipe.
        // Its closing message or EOF cancels retries before Xfce teardown ends.
        var closing = desktop.StandardOutput.ReadLineAsync();
        int failures = 0;
        bool reconnect = false;
        while (!desktop.HasExited && !closing.IsCompleted)
        {
            var lifetime = Stopwatch.StartNew();
            ready = false;
            try
            {
                using (var peer = Start(gateway, "/usr/local/libexec/claude-clipboard-bridge --attach " + id))
                {
                    peer.BeginErrorReadLine();
                    try { Pump(peer, desktop, false, reconnect); }
                    finally { StopPeer(peer); }
                }
            }
            catch (Exception error) { Log("Clipboard disconnected: " + error.GetType().Name); }
            if (desktop.HasExited || closing.IsCompleted) return;
            if (ready && lifetime.Elapsed.TotalSeconds >= 30) failures = 0;
            reconnect = true;
            if (failures == delays.Length)
            {
                if (closing.Wait(1200) || desktop.HasExited) return;
                NotifyPaused();
                return;
            }
            if (closing.Wait(delays[failures++])) return;
        }
    }

    public static int Run(string gateway, string logPath) { return Run(gateway, logPath, "Trial", "1920x1080"); }
    public static int Run(string gateway, string logPath, string backend, string resolution)
    {
        if (backend != "Trial" && backend != "Remote") throw new ArgumentException("Invalid desktop backend");
        if (resolution != "1920x1080" && resolution != "2560x1440") throw new ArgumentException("Invalid desktop resolution");
        Environment.SetEnvironmentVariable("WSL_UTF8", "1");
        bool trial = backend == "Trial";
        notified = false;
        string size = Environment.GetEnvironmentVariable("CLAUDE_TRIAL_SIZE") ?? "";
        string geometry = Regex.IsMatch(size, @"\A[0-9]{3,4}x[0-9]{3,4}\z") ? "CLAUDE_TRIAL_SIZE=" + size + " " : "";
        string command = trial ? geometry + "CLAUDE_CLIPBOARD_MODE=attach-v1 /usr/local/bin/claude-trial-desktop"
            : "CLAUDE_LOCAL_GEOMETRY=" + resolution + " /usr/local/bin/claude-remote-session --local";
        using (log = new StreamWriter(logPath, true, Encoding.UTF8))
        using (var peer = Start(gateway, command))
        {
            var errors = peer.StandardError.ReadToEndAsync();
            try
            {
                var id = Pump(peer, null, trial, false);
                if (id != null) Attach(gateway, peer, id);
            }
            catch (Exception error)
            {
                Log("Bridge failure: " + error.GetType().Name);
                if (!trial) return 1;
            }
            finally
            {
                if (!trial) StopPeer(peer);
                else
                {
                    try { peer.StandardInput.Close(); } catch (Exception) { }
                    // Old Linux versions can still own both pipes. A clipboard
                    // error must never result in killing the trial launcher.
                    peer.WaitForExit();
                }
            }
            if (peer.ExitCode != 0 && errors.Wait(2000))
            {
                string details = errors.GetAwaiter().GetResult();
                if (details.Length > 8192) details = details.Substring(details.Length - 8192);
                if (!String.IsNullOrWhiteSpace(details)) Console.Error.WriteLine(details.Trim());
            }
            Log("Disconnected; exit=" + peer.ExitCode);
            return peer.ExitCode;
        }
    }
}



