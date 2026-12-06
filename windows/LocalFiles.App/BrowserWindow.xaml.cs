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
    bool _allowUploads;
    RemoteRoot? _root;
    string _path = "";
    List<RemoteEntry> _entries = [];
    List<RemoteEntry>? _results;
    bool _truncated;

    public BrowserWindow(PeerClient client)
    {
        InitializeComponent();
        _c = client;
        Title = $"{client.Peer.Name} — LocalFiles";
        DropText.Text = $"Drop to send to {client.Peer.Name}";
        HiddenBox.IsChecked = S.Settings.ShowHidden;
        SearchBox.TextChanged += (_, _) => SearchHint.Visibility = SearchBox.Text.Length == 0 ? Visibility.Visible : Visibility.Collapsed;
        Loaded += async (_, _) => await LoadRoots();
        Closed += (_, _) => _c.Dispose();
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
            (_roots, _allowUploads) = await _c.RootsAsync();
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
                          (_allowUploads ? " · Drag files here to send them" : " · This device doesn't accept files");
        UpdateButtons();
    }

    void UpdateButtons()
    {
        UpButton.IsEnabled = _path.Length > 0 || _results != null;
        DownloadButton.IsEnabled = Files.SelectedItems.Count > 0;
        SendFilesButton.IsEnabled = SendFolderButton.IsEnabled = NewFolderButton.IsEnabled = _allowUploads && _root != null && _results == null;
    }

    void Files_SelectionChanged(object sender, SelectionChangedEventArgs e) => UpdateButtons();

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
        else await Download([r.Entry]);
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

    async Task Download(List<RemoteEntry> entries)
    {
        if (entries.Count == 0 || _root == null) return;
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
        if (!_allowUploads) { AppState.ShowError(this, $"{_c.Peer.Name} doesn't accept files. Turn it on there under sharing settings."); return; }
        var target = _path;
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
        bool ok = e.Data.GetDataPresent(DataFormats.FileDrop) && _allowUploads && _results == null;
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
