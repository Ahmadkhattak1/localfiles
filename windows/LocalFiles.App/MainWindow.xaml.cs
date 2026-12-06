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
        AllowUploads.IsChecked = S.Settings.AllowUploads;
        S.Changed += Refresh;
        S.Peers.CollectionChanged += (_, _) => Refresh();
        S.Transfers.Items.CollectionChanged += (_, _) => Refresh();
        Refresh();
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
        FolderList.ItemsSource = S.Settings.SharedFolders.ToList();
        var clients = S.ConnectedClients;
        ClientList.ItemsSource = clients.Count == 0 ? new[] { "None yet" } : clients;
        NoTransfers.Visibility = S.Transfers.Items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    void Nav_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (DevicesPage == null) return;
        DevicesPage.Visibility = Nav.SelectedIndex == 0 ? Visibility.Visible : Visibility.Collapsed;
        SharePage.Visibility = Nav.SelectedIndex == 1 ? Visibility.Visible : Visibility.Collapsed;
        TransfersPage.Visibility = Nav.SelectedIndex == 2 ? Visibility.Visible : Visibility.Collapsed;
        Refresh();
    }

    public void ShowTransfers() => Nav.SelectedIndex = 2;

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
        var client = new PeerClient(peer, S.Settings.DeviceName);
        string? error = null;
        if (S.Settings.SavedPins.TryGetValue(peer.Id, out var saved))
        {
            try { await client.LoginAsync(saved); }
            catch (PeerException ex)
            {
                if (ex.Status == 401) { S.Settings.SavedPins.Remove(peer.Id); S.Settings.Save(); }
                error = ex.Status == 401 ? "The saved PIN no longer works." : ex.Message;
            }
            catch (Exception ex) { error = $"Could not reach {peer.Name}: {ex.Message}"; }
        }
        while (client.Token == null)
        {
            var dlg = new PinDialog(peer.Name, error) { Owner = this };
            if (dlg.ShowDialog() != true) { client.Dispose(); return; }
            try
            {
                await client.LoginAsync(dlg.Pin);
                if (dlg.Remember) { S.Settings.SavedPins[peer.Id] = dlg.Pin; S.Settings.Save(); }
            }
            catch (PeerException ex) { error = ex.Message; }
            catch (Exception ex) { error = $"Could not reach {peer.Name}: {ex.Message}"; }
        }
        var w = new BrowserWindow(client);
        w.Show();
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

    void AllowUploads_Changed(object sender, RoutedEventArgs e)
    {
        if (IsLoaded) S.SetAllowUploads(AllowUploads.IsChecked == true);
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
        if (FolderList.SelectedItem is string f)
            S.SetSharedFolders(S.Settings.SharedFolders.Where(x => x != f).ToList());
    }

    // ---- Transfers ----------------------------------------------------------

    void ClearFinished_Click(object sender, RoutedEventArgs e) => S.Transfers.ClearFinished();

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
