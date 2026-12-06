using LocalFiles.Core;

// Headless LocalFiles server: shares one folder with a PIN. Handy on servers and for interop tests.
// Usage: localfiles-server <folder> <pin> [port] [name]   (add --readonly anywhere to share read-only)
//        localfiles-server --browse     (lists devices found on the network for 8 seconds)
if (args.Length == 1 && args[0] == "--browse")
{
    using var d = new Discovery("browser-" + Guid.NewGuid().ToString("N")[..6]);
    d.Log += m => Console.WriteLine(m);
    d.Changed += () => { foreach (var p in d.Peers) Console.WriteLine($"found {p.Name} ({p.PlatformLabel}) at {p.Address}"); };
    d.Start();
    await Task.Delay(8000);
    Console.WriteLine($"{d.Peers.Count} device(s)");
    return 0;
}
bool readOnly = args.Contains("--readonly");
args = args.Where(a => a != "--readonly").ToArray();
if (args.Length < 2)
{
    Console.Error.WriteLine("Usage: localfiles-server <folder> <pin> [port] [name]");
    return 2;
}
var folder = Path.GetFullPath(args[0]);
var port = args.Length > 2 ? int.Parse(args[2]) : Protocol.DefaultPort;
var name = args.Length > 3 ? args[3] : Environment.MachineName;
var id = "cli-" + Environment.MachineName.ToLowerInvariant();
var cert = Identity.LoadOrCreate(Path.Combine(Path.GetTempPath(), $"localfiles-cli-{id}.pfx"), id);
using var server = new FileServer(id, name, OperatingSystem.IsWindows() ? "windows" : OperatingSystem.IsMacOS() ? "macos" : "linux",
    args[1], [new SharedRoot("r0", Path.GetFileName(folder), folder, readOnly)], cert);
server.ClipboardEnabled = true;
string clip = "hello from the CLI";
server.ClipboardRead = () => clip;
server.ClipboardWrite = t => { clip = t; Console.WriteLine($"clipboard: {t}"); return true; };
server.Activity += m => Console.WriteLine(m);
var actual = server.Start(port);
using var discovery = new Discovery(id);
discovery.Log += m => Console.WriteLine(m);
discovery.Start();
discovery.Announce(name, actual, server.Fingerprint);
Console.WriteLine($"Sharing {folder} on port {actual}{(readOnly ? " (read-only)" : "")}, fingerprint {server.Fingerprint}");
var done = new TaskCompletionSource();
Console.CancelKeyPress += (_, e) => { e.Cancel = true; done.TrySetResult(); };
await done.Task;
return 0;
