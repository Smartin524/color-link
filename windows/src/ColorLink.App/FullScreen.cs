using System.Runtime.InteropServices;
using System.Text;

namespace ColorLink.App;

static class FullScreen
{
    const int QunsBusy = 2, QunsRunningD3DFullScreen = 3;

    // 仅在通知到达时查询。Shell 可以识别独占全屏，无边框游戏再按前台窗口判断。
    public static bool IsActive()
    {
        if (SHQueryUserNotificationState(out int state) == 0 &&
            state is QunsBusy or QunsRunningD3DFullScreen) return true;

        var window = GetForegroundWindow();
        if (window == IntPtr.Zero) return false;
        var className = new StringBuilder(256);
        if (GetClassName(window, className, className.Capacity) == 0 ||
            className.ToString() is "Progman" or "WorkerW" or "Shell_TrayWnd") return false;

        var display = MonitorFromWindow(window, 0);
        var info = new MonitorInfo { Size = Marshal.SizeOf<MonitorInfo>() };
        if (display == IntPtr.Zero || !GetMonitorInfo(display, ref info) ||
            !GetClientRect(window, out var client)) return false;

        // 客户区不含标题栏和最大化时超出屏幕的边框。副屏坐标可能为负。
        var origin = new Native.POINT();
        if (!ClientToScreen(window, ref origin)) return false;
        var screen = info.Monitor;
        return origin.X <= screen.Left && origin.Y <= screen.Top &&
               origin.X + client.Right >= screen.Right && origin.Y + client.Bottom >= screen.Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct MonitorInfo
    {
        public int Size;
        public Native.RECT Monitor, Work;
        public uint Flags;
    }

    [DllImport("shell32.dll")] static extern int SHQueryUserNotificationState(out int state);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern int GetClassName(IntPtr window, StringBuilder name, int count);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr window, uint flags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern bool GetMonitorInfo(IntPtr display, ref MonitorInfo info);
    [DllImport("user32.dll")] static extern bool GetClientRect(IntPtr window, out Native.RECT rect);
    [DllImport("user32.dll")] static extern bool ClientToScreen(IntPtr window, ref Native.POINT point);
}
