using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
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
    static void PollWindows(Process peer)
    {
        uint current = GetClipboardSequenceNumber();
        if (ready && current != sequence)
        {
            string kind;
            var bytes = ReadClipboard(out kind);
            uint after = GetClipboardSequenceNumber();
            if (current != after) return; // Clipboard changed while being rendered; retry.
            string hash = bytes == null ? null : Hash(kind, bytes);
            if (hash != lastHash || revision == 0)
            {
                ++revision;
                peer.StandardInput.WriteLine(Json.Serialize(new { kind = kind, data = bytes == null ? "" : Convert.ToBase64String(bytes), revision = revision }));
                peer.StandardInput.Flush();
                lastHash = hash;
                Log("Windows -> desktop: " + kind);
            }
            sequence = after;
        }
    }
    static void Receive(string line, Process peer)
    {
        var message = Json.DeserializeObject(line) as System.Collections.Generic.Dictionary<string, object>;
        if (message == null || !message.ContainsKey("kind")) throw new InvalidDataException("Invalid peer message");
        string kind = (string)message["kind"];
        if (kind == "ready") { ready = true; sequence = GetClipboardSequenceNumber() - 1; Log("Connected"); return; }
        if (!ready || Convert.ToInt64(message["base"]) != revision) return;
        var bytes = Convert.FromBase64String((string)message["data"]);
        var data = new DataObject();
        if (kind == "text")
        {
            data.SetText(Encoding.UTF8.GetString(bytes), TextDataFormat.UnicodeText);
            Clipboard.SetDataObject(data, true, 5, 100);
        }
        else if (kind == "image")
        {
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
    public static int Run(string gateway, string logPath) { return Run(gateway, logPath, "Trial", "1920x1080"); }
    public static int Run(string gateway, string logPath, string backend, string resolution)
    {
        if (backend != "Trial" && backend != "Remote") throw new ArgumentException("Invalid desktop backend");
        if (resolution != "1920x1080" && resolution != "2560x1440") throw new ArgumentException("Invalid desktop resolution");
        Environment.SetEnvironmentVariable("WSL_UTF8", "1");
        using (log = new StreamWriter(logPath, true, Encoding.UTF8))
        using (var peer = new Process())
        {
            peer.StartInfo = new ProcessStartInfo {
                FileName = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "wsl.exe"),
                Arguments = "-d Claude-WSL -u root --exec /usr/local/sbin/claude-workspace run " + gateway +
                    " /usr/bin/env CLAUDE_CLIPBOARD_STDIO=1 CLAUDE_LOCAL_GEOMETRY=" + resolution +
                    (backend == "Remote" ? " /usr/local/bin/claude-remote-session --local" : " /usr/local/bin/claude-trial-desktop"),
                UseShellExecute = false, CreateNoWindow = true,
                RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true,
                StandardOutputEncoding = Encoding.UTF8, StandardErrorEncoding = Encoding.UTF8
            };
            try
            {
                peer.Start();
                Task<string> errors = peer.StandardError.ReadToEndAsync();
                Task<string> pending = peer.StandardOutput.ReadLineAsync();
                while (!peer.HasExited)
                {
                    try { PollWindows(peer); }
                    catch (ExternalException) { /* Native clipboard busy; retry without dropping its sequence. */ }
                    catch (ArgumentException error) { Log("Clipboard format temporarily unavailable: " + error.GetType().Name); }
                    catch (InvalidOperationException error) { Log("Clipboard representation unavailable: " + error.GetType().Name); }
                    if (pending.IsCompleted)
                    {
                        string line = pending.GetAwaiter().GetResult();
                        if (line == null) break;
                        try {
                            Receive(line, peer);
                            pending = peer.StandardOutput.ReadLineAsync();
                        }
                        catch (ExternalException) { /* Retry this message while the native clipboard is busy. */ }
                        catch (ArgumentException error) { Log("Skipped invalid clipboard payload: " + error.GetType().Name); pending = peer.StandardOutput.ReadLineAsync(); }
                    }
                    Thread.Sleep(75);
                }
                peer.StandardInput.Close();
                if (!peer.WaitForExit(10000)) { peer.Kill(); }
                if (peer.ExitCode != 0 && errors.Wait(2000))
                {
                    string details = errors.GetAwaiter().GetResult();
                    if (details.Length > 8192) details = details.Substring(details.Length - 8192);
                    if (!String.IsNullOrWhiteSpace(details))
                    {
                        Log("Desktop stderr: " + details.Trim());
                        Console.Error.WriteLine(details.Trim());
                    }
                }
                Log("Disconnected; exit=" + peer.ExitCode);
                return peer.ExitCode;
            }
            catch (Exception error)
            {
                Log("Bridge failure: " + error.GetType().Name);
                Console.Error.WriteLine("Clipboard bridge failed; see clipboard-bridge.log and desktop.log.");
                return 1;
            }
            finally
            {
                try { peer.StandardInput.Close(); } catch { }
                try { if (!peer.HasExited && !peer.WaitForExit(10000)) peer.Kill(); } catch { }
            }
        }
    }
}



