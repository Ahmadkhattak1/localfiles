using System.ComponentModel;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace LocalFiles.App;

/// Text clipboard access for the server (which runs on background threads).
public static class ClipboardText
{
    static T? OnUi<T>(Func<T> f)
    {
        var d = Application.Current?.Dispatcher;
        if (d == null) return default;
        for (int i = 0; i < 5; i++)
        {
            try { return d.Invoke(f); }
            catch (COMException) { Thread.Sleep(50); } // clipboard busy in another app
            catch (ExternalException) { Thread.Sleep(50); }
        }
        return default;
    }

    public static string? Read() => OnUi(() => Clipboard.ContainsText() ? Clipboard.GetText() : "");

    public static bool Write(string text) => OnUi(() => { Clipboard.SetText(text); return true; });
}

/// Tells us whenever anything on this PC changes the clipboard (no polling).
public static class ClipboardWatcher
{
    [DllImport("user32.dll", SetLastError = true)]
    static extern bool AddClipboardFormatListener(IntPtr hwnd);

    const int WM_CLIPBOARDUPDATE = 0x031D;

    public static HwndSource Start(Action onChange)
    {
        var src = new HwndSource(new HwndSourceParameters("LocalFilesClipboard") { WindowStyle = 0, ParentWindow = new IntPtr(-3) });
        src.AddHook((IntPtr hwnd, int msg, IntPtr w, IntPtr l, ref bool handled) =>
        {
            if (msg == WM_CLIPBOARDUPDATE)
                Application.Current?.Dispatcher.BeginInvoke(onChange, System.Windows.Threading.DispatcherPriority.Background);
            return IntPtr.Zero;
        });
        if (!AddClipboardFormatListener(src.Handle)) throw new Win32Exception(Marshal.GetLastWin32Error());
        return src;
    }
}

