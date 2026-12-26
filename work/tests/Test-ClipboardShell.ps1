# Windows Shell data object, no access to the interactive clipboard.
$ErrorActionPreference = 'Stop'
$source = Get-Content -LiteralPath (Join-Path $PSScriptRoot '../../outputs/Clipboard-Files.cs') -Raw -Encoding UTF8
$source += @"
namespace ClaudeFilePaste {
    using System;
    using System.IO;
    using System.Runtime.InteropServices;
    using System.Runtime.InteropServices.ComTypes;
    public static class NativeFixture {
        [ComImport, InterfaceType(ComInterfaceType.InterfaceIsIUnknown), Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE")]
        interface Item {
            void BindToHandler(IntPtr context, ref Guid handler, ref Guid iid, out IDataObject obj);
        }
        [DllImport("shell32.dll", CharSet=CharSet.Unicode, PreserveSig=false)]
        static extern void SHCreateItemFromParsingName(string path, IntPtr context, ref Guid iid, out Item item);
        public static void Run() {
            string dir = Path.Combine(Path.GetTempPath(), "cw-shell-" + Guid.NewGuid().ToString("N"));
            string path = Path.Combine(dir, "fixture.txt");
            Directory.CreateDirectory(dir);
            try {
                using (var f = new FileStream(path, FileMode.CreateNew, FileAccess.Write)) f.WriteByte(23);
                Guid iid = typeof(Item).GUID, handler = new Guid("B8C0BD9F-ED24-455C-83E6-D5390C4FE8C4");
                Item item;
                SHCreateItemFromParsingName(path, IntPtr.Zero, ref iid, out item);
                IDataObject obj;
                iid = typeof(IDataObject).GUID;
                item.BindToHandler(IntPtr.Zero, ref handler, ref iid, out obj);
                var data = new System.Windows.Forms.DataObject(obj);
                string[] paths = (string[])data.GetData("FileDrop", false);
                if (paths.Length != 1 || paths[0] != path) throw new Exception("Wrong selection");
                var format = new FORMATETC { cfFormat = unchecked((short)System.Windows.Forms.DataFormats.GetFormat("Preferred DropEffect").Id),
                    dwAspect = DVASPECT.DVASPECT_CONTENT, lindex = -1, tymed = TYMED.TYMED_HGLOBAL };
                var medium = new STGMEDIUM { tymed = TYMED.TYMED_HGLOBAL, unionmember = Marshal.AllocHGlobal(4) };
                try {
                    Marshal.WriteInt32(medium.unionmember, 2);
                    obj.SetData(ref format, ref medium, true);
                } catch { Marshal.FreeHGlobal(medium.unionmember); throw; }
                var effect = (MemoryStream)data.GetData("Preferred DropEffect",false);
                if (effect.Length != 4 || BitConverter.ToUInt32(effect.ToArray(),0) != 2)
                    throw new Exception("Missing cut intent");
                string copy = Path.Combine(dir, "verified.txt");
                File.Copy(path, copy);
                var batch = new Batch(paths, true);
                batch.Prepare();
                batch.Write(Stream.Null);
                batch.VerifyDestination(new[] { copy });
                batch.VerifySources();
                Shell.Complete(obj);
                for (int i=0;i<30 && File.Exists(path);++i) {
                    System.Windows.Forms.Application.DoEvents();
                    System.Threading.Thread.Sleep(100);
                }
                if (File.Exists(path) || File.ReadAllBytes(copy)[0] != 23)
                    throw new Exception("Shell move was not completed");
                Console.WriteLine("Verified native Shell transfer and source removal.");
            } finally {
                if (File.Exists(path)) File.Delete(path);
                string copyPath = Path.Combine(dir, "verified.txt");
                if (File.Exists(copyPath)) File.Delete(copyPath);
                Directory.Delete(dir);
            }
        }
    }
}
"@
Add-Type -TypeDefinition $source -ReferencedAssemblies System.Windows.Forms,System.Drawing,System.Web.Extensions,System.Core
try { [ClaudeFilePaste.NativeFixture]::Run() } catch { Write-Host $_.Exception.InnerException.StackTrace; throw }
