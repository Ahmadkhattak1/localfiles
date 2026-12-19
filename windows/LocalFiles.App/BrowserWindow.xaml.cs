using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using LocalFiles.Core;
using Microsoft.Win32;

namespace LocalFiles.App;

/// A row in the file list.
public sealed class EntryRow(RemoteEntry e, bool showLocation)
{
    static readonly Brush FolderBrush = new SolidColorBrush(Color.FromRgb(0xE0, 0xA1, 0x1B));
    static readonly Brush FileBrush = new SolidColorBrush(Color.FromRgb(0x6B, 0x72, 0x80));
    public RemoteEntry Entry { get; } = e;
    public string Name => Entry.Name;
    public string Glyph => Glyphs.ForFile(Entry.Name, Entry.IsDir);
    public Brush GlyphBrush => Entry.IsDir ? FolderBrush : FileBrush;
    public string SizeText => Entry.IsDir ? "" : Format.Bytes(Entry.Size);
    public string ModifiedText => Format.Date(Entry.Modified);
    public string Location => showLocation ? (Entry.ParentPath.Length == 0 ? "/" : Entry.ParentPath) : "";
}

public sealed record Crumb(string Label, string Path, bool ShowSep);

/// Browses one remote device: folders, search, download, upload (incl. drag and drop).
public partial class BrowserWindow : Window
{
    static AppState S => App.State;
    readonly PeerClient _c;
    List<RemoteRoot> _roots = [];
    bool _clipboard;
    bool Writable => _root is { ReadOnly: false };
    int _previewVersion;
    RemoteRoot? _root;
    string _path = "";
    List<RemoteEntry> _entries = [];
    List<RemoteEntry>? _results;
    bool _truncated;
    readonly System.Windows.Threading.DispatcherTimer _refreshTimer;
    bool _refreshing;

    public BrowserWindow(PeerClient client)
    {
        InitializeComponent();
        _c = client;
        Title = $"{client.Peer.Name} — LocalFiles";
        DropText.Text = $"Drop to send to {client.Peer.Name}";
        HiddenBox.IsChecked = S.Settings.ShowHidden;
        SearchBox.TextChanged += (_, _) => SearchHint.Visibility = SearchBox.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
        // Pick up files added or removed on the other device without a manual refresh.
        _refreshTimer = new System.Windows.Threading.DispatcherTimer(TimeSpan.FromSeconds(3),
            System.Windows.Threading.DispatcherPriority.Background, async (_, _) => await QuietRefresh(), Dispatcher);
        Loaded += async (_, _) => { await LoadRoots(); _refreshTimer.Start(); };
        S.BeginBrowsing(client.Peer.Id);
        Closed += (_, _) => { _refreshTimer.Stop(); _barTimer?.Stop(); S.EndBrowsing(client.Peer.Id); _c.Dispose(); };
    }

    void SetBusy(bool b, string? status = null)
    {
        Busy.Visibility = b ? Visibility.Visible : Visibility.Collapsed;
        if (status != null) StatusText.Text = status;
    }

    async Task LoadRoots()
    {
        SetBusy(true, "Connecting…");
        try
        {
            (_roots, _clipboard) = await _c.RootsAsync();
            RootBox.ItemsSource = _roots;
            RootBox.Visibility = _roots.Count > 1 ? Visibility.Visible : Visibility.Collapsed;
            if (_roots.Count == 0) { ShowEmpty($"{_c.Peer.Name} isn't sharing any folders."); SetBusy(false, ""); return; }
            RootBox.SelectedIndex = 0; // triggers Root_Changed → Open("")
        }
        catch (Exception e)
        {
            SetBusy(false, "");
            ShowEmpty(e.Message);
        }
        UpdateButtons();
    }

    void ShowEmpty(string text)
    {
        Files.ItemsSource = null;
        EmptyText.Text = text;
        EmptyText.Visibility = Visibility.Visible;
    }

    async void Root_Changed(object sender, SelectionChangedEventArgs e)
    {
        _root = RootBox.SelectedItem as RemoteRoot;
        if (_root != null) await Open("");
    }

