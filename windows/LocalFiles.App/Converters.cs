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
