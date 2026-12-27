using ColorLink.Core;
using Microsoft.Win32;
using Windows.Management.Deployment;

namespace ColorLink.App;

/// <summary>开机自启：写 HKCU\...\Run，不需要管理员权限</summary>
static class Autostart
{
    const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    const string Name = "ColorLink";

    static string Command => $"\"{Environment.ProcessPath}\" --background";

    public static bool Enabled
    {
        get
        {
            using var key = Registry.CurrentUser.OpenSubKey(RunKey);
            return key?.GetValue(Name) is string s && s.Equals(Command, StringComparison.OrdinalIgnoreCase);
        }
        set
        {
            using var key = Registry.CurrentUser.CreateSubKey(RunKey);
            if (value) key.SetValue(Name, Command);
            else key.DeleteValue(Name, false);
        }
    }

    /// <summary>第一次运行时默认打开开机自启（Mac 版也是这样），之后尊重用户的选择</summary>
    public static void EnableOnFirstRun()
    {
        if (Settings.Shared.GetBool("autostartInitialized", false)) return;
        Settings.Shared.SetBool("autostartInitialized", true);
        try { Enabled = true; } catch (Exception e) { AppLog.Write($"设置开机自启失败：{e.Message}"); }
    }
}

/// <summary>
/// 资源管理器右键里「发给手机」的入口，只留一个：装了第一级菜单（ColorLinkShell，见 tools/context-menu.ps1）就用它；
/// 没装就在「发送到」子菜单里放一个快捷方式，指向 ColorLink.exe --send。
/// ColorLink 只允许一个实例，第二个实例把文件列表转给正在运行的那个。
/// </summary>
static class SendToShortcut
{
    static string LinkPath => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.SendTo), "ColorLink 手机.lnk");

    /// <summary>每次启动核对一次。快捷方式每次重建，程序挪了位置也能用</summary>
    public static void Sync()
    {
        try
        {
            if (ContextMenuInstalled()) File.Delete(LinkPath);
            else Create();
        }
        catch (Exception e)
        {
            AppLog.Write($"设置「发送到」菜单失败：{e.Message}");
        }
    }

    /// <summary>包名和发布者要和 tools/context-menu/AppxManifest.xml 里的一致；第一个参数留空表示当前用户</summary>
    static bool ContextMenuInstalled() =>
        new PackageManager().FindPackagesForUser("", "ColorLink.ContextMenu", "CN=ColorLink Dev").Any();

    static void Create()
    {
        // WScript.Shell 是系统自带的 COM 组件，用它建快捷方式最省事
        var type = Type.GetTypeFromProgID("WScript.Shell") ?? throw new InvalidOperationException("没有 WScript.Shell");
        dynamic shell = Activator.CreateInstance(type)!;
        dynamic link = shell.CreateShortcut(LinkPath);
        link.TargetPath = Environment.ProcessPath;
        link.Arguments = "--send";
        link.IconLocation = Path.Combine(AppContext.BaseDirectory, "Assets", "ColorLink.ico");
        link.Description = "用 ColorLink 发送到手机";
        link.Save();
    }
}

/// <summary>锁屏 / 解锁、睡眠 / 唤醒：电脑没人用时断开手机，手机那边的前台服务随之退掉</summary>
sealed class SessionWatcher : IDisposable
{
    readonly LinkController _link;
    readonly SynchronizationContext _ui;

    public SessionWatcher(LinkController link)
    {
        _link = link;
        _ui = SynchronizationContext.Current!;
        SystemEvents.SessionSwitch += OnSessionSwitch;
        SystemEvents.PowerModeChanged += OnPowerModeChanged;
    }

    void OnSessionSwitch(object sender, SessionSwitchEventArgs e)
    {
        bool? locked = e.Reason switch
        {
            SessionSwitchReason.SessionLock or SessionSwitchReason.ConsoleDisconnect or SessionSwitchReason.RemoteDisconnect => true,
            SessionSwitchReason.SessionUnlock or SessionSwitchReason.ConsoleConnect or SessionSwitchReason.RemoteConnect => false,
            _ => null,
        };
        if (locked is { } v) _ui.Post(_ => _link.SetLocked(v), null);
    }

    void OnPowerModeChanged(object sender, PowerModeChangedEventArgs e)
    {
        if (e.Mode == PowerModes.Suspend) _ui.Post(_ => _link.SetAsleep(true), null);
        else if (e.Mode == PowerModes.Resume) _ui.Post(_ => _link.SetAsleep(false), null);
    }

    public void Dispose()
    {
        SystemEvents.SessionSwitch -= OnSessionSwitch;
        SystemEvents.PowerModeChanged -= OnPowerModeChanged;
    }
}

/// <summary>
/// 右键菜单（ColorLinkShell）的标题「发送到 手机名」：把缩短后的手机名写到程序目录的 phone-name.txt。
/// 菜单程序带包标识运行，AppData 和 HKCU 都是包私有的视图，只有程序目录（包的外部位置）两边看到的是同一份。
/// </summary>
static class MenuPhoneName
{
    static string FilePath => Path.Combine(AppContext.BaseDirectory, "phone-name.txt");
    static string? _last = "";

    public static void Update(string? fullName)
    {
        var name = fullName is { Length: > 0 } ? PhoneNames.Short(fullName) : null;
        if (name == _last) return;
        _last = name;
        try
        {
            if (name is null) File.Delete(FilePath);
            else File.WriteAllText(FilePath, name);
        }
        catch (Exception e)
        {
            AppLog.Write($"写右键菜单手机名失败：{e.Message}");
        }
    }
}
