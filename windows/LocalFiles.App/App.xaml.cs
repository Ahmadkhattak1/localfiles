using System.Windows;
using System.Windows.Threading;
using Forms = System.Windows.Forms;

namespace LocalFiles.App;

public partial class App : Application
{
    public static AppState State { get; private set; } = null!;
    Forms.NotifyIcon? _tray;
    bool _quitting;
    bool _toldAboutTray;

    static Mutex? _single;
    static System.Windows.Interop.HwndSource? _clipWatcher;

    protected override void OnStartup(StartupEventArgs e)
    {
        // One LocalFiles per user. A second launch (from the Start menu or "Send to") hands over to the first.
        var sendFiles = e.Args.SkipWhile(a => a != "--send").Skip(1).ToList();
        var syncFolder = e.Args.SkipWhile(a => a != "--sync").Skip(1).FirstOrDefault();
        _single = new Mutex(true, "LocalFiles-single-instance-" + Environment.UserName, out bool first);
        if (!first)
        {
            SendTo.ForwardToRunningInstance(syncFolder != null ? [SendTo.SyncMarker, syncFolder] : sendFiles);
            Shutdown();
            return;
        }

        // Never vanish silently: log everything, and keep running where we can.
        DispatcherUnhandledException += OnUiException;
        AppDomain.CurrentDomain.UnhandledException += (_, a) => Log.Write($"FATAL {a.ExceptionObject}");
        TaskScheduler.UnobservedTaskException += (_, a) => { Log.Write($"Unobserved task: {a.Exception}"); a.SetObserved(); };
        Log.Write($"LocalFiles {typeof(App).Assembly.GetName().Version} starting on {Environment.OSVersion}");

        base.OnStartup(e);
        ShutdownMode = ShutdownMode.OnExplicitShutdown;
        State = new AppState(System.Threading.SynchronizationContext.Current);
        var w = new MainWindow();
        MainWindow = w;
        w.Closing += MainWindow_Closing;
        w.Show();
        SetUpTray();
        try { State.Start(); } catch (Exception ex) { Log.Write($"Start failed: {ex}"); }
        SendTo.Listen();
        Updater.Start();
        if (sendFiles.Count > 0) _ = SendTo.PickAndSendAsync(sendFiles);
        if (syncFolder != null) _ = SendTo.PickAndSyncAsync(syncFolder);
        try { _clipWatcher = ClipboardWatcher.Start(() => State.OnLocalClipboardChanged()); }
        catch (Exception ex) { Log.Write($"Clipboard watcher failed: {ex}"); }
    }

    void OnUiException(object sender, DispatcherUnhandledExceptionEventArgs e)
    {
        Log.Write($"UI error: {e.Exception}");
        e.Handled = true;
        try
        {
            MessageBox.Show($"Something went wrong, but LocalFiles is still running.\n\n{e.Exception.Message}\n\nDetails were saved to {Log.FilePath}",
                "LocalFiles", MessageBoxButton.OK, MessageBoxImage.Warning);
        }
        catch { }
    }

    void SetUpTray()
    {
        try
        {
            var menu = new Forms.ContextMenuStrip();
            menu.Items.Add("Open LocalFiles", null, (_, _) => ShowMain());
            var share = new Forms.ToolStripMenuItem("Share this PC") { CheckOnClick = false };
            share.Click += (_, _) => { if (State.Sharing) State.StopSharing(); else State.StartSharing(); };
            menu.Items.Add(share);
            menu.Items.Add(new Forms.ToolStripSeparator());
            menu.Items.Add("Quit", null, (_, _) => Quit());
            menu.Opening += (_, _) => share.Checked = State.Sharing;

            using var stream = GetResourceStream(new Uri("pack://application:,,,/app.ico"))?.Stream;
            _tray = new Forms.NotifyIcon
            {
                Icon = stream != null ? new System.Drawing.Icon(stream) : System.Drawing.SystemIcons.Application,
                Text = "LocalFiles",
                ContextMenuStrip = menu,
                Visible = true,
            };
            _tray.DoubleClick += (_, _) => ShowMain();
            _tray.MouseClick += (_, a) => { if (a.Button == Forms.MouseButtons.Left) ShowMain(); };
            State.Changed += () => { if (_tray != null) _tray.Text = State.Sharing ? "LocalFiles — sharing on" : "LocalFiles"; };
        }
        catch (Exception ex)
        {
            Log.Write($"Tray icon failed: {ex}");
        }
    }

    public void ShowMain()
    {
        var w = MainWindow;
        if (w == null) return;
        w.Show();
        if (w.WindowState == WindowState.Minimized) w.WindowState = WindowState.Normal;
        w.Activate();
    }

    void MainWindow_Closing(object? sender, System.ComponentModel.CancelEventArgs e)
    {
        if (_quitting || _tray == null) { Quit(); return; }
        // Keep running in the tray so sharing and transfers continue.
        e.Cancel = true;
        MainWindow?.Hide();
        if (!_toldAboutTray)
        {
            _toldAboutTray = true;
            try { _tray.ShowBalloonTip(4000, "LocalFiles is still running", "It's in the system tray. Right-click the icon to quit.", Forms.ToolTipIcon.Info); } catch { }
        }
    }

    public void Quit()
    {
        _quitting = true;
        try { if (_tray != null) { _tray.Visible = false; _tray.Dispose(); } } catch { }
        Shutdown();
    }

    protected override void OnExit(ExitEventArgs e)
    {
        Log.Write("Exiting");
        try { State?.Dispose(); } catch { }
        base.OnExit(e);
    }
}