    async Task Open(string path)
    {
        if (_root == null) return;
        SetBusy(true, "Loading…");
        try
        {
            var list = await _c.ListAsync(_root.Id, path);
            _path = path;
            _entries = list.OrderBy(x => x.IsDir ? 0 : 1).ThenBy(x => x.Name, StringComparer.OrdinalIgnoreCase).ToList();
            _results = null;
            SearchBox.Text = "";
            Render();
        }
        catch (PeerException e) when (e.Status == 403)
        {
            AppState.ShowError(this, "No permission to open this folder.");
        }
        catch (Exception e)
        {
            AppState.ShowError(this, e.Message);
        }
        finally { SetBusy(false); }
    }

    /// Re-reads the open folder in the background and redraws only if something changed.
    async Task QuietRefresh()
    {
        if (_refreshing || _root == null || _results != null || Busy.Visibility == Visibility.Visible ||
            Files.SelectedItems.Count > 0 || WindowState == WindowState.Minimized) return;
        _refreshing = true;
        try
        {
            var root = _root;
            var path = _path;
            var list = await _c.ListAsync(root.Id, path);
            if (root != _root || path != _path || _results != null || Files.SelectedItems.Count > 0) return;
            var sorted = list.OrderBy(x => x.IsDir ? 0 : 1).ThenBy(x => x.Name, StringComparer.OrdinalIgnoreCase).ToList();
            bool same = sorted.Count == _entries.Count && sorted.Zip(_entries).All(p =>
                p.First.Path == p.Second.Path && p.First.Size == p.Second.Size && p.First.MTime == p.Second.MTime && p.First.IsDir == p.Second.IsDir);
            if (same) return;
            _entries = sorted;
            Render();
        }
        catch { /* the device went away or is busy; try again next tick */ }
        finally { _refreshing = false; }
    }

    void Render()
    {
        bool hidden = HiddenBox.IsChecked == true;
        var source = (_results ?? _entries).Where(e => hidden || !e.Hidden).ToList();
        Files.ItemsSource = source.Select(e => new EntryRow(e, _results != null)).ToList();
        LocationColumn.Width = _results != null ? 220 : 0;
        ClearSearch.Visibility = _results != null ? Visibility.Visible : Visibility.Collapsed;
        EmptyText.Text = _results != null ? "No matches." : "This folder is empty.";
        EmptyText.Visibility = source.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

        var crumbs = new List<Crumb> { new(_root?.Name ?? "", "", false) };
        if (_results == null && _path.Length > 0)
        {
            var parts = _path.Split('/');
            for (int i = 0; i < parts.Length; i++) crumbs.Add(new(parts[i], string.Join('/', parts.Take(i + 1)), true));
        }
        else if (_results != null)
        {
            crumbs.Add(new($"Search results for \"{SearchBox.Text}\"{(_truncated ? " (first results only)" : "")}", _path, true));
        }
        Crumbs.ItemsSource = crumbs;
        StatusText.Text = $"{source.Count(e => e.IsDir)} folders, {source.Count(e => !e.IsDir)} files" +
                          (Writable ? " · Drag files here to send them" : " · This folder is read-only");
        UpdateButtons();
    }

    void UpdateButtons()
    {
        UpButton.IsEnabled = _path.Length > 0 || _results != null;
        DownloadButton.IsEnabled = Files.SelectedItems.Count > 0;
        SendFilesButton.IsEnabled = SendFolderButton.IsEnabled = NewFolderButton.IsEnabled = Writable && _results == null;
        SyncButton.IsEnabled = _root != null && _results == null && _c.Peer.Has("manifest");
        DeleteItem.IsEnabled = Writable && Files.SelectedItems.Count > 0;
        ClipboardButton.Visibility = _c.Peer.Has("clipboard") || _clipboard ? Visibility.Visible : Visibility.Collapsed;
        GetClipItem.IsEnabled = SendClipItem.IsEnabled = _clipboard;
        ClipboardButton.ToolTip = _clipboard ? "Clipboard sharing" : $"Clipboard sharing is off on {_c.Peer.Name}";
    }

