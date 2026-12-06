using System.Windows;

namespace LocalFiles.App;

public partial class App : Application
{
    public static AppState State { get; private set; } = null!;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        State = new AppState(System.Threading.SynchronizationContext.Current);
        var w = new MainWindow();
        MainWindow = w;
        w.Show();
        State.Start();
    }

    protected override void OnExit(ExitEventArgs e)
    {
        State?.Dispose();
        base.OnExit(e);
    }
}
