using System.IO.Pipes;
using System.Text;
using System.Windows;
using LocalFiles.Core;

namespace LocalFiles.App;

/// Sending files to a device: from a drop on a device, or from Explorer's right-click "Send to › LocalFiles".
public static class SendTo
{
    const string PipeName = "LocalFiles-sendto-v1";

    /// Sends files to the first writable shared folder on a device.
    public static async Task SendAsync(Window? owner, PeerInfo peer, IReadOnlyList<string> files)
    {
        var S = App.State;
        var client = await S.ConnectAsync(peer, owner ?? Application.Current.MainWindow);
        if (client == null) return;
        try
        {
            var (roots, _) = await client.RootsAsync();
            var root = roots.FirstOrDefault(r => !r.ReadOnly);
            if (root == null)
            {
                AppState.ShowError(owner, $"{peer.Name} isn't accepting files: all its shared folders are read-only.");
                return;
            }
            (Application.Current as App)?.ShowMain();
            (Application.Current.MainWindow as MainWindow)?.ShowTransfers();
            var ts = await S.Transfers.UploadAsync(client, root.Id, "", files);
            var failed = ts.FirstOrDefault(t => t.State == TransferState.Failed);
            if (failed != null) AppState.ShowError(owner, $"Sending to {peer.Name} failed: {failed.Error}");
        }
        catch (Exception e) { AppState.ShowError(owner, e.Message); }
        finally { client.Dispose(); }
    }

    /// Asks which device, then sends.
    public static async Task PickAndSendAsync(IReadOnlyList<string> files)
    {
        files = files.Where(f => File.Exists(f) || Directory.Exists(f)).ToList();
        if (files.Count == 0) return;
        var peers = App.State.Peers.ToList();
        if (peers.Count == 0)
        {
            // Give discovery a moment right after start-up.
            for (int i = 0; i < 10 && App.State.Peers.Count == 0; i++) await Task.Delay(500);
            peers = App.State.Peers.ToList();
        }
        if (peers.Count == 0)
        {
            AppState.ShowError(null, "No devices found on this network. Turn on sharing on the other device and try again.");
            return;
        }
        var what = files.Count == 1 ? $"\"{Path.GetFileName(files[0])}\"" : $"{files.Count} items";
        var dlg = new DevicePicker($"Send {what} to:", peers);
        if (dlg.ShowDialog() != true || dlg.Selected == null) return;
        await SendAsync(null, dlg.Selected, files);
    }

    public const string SyncMarker = "\u0001sync";

    /// Explorer's right-click › "Sync with LocalFiles" on a folder.
    public static async Task PickAndSyncAsync(string folder)
    {
        if (!Directory.Exists(folder)) return;
        var peers = App.State.Peers.ToList();
        for (int i = 0; i < 10 && peers.Count == 0; i++) { await Task.Delay(500); peers = App.State.Peers.ToList(); }
        if (peers.Count == 0)
        {
            AppState.ShowError(null, "No devices found on this network. Turn on sharing on the other device and try again.");
            return;
        }
        var dlg = new DevicePicker($"Keep \"{Path.GetFileName(folder.TrimEnd('\\'))}\" in sync with:", peers);
        if (dlg.ShowDialog() != true || dlg.Selected == null) return;
        if (await App.State.QuickSyncAsync(folder, dlg.Selected, null))
        {
            (Application.Current as App)?.ShowMain();
            (Application.Current.MainWindow as MainWindow)?.ShowSync();
        }
    }

    /// If another LocalFiles is running, hands it the files and returns true.
    public static bool ForwardToRunningInstance(IReadOnlyList<string> files)
    {
        try
        {
            using var pipe = new NamedPipeClientStream(".", PipeName, PipeDirection.Out);
            pipe.Connect(500);
            var bytes = Encoding.UTF8.GetBytes(string.Join("\n", files));
            pipe.Write(bytes);
            return true;
        }
        catch { return false; }
    }

    /// Also used with no files, just to bring the window forward.
    public static void Listen()
    {
        _ = Task.Run(async () =>
        {
            while (true)
            {
                try
                {
                    using var pipe = new NamedPipeServerStream(PipeName, PipeDirection.In, 1, PipeTransmissionMode.Byte, PipeOptions.Asynchronous | PipeOptions.CurrentUserOnly);
                    await pipe.WaitForConnectionAsync();
                    using var ms = new MemoryStream();
                    await pipe.CopyToAsync(ms);
                    var files = Encoding.UTF8.GetString(ms.ToArray()).Split('\n', StringSplitOptions.RemoveEmptyEntries);
                    Application.Current.Dispatcher.Invoke(() =>
                    {
                        if (files.Length == 0) (Application.Current as App)?.ShowMain();
                        else if (files[0] == SyncMarker) { if (files.Length > 1) _ = PickAndSyncAsync(files[1]); }
                        else _ = PickAndSendAsync(files);
                    });
                }
                catch (Exception e)
                {
                    Log.Write($"Send-to pipe: {e.Message}");
                    await Task.Delay(1000);
                }
            }
        });
    }
}