    void Files_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        UpdateButtons();
        _ = UpdatePreview();
    }

    static readonly HashSet<string> Previewable = new(StringComparer.OrdinalIgnoreCase)
    {
        ".jpg", ".jpeg", ".png", ".gif", ".bmp", ".webp", ".heic", ".tif", ".tiff",
        ".mp4", ".mov", ".m4v", ".mkv", ".avi", ".webm", ".wmv", ".pdf",
    };

    async Task UpdatePreview()
    {
        int version = ++_previewVersion;
        var row = Files.SelectedItems.Count == 1 ? Files.SelectedItem as EntryRow : null;
        if (row == null)
        {
            PreviewPanel.Visibility = Visibility.Collapsed;
            PreviewHint.Visibility = Visibility.Visible;
            PreviewHint.Text = Files.SelectedItems.Count > 1 ? $"{Files.SelectedItems.Count} items selected" : "Select a file to preview it";
            return;
        }
        var e = row.Entry;
        PreviewHint.Visibility = Visibility.Collapsed;
        PreviewPanel.Visibility = Visibility.Visible;
        PreviewName.Text = e.Name;
        PreviewInfo.Text = e.IsDir ? "Folder" : $"{Format.Bytes(e.Size)} · {e.Modified:g}";
        PreviewOpen.Content = e.IsDir ? "Open folder" : "Open";
        PreviewImage.Source = null;
        PreviewGlyph.Text = row.Glyph;
        PreviewGlyph.Visibility = Visibility.Visible;
        if (e.IsDir || _root == null || !_c.Peer.Has("thumb") || !Previewable.Contains(System.IO.Path.GetExtension(e.Name))) return;
        await Task.Delay(150); // don't fetch while the user is arrowing through the list
        if (version != _previewVersion) return;
        PreviewBusy.Visibility = Visibility.Visible;
        var bytes = await _c.ThumbAsync(_root.Id, e.Path, 600);
        if (version != _previewVersion) return;
        PreviewBusy.Visibility = Visibility.Collapsed;
        if (bytes == null) return;
        try
        {
            var img = new System.Windows.Media.Imaging.BitmapImage();
            img.BeginInit();
            img.CacheOption = System.Windows.Media.Imaging.BitmapCacheOption.OnLoad;
            img.StreamSource = new MemoryStream(bytes);
            img.EndInit();
            img.Freeze();
            PreviewImage.Source = img;
            PreviewGlyph.Visibility = Visibility.Collapsed;
        }
        catch { }
    }

    /// Opens a remote file with this PC's default app (via a temporary copy).
    async void OpenFile_Click(object sender, RoutedEventArgs e)
    {
        if (Files.SelectedItem is not EntryRow r) return;
        if (r.Entry.IsDir) { await Open(r.Entry.Path); return; }
        await OpenRemote(r.Entry);
    }

    async Task OpenRemote(RemoteEntry entry)
    {
        if (_root == null) return;
        var dir = System.IO.Path.Combine(System.IO.Path.GetTempPath(), "LocalFiles-preview", Guid.NewGuid().ToString("N")[..8]);
        var dest = System.IO.Path.Combine(dir, entry.Name);
        SetBusy(true, $"Opening {entry.Name}…");
        try
        {
            await _c.DownloadAsync(_root.Id, entry.Path, dest, new Progress<(long done, long total)>(p =>
                StatusText.Text = p.total > 0 ? $"Opening {entry.Name}… {100 * p.done / p.total}%" : $"Opening {entry.Name}…"));
            Shell.Open(dest);
            StatusText.Text = $"Opened a copy of {entry.Name}. Use Download to keep it.";
        }
        catch (Exception ex) { AppState.ShowError(this, $"Could not open {entry.Name}: {ex.Message}"); }
        finally { SetBusy(false); }
    }

    async void Delete_Click(object sender, RoutedEventArgs e)
    {
        if (_root == null || !Writable) return;
        var items = Files.SelectedItems.Cast<EntryRow>().Select(r => r.Entry).ToList();
        if (items.Count == 0) return;
        var what = items.Count == 1 ? $"\"{items[0].Name}\"" : $"{items.Count} items";
        if (MessageBox.Show(this, $"Delete {what} on {_c.Peer.Name}? It goes to that device's Recycle Bin or Trash where it has one.",
                "LocalFiles", MessageBoxButton.OKCancel, MessageBoxImage.Warning) != MessageBoxResult.OK) return;
        try
        {
            foreach (var x in items) await _c.DeleteAsync(_root.Id, x.Path);
        }
        catch (Exception ex) { AppState.ShowError(this, $"Could not delete: {ex.Message}"); }
        if (_results != null) { _results.RemoveAll(items.Contains); Render(); }
        else await Open(_path);
    }

    void Clipboard_Click(object sender, RoutedEventArgs e)
    {
        if (ClipboardButton.ContextMenu is { } m) { m.PlacementTarget = ClipboardButton; m.IsOpen = true; }
    }

    async void GetClipboard_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            var text = await _c.GetClipboardAsync();
            if (text.Length == 0) { StatusText.Text = $"{_c.Peer.Name}'s clipboard has no text."; return; }
            Clipboard.SetText(text);
            StatusText.Text = $"Copied {_c.Peer.Name}'s clipboard here ({text.Length} characters). Paste with Ctrl+V.";
        }
        catch (Exception ex) { AppState.ShowError(this, ex.Message); }
    }

    async void SendClipboard_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            if (!Clipboard.ContainsText()) { StatusText.Text = "This PC's clipboard has no text to send."; return; }
            await _c.SetClipboardAsync(Clipboard.GetText());
            StatusText.Text = $"Sent your clipboard to {_c.Peer.Name}.";
        }
        catch (Exception ex) { AppState.ShowError(this, ex.Message); }
    }

    void SyncFolder_Click(object sender, RoutedEventArgs e)
    {
        if (_root == null) return;
        if (!S.IsTrustedBy(_c.Peer))
        {
            AppState.ShowError(this, $"To sync, this PC must be trusted by {_c.Peer.Name}. Close this window, open {_c.Peer.Name} again and tick \"Trust this PC\" when it asks for the PIN.");
            return;
        }
        var label = _path.Length == 0 ? _root.Name : _path[(_path.LastIndexOf('/') + 1)..];
        var dlg = new OpenFolderDialog { Title = $"Choose the folder on this PC to keep in sync with \"{label}\" on {_c.Peer.Name}" };
        if (dlg.ShowDialog(this) != true) return;
        var local = dlg.FolderName;
        if (S.Settings.SyncPairs.Any(p => string.Equals(p.LocalPath, local, StringComparison.OrdinalIgnoreCase)))
        {
            AppState.ShowError(this, "That folder is already being synced.");
            return;
        }
        if (_root.ReadOnly &&
            MessageBox.Show(this, $"\"{_root.Name}\" is read-only on {_c.Peer.Name}, so changes made on this PC can't go back. Sync anyway?",
                "LocalFiles", MessageBoxButton.OKCancel) != MessageBoxResult.OK) return;
        S.AddSyncPair(new SyncPair
        {
            LocalPath = local, PeerId = _c.Peer.Id, PeerName = _c.Peer.Name,
            Root = _root.Id, RootName = _root.Name, RemotePath = _path,
        });
        StatusText.Text = $"Syncing {local} with {label}. See the Sync page for progress.";
        (Application.Current as App)?.ShowMain();
        (Application.Current.MainWindow as MainWindow)?.ShowSync();
    }

    async void Up_Click(object sender, RoutedEventArgs e)
    {
        if (_results != null) { _results = null; Render(); return; }
        var i = _path.LastIndexOf('/');
        await Open(i < 0 ? "" : _path[..i]);
    }

    async void Crumb_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as Button)?.Tag is string p) await Open(p);
    }

    void Hidden_Changed(object sender, RoutedEventArgs e)
    {
        if (!IsLoaded) return;
        S.Settings.ShowHidden = HiddenBox.IsChecked == true;
        S.Settings.Save();
        Render();
    }

    async void Files_DoubleClick(object sender, MouseButtonEventArgs e)
    {
        if (Files.SelectedItem is not EntryRow r) return;
        if (r.Entry.IsDir) await Open(r.Entry.Path);
        else await OpenRemote(r.Entry);
    }

    async void Files_KeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter && Files.SelectedItem is EntryRow { Entry.IsDir: true } r) await Open(r.Entry.Path);
        if (e.Key == Key.Back) Up_Click(sender, e);
    }

    async void Search_KeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key != Key.Enter || _root == null) return;
        var q = SearchBox.Text.Trim();
        if (q.Length == 0) { _results = null; Render(); return; }
        SetBusy(true, $"Searching for \"{q}\"…");
        try
        {
            (var results, _truncated) = await _c.SearchAsync(_root.Id, _path, q);
            _results = results;
            Render();
        }
        catch (Exception ex) { AppState.ShowError(this, $"Search failed: {ex.Message}"); }
        finally { SetBusy(false); }
    }

    void ClearSearch_Click(object sender, RoutedEventArgs e)
    {
        _results = null;
        SearchBox.Text = "";
        Render();
    }

    async void ShowInFolder_Click(object sender, RoutedEventArgs e)
    {
        if (Files.SelectedItem is EntryRow r) await Open(r.Entry.ParentPath);
    }

    async void Download_Click(object sender, RoutedEventArgs e) =>
        await Download(Files.SelectedItems.Cast<EntryRow>().Select(r => r.Entry).ToList());

    // ---- transfer bar: shows right away what started, where it goes, and how far it is ----

    HashSet<Transfer>? _barBefore;
    bool _barDownload;
    string _barWhere = "";
    string? _barFolder;
    System.Windows.Threading.DispatcherTimer? _barTimer;

    void StartBar(bool download, string where, string? folder)
    {
        _barBefore = S.Transfers.Items.ToHashSet();
        _barDownload = download;
        _barWhere = where;
        _barFolder = folder;
        BarFolderButton.Visibility = folder != null ? Visibility.Visible : Visibility.Collapsed;
        TransferBar.Visibility = Visibility.Visible;
        BarText.Text = download ? "Starting download…" : "Starting to send…";
        BarSub.Text = where;
        BarProgress.IsIndeterminate = true;
        BarIcon.Text = download ? "\uE896" : "\uE898";
        _barTimer ??= new System.Windows.Threading.DispatcherTimer(TimeSpan.FromMilliseconds(250), System.Windows.Threading.DispatcherPriority.Background, (_, _) => UpdateBar(), Dispatcher);
        _barTimer.Start();
    }

    void UpdateBar()
    {
        if (_barBefore == null) return;
        var items = S.Transfers.Items.Where(t => !_barBefore.Contains(t) && t.PeerName == _c.Peer.Name && t.IsDownload == _barDownload).ToList();
        if (items.Count == 0) return;
        var what = items.Count == 1 ? items[0].Name.TrimEnd('/') : $"{items.Count} items";
        long done = items.Sum(t => Math.Max(0, t.Done)), total = items.Sum(t => Math.Max(0, t.Total));
        bool running = items.Any(t => t.IsRunning);
        var failed = items.FirstOrDefault(t => t.State == TransferState.Failed);
        BarProgress.IsIndeterminate = running && total <= 0;
        BarProgress.Value = total > 0 ? 100.0 * done / total : running ? 0 : 100;
        if (running)
        {
            var pct = total > 0 ? $" · {100 * done / total}%" : "";
            BarText.Text = (_barDownload ? $"Downloading {what}" : $"Sending {what}") + pct;
            BarSub.Text = $"{_barWhere} · {Fmt(done)}{(total > 0 ? " of " + Fmt(total) : "")}";
            return;
        }
        _barTimer?.Stop();
        BarIcon.Text = failed != null ? "\uE783" : "\uE73E";
        BarText.Text = failed != null ? $"{(_barDownload ? "Download" : "Send")} failed: {failed.Error}"
            : _barDownload ? $"Downloaded {what}" : $"Sent {what}";
        BarSub.Text = _barWhere;
        if (failed == null && items.Count == 1 && _barDownload) _barFolder = items[0].LocalPath;
    }

    static string Fmt(long b) => b < 1024 ? $"{b} B" : b < 1 << 20 ? $"{b / 1024.0:0} KB" : b < 1L << 30 ? $"{b / 1048576.0:0.0} MB" : $"{b / 1073741824.0:0.00} GB";

    void BarTransfers_Click(object sender, RoutedEventArgs e)
    {
        (Application.Current as App)?.ShowMain();
        (Application.Current.MainWindow as MainWindow)?.ShowTransfers();
    }

    void BarFolder_Click(object sender, RoutedEventArgs e)
    {
        if (_barFolder == null) return;
        try
        {
            if (File.Exists(_barFolder) || Directory.Exists(_barFolder) && _barFolder != S.Settings.DownloadsPath)
                Process.Start("explorer.exe", $"/select,\"{_barFolder}\"");
            else Process.Start("explorer.exe", $"\"{S.Settings.DownloadsPath}\"");
        }
        catch { }
    }

    void BarClose_Click(object sender, RoutedEventArgs e)
    {
        _barTimer?.Stop();
        TransferBar.Visibility = Visibility.Collapsed;
    }

    async Task Download(List<RemoteEntry> entries)
    {
        if (entries.Count == 0 || _root == null) return;
        StartBar(true, $"From {_c.Peer.Name} to your Downloads folder ({S.Settings.DownloadsPath})", S.Settings.DownloadsPath);
        StatusText.Text = entries.Count == 1 ? $"Downloading {entries[0].Name}…" : $"Downloading {entries.Count} items…";
        var ts = await Task.WhenAll(entries.Select(x => S.Transfers.DownloadAsync(_c, _root.Id, x)));
        var failed = ts.FirstOrDefault(t => t.State == TransferState.Failed);
        StatusText.Text = failed != null
            ? $"Download failed: {failed.Error}"
            : $"Saved to {S.Settings.DownloadsPath}";
    }

    async Task Send(IEnumerable<string> paths)
    {
        var list = paths.ToList();
        if (list.Count == 0 || _root == null) return;
        if (!Writable) { AppState.ShowError(this, $"\"{_root.Name}\" is read-only on {_c.Peer.Name}."); return; }
        var target = _path;
        StartBar(false, $"To {_c.Peer.Name} › {_root.Name}{(target.Length > 0 ? " › " + target.Replace("/", " › ") : "")}", null);
        StatusText.Text = $"Sending {list.Count} item(s) to {_c.Peer.Name}…";
        var ts = await S.Transfers.UploadAsync(_c, _root.Id, target, list);
        var failed = ts.FirstOrDefault(t => t.State == TransferState.Failed);
        StatusText.Text = failed != null ? $"Send failed: {failed.Error}" : $"Sent to {_c.Peer.Name}";
        if (_path == target && _results == null) await Open(_path);
    }

    async void SendFiles_Click(object sender, RoutedEventArgs e)
    {
        var dlg = new OpenFileDialog { Multiselect = true, Title = $"Send files to {_c.Peer.Name}" };
        if (dlg.ShowDialog(this) == true) await Send(dlg.FileNames);
    }

    async void SendFolder_Click(object sender, RoutedEventArgs e)
    {
        var dlg = new OpenFolderDialog { Multiselect = true, Title = $"Send folders to {_c.Peer.Name}" };
        if (dlg.ShowDialog(this) == true) await Send(dlg.FolderNames);
    }

    async void NewFolder_Click(object sender, RoutedEventArgs e)
    {
        if (_root == null) return;
        var name = InputDialog.Ask(this, "New folder", "Folder name:");
        if (string.IsNullOrWhiteSpace(name)) return;
        try
        {
            await _c.MkdirAsync(_root.Id, _path, name);
            await Open(_path);
        }
        catch (Exception ex) { AppState.ShowError(this, $"Could not create the folder: {ex.Message}"); }
    }

    void Window_DragEnter(object sender, DragEventArgs e)
    {
        bool ok = e.Data.GetDataPresent(DataFormats.FileDrop) && Writable && _results == null;
        e.Effects = ok ? DragDropEffects.Copy : DragDropEffects.None;
        DropOverlay.Visibility = ok ? Visibility.Visible : Visibility.Collapsed;
    }

    void Window_DragLeave(object sender, DragEventArgs e) => DropOverlay.Visibility = Visibility.Collapsed;

    async void Window_Drop(object sender, DragEventArgs e)
    {
        DropOverlay.Visibility = Visibility.Collapsed;
        if (e.Data.GetData(DataFormats.FileDrop) is string[] files) await Send(files);
    }
}