/// Moves files to the Recycle Bin instead of deleting them.
public static class RecycleBin
{
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct SHFILEOPSTRUCT
    {
        public IntPtr hwnd;
        public uint wFunc;
        public string pFrom;
        public string? pTo;
        public ushort fFlags;
        public int fAnyOperationsAborted;
        public IntPtr hNameMappings;
        public string? lpszProgressTitle;
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    static extern int SHFileOperation(ref SHFILEOPSTRUCT op);

    const uint FO_DELETE = 3;
    const ushort FOF_SILENT = 0x4, FOF_NOCONFIRMATION = 0x10, FOF_ALLOWUNDO = 0x40, FOF_NOERRORUI = 0x400;

    public static bool Send(string path)
    {
        if (!File.Exists(path) && !Directory.Exists(path)) return false;
        var op = new SHFILEOPSTRUCT
        {
            wFunc = FO_DELETE,
            pFrom = Path.GetFullPath(path) + "\0\0",
            fFlags = FOF_ALLOWUNDO | FOF_NOCONFIRMATION | FOF_SILENT | FOF_NOERRORUI,
        };
        return SHFileOperation(ref op) == 0 && op.fAnyOperationsAborted == 0 && !File.Exists(path) && !Directory.Exists(path);
    }
}

/// Thumbnails from the Windows shell: photos, videos, PDFs and anything else that has a thumbnail handler.
public static class ShellThumbnails
{
    [ComImport, Guid("bcc18b79-ba16-442f-80c4-8a59c30c463b"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IShellItemImageFactory
    {
        [PreserveSig] int GetImage(SIZE size, int flags, out IntPtr phbm);
    }

    [StructLayout(LayoutKind.Sequential)]
    struct SIZE { public int cx, cy; }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
    static extern void SHCreateItemFromParsingName(string path, IntPtr pbc, [In] ref Guid riid, [MarshalAs(UnmanagedType.Interface)] out IShellItemImageFactory ppv);

    [DllImport("gdi32.dll")]
    static extern bool DeleteObject(IntPtr h);

    const int SIIGBF_BIGGERSIZEOK = 0x1, SIIGBF_THUMBNAILONLY = 0x8;

    /// A JPEG at most size×size, or null if Windows has no thumbnail for this file.
    public static byte[]? Jpeg(string path, int size)
    {
        byte[]? result = null;
        // Shell thumbnail handlers expect a single-threaded apartment.
        var t = new Thread(() =>
        {
            try { result = Make(path, size); } catch { result = null; }
        });
        t.SetApartmentState(ApartmentState.STA);
        t.IsBackground = true;
        t.Start();
        return t.Join(TimeSpan.FromSeconds(15)) ? result : null;
    }

    static byte[]? Make(string path, int size)
    {
        var iid = typeof(IShellItemImageFactory).GUID;
        SHCreateItemFromParsingName(Path.GetFullPath(path), IntPtr.Zero, ref iid, out var factory);
        try
        {
            if (factory.GetImage(new SIZE { cx = size, cy = size }, SIIGBF_THUMBNAILONLY | SIIGBF_BIGGERSIZEOK, out var hbm) != 0 || hbm == IntPtr.Zero) return null;
            try
            {
                BitmapSource src = Imaging.CreateBitmapSourceFromHBitmap(hbm, IntPtr.Zero, Int32Rect.Empty, BitmapSizeOptions.FromEmptyOptions());
                double scale = Math.Min(1.0, (double)size / Math.Max(src.PixelWidth, src.PixelHeight));
                if (scale < 1) src = new TransformedBitmap(src, new ScaleTransform(scale, scale));
                // Flatten onto white: shell bitmaps often carry alpha that JPEG can't keep.
                var flat = new FormatConvertedBitmap(src, PixelFormats.Bgr24, null, 0);
                var enc = new JpegBitmapEncoder { QualityLevel = 82 };
                enc.Frames.Add(BitmapFrame.Create(flat));
                using var ms = new MemoryStream();
                enc.Save(ms);
                return ms.ToArray();
            }
            finally { DeleteObject(hbm); }
        }
        finally { Marshal.ReleaseComObject(factory); }
    }
}

/// Windows Firewall rule that lets other devices connect to LocalFiles.
public static class Firewall
{
    const string RuleName = "LocalFiles";
    static bool? _allowed;
    static DateTime _checked;

    static string ExePath => Environment.ProcessPath ?? System.Diagnostics.Process.GetCurrentProcess().MainModule!.FileName;

    /// True if an inbound allow rule for this exe exists (cached for a minute; netsh needs no admin to read).
    public static bool IsAllowed()
    {
        if (_allowed != null && DateTime.UtcNow - _checked < TimeSpan.FromMinutes(1)) return _allowed.Value;
        _checked = DateTime.UtcNow;
        try
        {
            var psi = new System.Diagnostics.ProcessStartInfo("netsh", "advfirewall firewall show rule name=all dir=in verbose")
            { RedirectStandardOutput = true, UseShellExecute = false, CreateNoWindow = true };
            using var p = System.Diagnostics.Process.Start(psi)!;
            var output = p.StandardOutput.ReadToEnd();
            p.WaitForExit(5000);
            // Look for an enabled Allow rule whose program is this exe.
            var blocks = output.Split(new[] { "\r\n\r\n", "\n\n" }, StringSplitOptions.RemoveEmptyEntries);
            _allowed = blocks.Any(b => b.Contains(ExePath, StringComparison.OrdinalIgnoreCase)
                                       && System.Text.RegularExpressions.Regex.IsMatch(b, @"Action:\s+Allow", System.Text.RegularExpressions.RegexOptions.IgnoreCase)
                                       && System.Text.RegularExpressions.Regex.IsMatch(b, @"Enabled:\s+Yes", System.Text.RegularExpressions.RegexOptions.IgnoreCase));
        }
        catch { _allowed = true; } // can't tell: don't nag
        return _allowed.Value;
    }

    /// Adds the rule (asks for admin once through the usual Windows prompt).
    public static async Task<bool> AllowAsync()
    {
        try
        {
            var args = $"/c netsh advfirewall firewall delete rule name=\"{RuleName}\" & netsh advfirewall firewall add rule name=\"{RuleName}\" dir=in action=allow program=\"{ExePath}\" enable=yes profile=private,public,domain";
            var psi = new System.Diagnostics.ProcessStartInfo("cmd.exe", args) { UseShellExecute = true, Verb = "runas", WindowStyle = System.Diagnostics.ProcessWindowStyle.Hidden };
            using var p = System.Diagnostics.Process.Start(psi)!;
            await p.WaitForExitAsync();
        }
        catch (Exception e) { Log.Write($"Firewall: {e.Message}"); }
        _allowed = null;
        return IsAllowed();
    }
}
