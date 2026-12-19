using System.Globalization;
using System.Windows;
using System.Windows.Data;

namespace LocalFiles.App;

public sealed class BoolVisConverter : IValueConverter
{
    public object Convert(object value, Type t, object p, CultureInfo c) => value is true ? Visibility.Visible : Visibility.Collapsed;
    public object ConvertBack(object value, Type t, object p, CultureInfo c) => throw new NotSupportedException();
}

public sealed class PlatformGlyphConverter : IValueConverter
{
    public object Convert(object value, Type t, object p, CultureInfo c) => value as string switch
    {
        "ios" or "android" => "\uE8EA",   // phone
        "macos" => "\uE7F8",              // laptop
        _ => "\uE7F4",                    // desktop
    };
    public object ConvertBack(object value, Type t, object p, CultureInfo c) => throw new NotSupportedException();
}

/// "● Connected" status for a device card; re-evaluated when the list refreshes.
public sealed class PeerStatusConverter : IValueConverter
{
    public object Convert(object value, Type t, object p, CultureInfo c)
    {
        if (value is not LocalFiles.Core.PeerInfo peer || App.State == null) return "";
        if (p as string == "error") return App.State.LinkError(peer.Id) ?? "";
        bool to = App.State.IsConnectedTo(peer.Id), from = App.State.IsConnectedFrom(peer.Id);
        if (p as string == "detail")
            return (to, from) switch
            {
                (true, true) => "You can open its files, and it can open this PC's.",
                (false, true) => "Click Open to open its files too.",
                _ => "",
            };
        return (to, from) switch
        {
            (true, true) => "⇄  Sharing both ways",
            (true, false) => "→  You can open its files",
            (false, true) => "←  It can open this PC's files",
            _ => "",
        };
    }
    public object ConvertBack(object value, Type t, object p, CultureInfo c) => throw new NotSupportedException();
}

public static class Glyphs
{
    public static string ForFile(string name, bool dir)
    {
        if (dir) return "\uE8B7";
        var ext = System.IO.Path.GetExtension(name).ToLowerInvariant();
        return ext switch
        {
            ".jpg" or ".jpeg" or ".png" or ".gif" or ".heic" or ".webp" or ".bmp" => "\uEB9F",
            ".mp4" or ".mov" or ".mkv" or ".avi" or ".webm" => "\uE714",
            ".mp3" or ".wav" or ".m4a" or ".flac" or ".aac" => "\uE8D6",
            ".zip" or ".rar" or ".7z" or ".tar" or ".gz" or ".dmg" or ".iso" => "\uF012",
            _ => "\uE8A5",
        };
    }
}
