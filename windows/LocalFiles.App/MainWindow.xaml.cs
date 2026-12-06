using System.Diagnostics;
using System.Windows;
using System.Windows.Controls;
using LocalFiles.Core;
using Microsoft.Win32;

namespace LocalFiles.App;

public partial class MainWindow : Window
{
    static AppState S => App.State;

    public MainWindow()
    {
        InitializeComponent();
        PeerList.ItemsSource = S.Peers;
        TransferList.ItemsSource = S.Transfers.Items;
        ActivityList.ItemsSource = S.Activity;
        NameBox.Text = S.Settings.DeviceName;
        PinBox.Text = S.Settings.Pin;
        ClipboardBox.IsChecked = S.Settings.ClipboardEnabled;
        S.Changed += Refresh;
        S.Peers.CollectionChanged += (_, _) => Refresh();
        S.Transfers.Items.CollectionChanged += (_, _) => Refresh();
        Refresh();
        Updater.Changed += () => Dispatcher.BeginInvoke(ShowUpdate);
        ShowUpdate();
    }

    void ShowUpdate()
    {
        var st = Updater.State;
        UpdateCard.Visibility = st == Updater.Phase.Idle ? Visibility.Collapsed : Visibility.Visible;
        UpdateProgress.Visibility = st == Updater.Phase.Downloading ? Visibility.Visible : Visibility.Collapsed;
        UpdateProgress.Value = Updater.Progress;
        (UpdateTitle.Text, UpdateSub.Text) = st switch
        {
            Updater.Phase.Downloading => ($"Downloading {Updater.Latest}…", $"{Updater.Progress:P0}"),
            Updater.Phase.Installing => ($"Installing {Updater.Latest}…", "LocalFiles will reopen in a moment"),
            Updater.Phase.Failed => ("Update didn't finish", "Click to get it from GitHub instead"),
            _ when !Updater.Installed => ($"Version {Updater.Latest} is out", "Click to download it from GitHub"),
            _ => ($"Update to {Updater.Latest}", "Click to install and restart"),
        };
        UpdateCard.ToolTip = $"You have {Updater.Current}. Release notes: {Updater.ReleasePage}";
    }

    void Update_Click(object sender, System.Windows.Input.MouseButtonEventArgs e)
    {
        if (Updater.State == Updater.Phase.Failed) Updater.Open(Updater.ReleasePage);
        else _ = Updater.UpdateNowAsync();
    }

