using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using LocalFiles.Core;

namespace LocalFiles.App;

/// Small code-only dialogs (no XAML needed).
public sealed class PinDialog : Window
{
    readonly PasswordBox _pin = new() { FontSize = 18, Margin = new Thickness(0, 10, 0, 4) };
    readonly CheckBox _remember = new() { IsChecked = true, Margin = new Thickness(0, 8, 0, 0) };
    public string Pin => _pin.Password.Trim();
    public bool Remember => _remember.IsChecked == true;

    public PinDialog(string peerName, string? error)
    {
        Title = $"Connect to {peerName}";
        _remember.Content = new TextBlock { Text = $"Trust this PC: {peerName} won't ask for the PIN again", TextWrapping = TextWrapping.Wrap };
        Width = 380; SizeToContent = SizeToContent.Height; ResizeMode = ResizeMode.NoResize;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        var panel = new StackPanel { Margin = new Thickness(20) };
        panel.Children.Add(new TextBlock { Text = "Enter the PIN shown on that device under sharing.", TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(_pin);
        if (error != null) panel.Children.Add(new TextBlock { Text = error, Foreground = System.Windows.Media.Brushes.Firebrick, TextWrapping = TextWrapping.Wrap });
        panel.Children.Add(_remember);
        panel.Children.Add(Buttons(this, "Connect"));
        Content = panel;
        Loaded += (_, _) => _pin.Focus();
    }

    internal static StackPanel Buttons(Window w, string ok)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, Margin = new Thickness(0, 16, 0, 0) };
        var cancel = new Button { Content = "Cancel", IsCancel = true };
        var okb = new Button { Content = ok, IsDefault = true, Margin = new Thickness(0) };
        okb.Style = (Style)Application.Current.FindResource("Primary");
        okb.Click += (_, _) => w.DialogResult = true;
        row.Children.Add(cancel);
        row.Children.Add(okb);
        return row;
    }
}

public sealed class InputDialog : Window
{
    readonly TextBox _box = new() { Margin = new Thickness(0, 10, 0, 0) };

    InputDialog(string title, string prompt, string initial)
    {
        Title = title;
        Width = 420; SizeToContent = SizeToContent.Height; ResizeMode = ResizeMode.NoResize;
        WindowStartupLocation = WindowStartupLocation.CenterOwner;
        var panel = new StackPanel { Margin = new Thickness(20) };
        panel.Children.Add(new TextBlock { Text = prompt, TextWrapping = TextWrapping.Wrap });
        _box.Text = initial;
        panel.Children.Add(_box);
        panel.Children.Add(PinDialog.Buttons(this, "OK"));
        Content = panel;
        Loaded += (_, _) => { _box.Focus(); _box.SelectAll(); };
    }

    public static string? Ask(Window owner, string title, string prompt, string initial = "")
    {
        var d = new InputDialog(title, prompt, initial) { Owner = owner };
        return d.ShowDialog() == true ? d._box.Text.Trim() : null;
    }
}

/// Picks one device from a list.
public sealed class DevicePicker : Window
{
    readonly ListBox _list = new() { MinHeight = 140, MaxHeight = 320, Margin = new Thickness(0, 10, 0, 0), DisplayMemberPath = "Name" };
    public PeerInfo? Selected => _list.SelectedItem as PeerInfo;

    public DevicePicker(string prompt, IEnumerable<PeerInfo> peers)
    {
        Title = "LocalFiles";
        Width = 420; SizeToContent = SizeToContent.Height; ResizeMode = ResizeMode.NoResize;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;
        Topmost = true;
        var panel = new StackPanel { Margin = new Thickness(20) };
        panel.Children.Add(new TextBlock { Text = prompt, TextWrapping = TextWrapping.Wrap });
        _list.ItemsSource = peers.ToList();
        _list.SelectedIndex = 0;
        _list.MouseDoubleClick += (_, _) => { if (Selected != null) DialogResult = true; };
        panel.Children.Add(_list);
        panel.Children.Add(PinDialog.Buttons(this, "Send"));
        Content = panel;
    }
}