    void Refresh()
    {
        NoDevices.Visibility = S.Peers.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        ScanProgress.Visibility = S.Discovery.Scanning ? Visibility.Visible : Visibility.Collapsed;
        ScanButton.IsEnabled = !S.Discovery.Scanning;
        DiscoveryError.Visibility = S.Discovery.LastError != null ? Visibility.Visible : Visibility.Collapsed;
        DiscoveryErrorText.Text = S.Discovery.LastError ?? "";

        SharingDot.Visibility = S.Sharing ? Visibility.Visible : Visibility.Collapsed;
        SharingTitle.Text = S.Sharing ? "Sharing is on" : "Sharing is off";
        SharingSub.Text = S.Sharing
            ? $"Devices on this network can see \"{S.Settings.DeviceName}\" and open it with the PIN."
            : "Turn on to let your other devices browse this PC and send files to it.";
        SharingButton.Content = S.Sharing ? "Turn off" : "Turn on";
        SharingCard.Background = S.Sharing ? (System.Windows.Media.Brush)FindResource("AccentLight") : (System.Windows.Media.Brush)FindResource("Card");
        ServerErrorText.Text = S.ServerError ?? "";
        ServerErrorText.Visibility = S.ServerError != null ? Visibility.Visible : Visibility.Collapsed;
        AddressText.Text = S.Sharing
            ? string.Join("\n", Discovery.LocalAddresses().Select(a => $"{a}:{S.Port}"))
            : "Shown when sharing is on";
        FolderList.ItemsSource = S.Settings.SharedFolders.Select(f => new FolderRow(f, S.IsReadOnly(f))).ToList();
        var trusted = S.TrustedDevices.OrderByDescending(t => t.LastSeen).Select(t => new TrustedRow(t.ClientId, t.ClientName, t.LastSeen.ToLocalTime())).ToList();
        TrustedList.ItemsSource = trusted;
        NoTrusted.Visibility = trusted.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        var pairs = S.Settings.SyncPairs.Select(p => new SyncRow(p)).ToList();
        SyncList.ItemsSource = pairs;
        NoSync.Visibility = pairs.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        SyncNowButton.IsEnabled = !S.Syncing && pairs.Count > 0;
        SyncNowButton.Content = S.Syncing ? "Syncing…" : "Sync now";
        var clients = S.ConnectedClients;
        ClientList.ItemsSource = clients.Count == 0 ? new[] { "Nobody right now" } : clients;
        PeerList.Items.Refresh(); // re-evaluates the "Connected" badges
        var incoming = S.IncomingOnly;
        IncomingCard.Visibility = incoming.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        IncomingText.Text = string.Join(", ", incoming.Select(c => $"{c.Name} ({c.Address})"));
        if (S.Peers.Count == 0 && incoming.Count > 0) NoDevices.Visibility = Visibility.Collapsed;
        var lines = new List<string>();
        foreach (var p in S.Peers)
        {
            bool to = S.IsConnectedTo(p.Id), from = S.IsConnectedFrom(p.Id);
            if (to && from) lines.Add($"{p.Name}  ⇄  this PC");
            else if (to) lines.Add($"This PC  →  {p.Name}");
            else if (from) lines.Add($"{p.Name}  →  this PC");
        }
        lines.AddRange(incoming.Select(c => $"{c.Name}  →  this PC"));
        if (lines.Count > 0 && S.Settings.ClipboardEnabled && S.ClipboardTargets > 0) lines.Add("Clipboard is shared: copy on one, paste on the other.");
        ConnectedCard.Visibility = lines.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        ConnectedText.Text = string.Join("\n", lines);
        FirewallCard.Visibility = S.Sharing && !Firewall.IsAllowed() ? Visibility.Visible : Visibility.Collapsed;
        var targets = S.ClipboardTargets;
        ClipboardHint.Text = !S.Settings.ClipboardEnabled ? "Turn it on here and on your other devices."
            : !S.Sharing ? "Turn on sharing above too, so text copied on your other devices can arrive here."
            : targets > 0 ? $"Copies go to {targets} connected device{(targets == 1 ? "" : "s")} right away."
            : "Waiting for a connected device with clipboard sharing on. Open your other device once here and tick \"Trust this PC\" so it stays connected.";
        NoTransfers.Visibility = S.Transfers.Items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    async void AllowFirewall_Click(object sender, RoutedEventArgs e)
    {
        if (!await Firewall.AllowAsync()) AppState.ShowError(this, "LocalFiles wasn't added to Windows Firewall. You can allow it in Windows Security › Firewall & network protection › Allow an app through firewall.");
        Refresh();
    }

    void Nav_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (DevicesPage == null) return;
        DevicesPage.Visibility = Nav.SelectedIndex == 0 ? Visibility.Visible : Visibility.Collapsed;
        SharePage.Visibility = Nav.SelectedIndex == 1 ? Visibility.Visible : Visibility.Collapsed;
        TransfersPage.Visibility = Nav.SelectedIndex == 2 ? Visibility.Visible : Visibility.Collapsed;
        SyncPage.Visibility = Nav.SelectedIndex == 3 ? Visibility.Visible : Visibility.Collapsed;
        Refresh();
    }

    public void ShowTransfers() => Nav.SelectedIndex = 2;
    public void ShowSync() => Nav.SelectedIndex = 3;

    // ---- Devices ------------------------------------------------------------

    void Refresh_Click(object sender, RoutedEventArgs e) => S.Discovery.Refresh();

    async void AddByIp_Click(object sender, RoutedEventArgs e)
    {
        var address = InputDialog.Ask(this, "Add device by IP address",
            $"Enter the address shown on the other device under sharing, for example 192.168.1.20 or 192.168.1.20:{Protocol.DefaultPort}.");
        if (string.IsNullOrWhiteSpace(address)) return;
        var info = await S.AddManualPeerAsync(address);
        if (info == null) AppState.ShowError(this, $"No LocalFiles device answered at {address}. Is sharing turned on there, and are both on the same network?");
    }

    async void Scan_Click(object sender, RoutedEventArgs e)
    {
        var n = await S.Discovery.ScanSubnetAsync();
        if (n == 0) AppState.ShowError(this, "The scan didn't find any devices. Make sure sharing is turned on on the other device.");
    }

    void Peer_Click(object sender, System.Windows.Input.MouseButtonEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is PeerInfo p) _ = OpenPeer(p);
    }

    void Open_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is PeerInfo p) _ = OpenPeer(p);
    }

    void Forget_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is PeerInfo p) S.ForgetManualPeer(p);
    }

    async Task OpenPeer(PeerInfo peer)
    {
        var client = await S.ConnectAsync(peer, this);
        if (client == null) return;
        new BrowserWindow(client).Show();
    }

    void Peer_DragEnter(object sender, DragEventArgs e)
    {
        e.Effects = e.Data.GetDataPresent(DataFormats.FileDrop) ? DragDropEffects.Copy : DragDropEffects.None;
        e.Handled = true;
    }

    async void Peer_Drop(object sender, DragEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is not PeerInfo p || e.Data.GetData(DataFormats.FileDrop) is not string[] files) return;
        await SendTo.SendAsync(this, p, files);
    }

    // ---- Share --------------------------------------------------------------

    void ToggleSharing_Click(object sender, RoutedEventArgs e)
    {
        if (S.Sharing) S.StopSharing(); else S.StartSharing();
    }

    void SaveName_Click(object sender, RoutedEventArgs e)
    {
        if (!string.IsNullOrWhiteSpace(NameBox.Text)) S.SetDeviceName(NameBox.Text);
    }

    void SavePin_Click(object sender, RoutedEventArgs e)
    {
        var pin = PinBox.Text.Trim();
        if (pin.Length < 4) { AppState.ShowError(this, "The PIN needs at least 4 characters."); return; }
        S.SetPin(pin);
        MessageBox.Show(this, "PIN saved. Devices that were connected will need the new PIN.", "LocalFiles");
    }

    void CopyPin_Click(object sender, RoutedEventArgs e) => Clipboard.SetText(S.Settings.Pin);

    void Clipboard_Changed(object sender, RoutedEventArgs e)
    {
        if (IsLoaded) S.SetClipboardEnabled(ClipboardBox.IsChecked == true);
    }

    void ReadOnly_Click(object sender, RoutedEventArgs e)
    {
        if (sender is CheckBox { DataContext: FolderRow f } cb) S.SetReadOnly(f.Path, cb.IsChecked == true);
    }

    void RemoveTrusted_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is TrustedRow t &&
            MessageBox.Show(this, $"Remove {t.ClientName}? It will need the PIN to connect again.", "LocalFiles", MessageBoxButton.OKCancel) == MessageBoxResult.OK)
            S.RemoveTrusted(t.ClientId);
    }

    void AddFolder_Click(object sender, RoutedEventArgs e)
    {
        var dlg = new OpenFolderDialog { Title = "Choose a folder to share", Multiselect = true };
        if (dlg.ShowDialog(this) != true) return;
        var list = S.Settings.SharedFolders.ToList();
        foreach (var f in dlg.FolderNames) if (!list.Contains(f, StringComparer.OrdinalIgnoreCase)) list.Add(f);
        S.SetSharedFolders(list);
    }

    void RemoveFolder_Click(object sender, RoutedEventArgs e)
    {
        if (FolderList.SelectedItem is FolderRow f)
            S.SetSharedFolders(S.Settings.SharedFolders.Where(x => x != f.Path).ToList());
    }

    // ---- Transfers ----------------------------------------------------------

    void ClearFinished_Click(object sender, RoutedEventArgs e) => S.Transfers.ClearFinished();

    // ---- Sync ---------------------------------------------------------------

    async void SyncNow_Click(object sender, RoutedEventArgs e) => await S.SyncAllAsync();

    void ToggleSync_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is SyncRow r) S.SetSyncEnabled(r.Pair.Id, !r.Pair.Enabled);
    }

    void OpenSyncFolder_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is SyncRow r) Shell.Open(r.Pair.LocalPath);
    }

    void RemoveSync_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is SyncRow r &&
            MessageBox.Show(this, "Stop syncing this folder? No files are deleted on either side.", "LocalFiles", MessageBoxButton.OKCancel) == MessageBoxResult.OK)
            S.RemoveSyncPair(r.Pair.Id);
    }

    void OpenDownloads_Click(object sender, RoutedEventArgs e)
    {
        Directory.CreateDirectory(S.Settings.DownloadsPath);
        Shell.Open(S.Settings.DownloadsPath);
    }

    void CancelTransfer_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is Transfer t) t.Cts.Cancel();
    }

    void OpenTransfer_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is Transfer { LocalPath: string p }) Shell.Open(p);
    }

    void RevealTransfer_Click(object sender, RoutedEventArgs e)
    {
        if ((sender as FrameworkElement)?.DataContext is Transfer { LocalPath: string p }) Shell.Reveal(p);
    }
}

public sealed record FolderRow(string Path, bool ReadOnly);
public sealed record TrustedRow(string ClientId, string ClientName, DateTime LastSeen);

public sealed class SyncRow(SyncPair p)
{
    public SyncPair Pair { get; } = p;
    public string Title => $"{System.IO.Path.GetFileName(System.IO.Path.TrimEndingDirectorySeparator(p.LocalPath))}  ⇄  {p.PeerName}";
    public string Detail => $"{p.LocalPath}  ⇄  {p.PeerName}: {p.RootName}/{p.RemotePath}";
    public string Status => !p.Enabled ? "Paused" :
        (p.LastSync is DateTime t ? $"Last synced {t.ToLocalTime():g}. " : "") + (p.LastResult ?? "Waiting for first sync");
    public string ToggleText => p.Enabled ? "Pause" : "Resume";
}

public static class Shell
{
    public static void Open(string path)
    {
        try { Process.Start(new ProcessStartInfo(path) { UseShellExecute = true }); } catch { }
    }

    public static void Reveal(string path)
    {
        try { Process.Start("explorer.exe", $"/select,\"{path}\""); } catch { }
    }
}
