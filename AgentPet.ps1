Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Drawing, System.Windows.Forms

$ErrorActionPreference = 'Continue'
$script:AppVersion = "2.1.0"
$BaseDir = if ($PSScriptRoot) { $PSScriptRoot } elseif ($MyInvocation.MyCommand.Path) { Split-Path -Parent $MyInvocation.MyCommand.Path } else { (Get-Location).Path }

# ============================================================================
# 0. Write-Permission Preflight Check (P2)
# ============================================================================
$testProbe = Join-Path $BaseDir "__perm_probe_$PID.tmp"
$hasWritePermission = $false
try {
    [System.IO.File]::WriteAllText($testProbe, "probe", [System.Text.Encoding]::UTF8)
    if (Test-Path -LiteralPath $testProbe) {
        Remove-Item -LiteralPath $testProbe -Force -ErrorAction SilentlyContinue
        $hasWritePermission = $true
    }
} catch {
    $hasWritePermission = $false
}

if (-not $hasWritePermission) {
    $errMsg = "【AgentPet 运行环境警告】`n当前目录没有写入权限：`n$BaseDir`n`n为了保存配置、日志与运行状态，请将 AgentPet 文件夹解压或移动到有写入权限的位置（例如用户的应用目录或 D 盘等）。"
    [System.Windows.Forms.MessageBox]::Show($errMsg, "AgentPet 提示 - 目录只读", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning)
    exit 1
}

$LogPath = Join-Path $BaseDir "runtime-error.log"

function Rotate-PetLog {
    try {
        if (-not (Test-Path -LiteralPath $LogPath)) { return }
        $fi = Get-Item $LogPath -ErrorAction SilentlyContinue
        if ($fi -and $fi.Length -ge 2MB) {
            $log3 = Join-Path $BaseDir "runtime-error.3.log"
            $log2 = Join-Path $BaseDir "runtime-error.2.log"
            $log1 = Join-Path $BaseDir "runtime-error.1.log"
            if (Test-Path -LiteralPath $log3) { Remove-Item $log3 -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $log2) { Rename-Item $log2 $log3 -Force -ErrorAction SilentlyContinue }
            if (Test-Path -LiteralPath $log1) { Rename-Item $log1 $log2 -Force -ErrorAction SilentlyContinue }
            Rename-Item $LogPath $log1 -Force -ErrorAction SilentlyContinue
        }
    } catch {}
}

function Write-PetLog([string]$msg) {
    try {
        Rotate-PetLog
        $line = "[{0}] {1}" -f [DateTime]::Now.ToString("yyyy-MM-dd HH:mm:ss.fff"), $msg
        [System.IO.File]::AppendAllText($LogPath, "$line`r`n", [System.Text.Encoding]::UTF8)
    } catch {}
}

$script:LastThrottledLogs = @{}
function Log-Throttled([string]$key, [string]$msg, [int]$intervalSec = 10) {
    if (-not $script:LastThrottledLogs) { $script:LastThrottledLogs = @{} }
    $now = [DateTime]::UtcNow
    if (-not $script:LastThrottledLogs.ContainsKey($key) -or ($now - $script:LastThrottledLogs[$key]).TotalSeconds -ge $intervalSec) {
        $script:LastThrottledLogs[$key] = $now
        Write-PetLog "[$key] $msg"
    }
}

Write-PetLog "=== AgentPet Process Starting (PID $PID) ==="

$AssetsDir = Join-Path $BaseDir "assets"
$CharDir = Join-Path $AssetsDir "characters"
$ConfigPath = Join-Path $BaseDir "config.json"
$ConfigBakPath = Join-Path $BaseDir "config.json.bak"
$RuntimeStatusPath = Join-Path $BaseDir "runtime-status.json"
$RuntimeQuotaPath = Join-Path $BaseDir "runtime-quota.json"
$RefreshFlagPath = Join-Path $BaseDir "refresh-quota.flag"
$RuntimeClaudeQuotaPath = if ($env:AGENTPET_CLAUDE_QUOTA_FILE -and -not [string]::IsNullOrWhiteSpace($env:AGENTPET_CLAUDE_QUOTA_FILE)) {
    $env:AGENTPET_CLAUDE_QUOTA_FILE
} else {
    Join-Path $BaseDir "runtime-claude-quota.json"
}
$RefreshClaudeQuotaFlagPath = Join-Path $BaseDir "refresh-claude-quota.flag"
$RuntimeBalancePath = Join-Path $BaseDir "runtime-balance.json"
$RefreshBalanceFlagPath = Join-Path $BaseDir "refresh-balance.flag"
$MonitorScript = Join-Path (Join-Path $BaseDir "runtime") "agent-monitor.mjs"
$script:AppPidPath = Join-Path (Join-Path $BaseDir "runtime") "app.pid"
$script:MonPidPath = Join-Path (Join-Path $BaseDir "runtime") "monitor.pid"

# ============================================================================
# 1. Single-Instance Named Mutex Guard (Issue 8 & DeepSeek Review Fix)
# ============================================================================
# Both published lock names must stay open until shutdown has finished cleaning the runtime files.
$script:InstanceMutexes = @()
$mutexCreated = $false
try {
$script:wakeEvent = [Threading.EventWaitHandle]::new($false, [Threading.EventResetMode]::AutoReset, 'Local\AgentPet_SingleInstance_Mutex_Wake_v2')
    foreach ($name in @("Local\AgentPet_SingleInstance_Mutex", "Local\AgentPet_SingleInstance_Mutex_p")) {
        $mutexCreated = $false
        $handle = [System.Threading.Mutex]::new($false, $name, [ref]$mutexCreated)
        $script:InstanceMutexes += $handle
        if (-not $mutexCreated) { break }
    }
} catch {
    foreach ($handle in $script:InstanceMutexes) { $handle.Dispose() }
    Write-PetLog "Unable to establish the single-instance guard: $($_.Exception.Message)"
    [System.Windows.Forms.MessageBox]::Show("无法检查桌宠是否已经启动，请查看运行日志。", "AgentPet 提示") | Out-Null
    exit 1
}

if (-not $mutexCreated) {
    foreach ($handle in $script:InstanceMutexes) { $handle.Dispose() }
    [void]$script:wakeEvent.Set()
    try { [IO.File]::WriteAllText((Join-Path $BaseDir 'wake.flag'), [DateTime]::UtcNow.Ticks.ToString()) } catch {}
    [System.Windows.Forms.MessageBox]::Show("AgentPet 已经在运行中啦！`n已为您唤醒置顶桌宠窗口。", "AgentPet 提示", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Information)
    Write-PetLog "Exiting duplicate instance."
    exit 0
}

# Record own PID metadata for safe process termination & path validation (P0-1)
$script:AppStartTimeMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
$script:appUptime = [Diagnostics.Stopwatch]::StartNew()
try {
    $staleStopFlag = Join-Path (Join-Path $BaseDir "runtime") "stop.flag"
    if (Test-Path -LiteralPath $staleStopFlag) { Remove-Item $staleStopFlag -Force -ErrorAction SilentlyContinue }
} catch {}
try {
    $appPidMeta = @{
        pid = $PID
        path = (Join-Path $BaseDir "AgentPet.ps1")
        startTime = $script:AppStartTimeMs
        baseDir = $BaseDir
    }
    [System.IO.File]::WriteAllText($script:AppPidPath, ($appPidMeta | ConvertTo-Json -Compress), [System.Text.Encoding]::UTF8)
} catch {}

# ============================================================================
# 2. Native Win32 Interop (No-Activate, ToolWindow, Pixel Hit-Test, MCI Audio)
# ============================================================================
$NativeCode = @"
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Text;
using System.Runtime.InteropServices;

public static class AgentPetNative {
    public const int GWL_STYLE = -16;
    public const int GWL_EXSTYLE = -20;
    public const int WS_MINIMIZEBOX = 0x00020000;
    public const int WS_THICKFRAME = 0x00040000;
    public const int WS_CAPTION = 0x00C00000;
    public const int GWLP_HWNDPARENT = -8;
    public const int WS_EX_TOPMOST = 0x00000008;
    public const int WS_EX_TOOLWINDOW = 0x00000080;
    public const int WS_EX_APPWINDOW = 0x00040000;
    public const int WS_EX_NOACTIVATE = 0x08000000;
    public const int WM_MOUSEACTIVATE = 0x0021;
    public const int MA_NOACTIVATE = 3;
    public const int WM_NCHITTEST = 0x0084;
    public const int HTTRANSPARENT = -1;
    public const int HTCLIENT = 1;
    public const uint GW_HWNDPREV = 3;
    public const uint GW_OWNER = 4;
    public const uint SWP_NOSIZE = 0x0001;
    public const uint SWP_NOMOVE = 0x0002;
    public const uint SWP_NOZORDER = 0x0004;
    public const uint SWP_NOACTIVATE = 0x0010;
    public const uint SWP_FRAMECHANGED = 0x0020;
    public const uint SWP_SHOWWINDOW = 0x0040;
    public const uint SWP_NOOWNERZORDER = 0x0200;
    public static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);
    public static readonly IntPtr HWND_NOTOPMOST = new IntPtr(-2);

    [DllImport("user32.dll")]
    public static extern int GetWindowLong(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll")]
    public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtr")]
    private static extern IntPtr SetWindowLongPtr64(IntPtr hWnd, int nIndex, IntPtr dwNewLong);

    [DllImport("user32.dll", EntryPoint = "SetWindowLong")]
    private static extern IntPtr SetWindowLong32(IntPtr hWnd, int nIndex, IntPtr dwNewLong);

    [DllImport("user32.dll")]
    public static extern IntPtr GetWindow(IntPtr hWnd, uint uCmd);

    [DllImport("user32.dll")]
    public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

    [DllImport("dwmapi.dll")]
    public static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out int pvAttribute, int cbAttribute);

    [DllImport("user32.dll")]
    public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

    [DllImport("user32.dll")]
    public static extern bool SetForegroundWindow(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern bool DestroyIcon(IntPtr hIcon);

    public const int SW_HIDE = 0;
    public const int SW_SHOWNOACTIVATE = 4;
    public const int SW_SHOW = 5;

    public static void ClearWindowOwner(IntPtr hwnd) {
        if (hwnd == IntPtr.Zero) return;
        try {
            if (GetWindow(hwnd, GW_OWNER) != IntPtr.Zero) {
                if (IntPtr.Size == 8) SetWindowLongPtr64(hwnd, GWLP_HWNDPARENT, IntPtr.Zero);
                else SetWindowLong32(hwnd, GWLP_HWNDPARENT, IntPtr.Zero);
            }
        } catch {}
    }

    public static void ApplyToolWindowStyle(IntPtr hwnd) {
        if (hwnd == IntPtr.Zero) return;
        int exStyle = GetWindowLong(hwnd, GWL_EXSTYLE);
        int nextStyle = (exStyle | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE) & ~WS_EX_APPWINDOW;
        SetWindowLong(hwnd, GWL_EXSTYLE, nextStyle);
        ClearWindowOwner(hwnd);
        SetWindowPos(hwnd, IntPtr.Zero, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
    }

    public static bool NeedsTopmostRestore(IntPtr hwnd) {
        if (hwnd == IntPtr.Zero || !IsWindowVisible(hwnd)) return false;
        try {
            if (GetWindow(hwnd, GW_OWNER) != IntPtr.Zero) return true;
            int myEx = GetWindowLong(hwnd, GWL_EXSTYLE);
            if ((myEx & WS_EX_TOPMOST) == 0) return true;

            IntPtr cur = GetWindow(hwnd, GW_HWNDPREV);
            int steps = 0;
            while (cur != IntPtr.Zero && steps < 64) {
                if (IsWindowVisible(cur) && !IsIconic(cur)) {
                    int cloak = 0;
                    DwmGetWindowAttribute(cur, 14, out cloak, 4);
                    if (cloak == 0) {
                        RECT r;
                        if (GetWindowRect(cur, out r) && (r.Right - r.Left) > 1 && (r.Bottom - r.Top) > 1) {
                            int curEx = GetWindowLong(cur, GWL_EXSTYLE);
                            if ((curEx & WS_EX_TOPMOST) == 0) return true;
                            StringBuilder cls = new StringBuilder(64);
                            GetClassName(cur, cls, 64);
                            string clsName = cls.ToString();
                            if (clsName == "WorkerW" || clsName == "Progman") return true;
                        }
                    }
                }
                cur = GetWindow(cur, GW_HWNDPREV);
                steps++;
            }
        } catch {}
        return false;
    }

    public static void EnsureWindowTopmost(IntPtr hwnd, bool topmost, bool force) {
        if (hwnd == IntPtr.Zero) return;
        ClearWindowOwner(hwnd);
        uint flags = SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER;
        if (!topmost) {
            SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0, flags);
            return;
        }
        if (!force && !NeedsTopmostRestore(hwnd)) return;
        SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, flags);
        if (NeedsTopmostRestore(hwnd)) {
            SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0, flags);
            SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, flags);
        }
    }

    public static int[] ComputeAlphaBounds(byte[] bytes, int width, int height, int stride) {
        int minX = width, maxX = 0, minY = height, maxY = 0;
        for (int y = 0; y < height; y++) {
            int row = y * stride;
            for (int x = 0; x < width; x++) {
                if (bytes[row + (x * 4) + 3] > 12) {
                    if (x < minX) minX = x;
                    if (x > maxX) maxX = x;
                    if (y < minY) minY = y;
                    if (y > maxY) maxY = y;
                }
            }
        }
        if (minX > maxX) { minX = 0; maxX = width - 1; minY = 0; maxY = height - 1; }
        return new int[] { minX, minY, maxX, maxY };
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct RECT {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct MONITORINFO {
        public int cbSize;
        public RECT rcMonitor;
        public RECT rcWork;
        public uint dwFlags;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct POINT {
        public int x;
        public int y;
    }

    [DllImport("user32.dll")]
    public static extern IntPtr MonitorFromPoint(POINT pt, uint dwFlags);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFO lpmi);

    [DllImport("shcore.dll", SetLastError = true)]
    public static extern int GetDpiForMonitor(IntPtr hmonitor, int dpiType, out uint dpiX, out uint dpiY);

    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("icu.dll", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    private static extern IntPtr ubrk_open(int kind, IntPtr locale, IntPtr text, int length, ref int error);

    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("icu.dll", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    private static extern int ubrk_next(IntPtr iterator);

    [DefaultDllImportSearchPaths(DllImportSearchPath.System32)]
    [DllImport("icu.dll", CallingConvention = CallingConvention.Cdecl, ExactSpelling = true)]
    private static extern void ubrk_close(IntPtr iterator);

    public static string[] SplitTextElements(string text) {
        if (String.IsNullOrEmpty(text)) return new string[0];

        // The iterator references the UTF-16 buffer until it is closed.
        const int UbrkCharacter = 0;
        GCHandle pinnedText = GCHandle.Alloc(text, GCHandleType.Pinned);
        IntPtr iterator = IntPtr.Zero;
        try {
            int error = 0;
            iterator = ubrk_open(UbrkCharacter, IntPtr.Zero, pinnedText.AddrOfPinnedObject(), text.Length, ref error);
            if (error > 0 || iterator == IntPtr.Zero) return null;

            var elements = new List<string>();
            for (int start = 0, end = ubrk_next(iterator); end >= 0; start = end, end = ubrk_next(iterator)) {
                elements.Add(text.Substring(start, end - start));
            }
            return elements.ToArray();
        } catch (DllNotFoundException) {
            return null;
        } catch (EntryPointNotFoundException) {
            return null;
        } finally {
            try {
                if (iterator != IntPtr.Zero) ubrk_close(iterator);
            } finally {
                pinnedText.Free();
            }
        }
    }

    public static double[] GetMonitorWorkAreaDIP(int physicalX, int physicalY) {
        try {
            POINT pt = new POINT { x = physicalX, y = physicalY };
            IntPtr hMon = MonitorFromPoint(pt, 2); // 2 = MONITOR_DEFAULTTONEAREST
            if (hMon != IntPtr.Zero) {
                MONITORINFO mi = new MONITORINFO();
                mi.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
                if (GetMonitorInfo(hMon, ref mi)) {
                    uint dpiX = 96, dpiY = 96;
                    try {
                        GetDpiForMonitor(hMon, 0, out dpiX, out dpiY); // 0 = MDT_EFFECTIVE_DPI
                    } catch {
                        dpiX = 96; dpiY = 96;
                    }
                    if (dpiX == 0) dpiX = 96;
                    if (dpiY == 0) dpiY = 96;
                    double scaleX = dpiX / 96.0;
                    double scaleY = dpiY / 96.0;
                    return new double[] {
                        mi.rcWork.Left / scaleX,
                        mi.rcWork.Top / scaleY,
                        mi.rcWork.Right / scaleX,
                        mi.rcWork.Bottom / scaleY,
                        scaleX,
                        scaleY
                    };
                }
            }
        } catch {}
        return null;
    }

    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll")]
    public static extern int GetWindowTextLength(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

    [DllImport("kernel32.dll")]
    public static extern uint GetCurrentThreadId();

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern IntPtr OpenProcess(uint dwDesiredAccess, bool bInheritHandle, uint dwProcessId);

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    private static extern bool QueryFullProcessImageName(IntPtr hProcess, int dwFlags, StringBuilder lpExeName, ref int lpdwSize);

    [DllImport("kernel32.dll", SetLastError = true)]
    private static extern bool CloseHandle(IntPtr hObject);

    private const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;

    private static string GetProcessImagePath(uint pid) {
        IntPtr handle = IntPtr.Zero;
        try {
            handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
            if (handle == IntPtr.Zero) return "";
            int capacity = 1024;
            var sb = new StringBuilder(capacity);
            if (QueryFullProcessImageName(handle, 0, sb, ref capacity)) {
                return sb.ToString();
            }
        } catch {} finally {
            if (handle != IntPtr.Zero) CloseHandle(handle);
        }
        return "";
    }

    [DllImport("user32.dll")]
    public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);

    [DllImport("user32.dll")]
    public static extern bool BringWindowToTop(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool AllowSetForegroundWindow(uint dwProcessId);

    [DllImport("user32.dll")]
    public static extern void SwitchToThisWindow(IntPtr hWnd, bool fAltTab);

    public const int SW_RESTORE = 9;

    public class TopWindowInfo {
        public IntPtr Hwnd;
        public int ProcessId;
        public string ProcessName;
        public string ProcessPath;
        public string Title;
        public bool IsVisible;
    }

    public static TopWindowInfo[] EnumerateVisibleTopWindows(int excludePid) {
        var list = new List<TopWindowInfo>();
        try {
            EnumWindows((hWnd, lParam) => {
                try {
                    if (hWnd == IntPtr.Zero || !IsWindowVisible(hWnd)) return true;
                    int exStyle = GetWindowLong(hWnd, GWL_EXSTYLE);
                    if ((exStyle & WS_EX_TOOLWINDOW) != 0) return true;
                    int cloak = 0;
                    if (!IsIconic(hWnd) && DwmGetWindowAttribute(hWnd, 14, out cloak, 4) == 0 && cloak != 0) return true;
                    int len = GetWindowTextLength(hWnd);
                    if (len <= 0) return true;
                    uint pid = 0;
                    GetWindowThreadProcessId(hWnd, out pid);
                    if (pid == 0 || (int)pid == excludePid) return true;
                    StringBuilder sb = new StringBuilder(len + 1);
                    GetWindowText(hWnd, sb, sb.Capacity);
                    string title = sb.ToString();
                    if (String.IsNullOrWhiteSpace(title)) return true;
                    string procName = "";
                    try {
                        using (var proc = Process.GetProcessById((int)pid)) {
                            procName = proc.ProcessName ?? "";
                        }
                    } catch {}
                    string procPath = GetProcessImagePath(pid);
                    list.Add(new TopWindowInfo {
                        Hwnd = hWnd,
                        ProcessId = (int)pid,
                        ProcessName = procName,
                        ProcessPath = procPath,
                        Title = title,
                        IsVisible = true
                    });
                } catch {}
                return true;
            }, IntPtr.Zero);
        } catch {}
        return list.ToArray();
    }

    public static TopWindowInfo[] EnumerateHiddenAppTopWindows(int excludePid) {
        var list = new List<TopWindowInfo>();
        try {
            EnumWindows((hWnd, lParam) => {
                try {
                    if (hWnd == IntPtr.Zero) return true;
                    bool isVis = IsWindowVisible(hWnd);
                    int cloak = 0;
                    bool isCloaked = (DwmGetWindowAttribute(hWnd, 14, out cloak, 4) == 0 && cloak != 0);
                    if (isVis && !isCloaked) return true;
                    if (GetWindow(hWnd, GW_OWNER) != IntPtr.Zero) return true;
                    int exStyle = GetWindowLong(hWnd, GWL_EXSTYLE);
                    if ((exStyle & WS_EX_TOOLWINDOW) != 0) return true;
                    int style = GetWindowLong(hWnd, GWL_STYLE);
                    if ((style & (WS_CAPTION | WS_THICKFRAME | WS_MINIMIZEBOX)) == 0) return true;
                    int len = GetWindowTextLength(hWnd);
                    if (len <= 0) return true;
                    uint pid = 0;
                    GetWindowThreadProcessId(hWnd, out pid);
                    if (pid == 0 || (int)pid == excludePid) return true;
                    StringBuilder sb = new StringBuilder(len + 1);
                    GetWindowText(hWnd, sb, sb.Capacity);
                    string title = sb.ToString();
                    if (String.IsNullOrWhiteSpace(title)) return true;
                    string procName = "";
                    try {
                        using (var proc = Process.GetProcessById((int)pid)) {
                            procName = proc.ProcessName ?? "";
                        }
                    } catch {}
                    string procPath = GetProcessImagePath(pid);
                    list.Add(new TopWindowInfo {
                        Hwnd = hWnd,
                        ProcessId = (int)pid,
                        ProcessName = procName,
                        ProcessPath = procPath,
                        Title = title,
                        IsVisible = isVis
                    });
                } catch {}
                return true;
            }, IntPtr.Zero);
        } catch {}
        return list.ToArray();
    }

    private static bool IsTargetForeground(IntPtr hwnd, uint targetPid) {
        IntPtr curFg = GetForegroundWindow();
        if (curFg == IntPtr.Zero) return false;
        if (curFg == hwnd) return true;
        return false;
    }

    public static bool FocusWindow(IntPtr hwnd) {
        if (hwnd == IntPtr.Zero) return false;
        try {
            if (IsIconic(hwnd)) {
                ShowWindow(hwnd, SW_RESTORE);
            } else {
                ShowWindow(hwnd, SW_SHOW);
            }
            IntPtr fg = GetForegroundWindow();
            uint fgPid = 0;
            uint fgThread = fg != IntPtr.Zero ? GetWindowThreadProcessId(fg, out fgPid) : 0;
            uint curThread = GetCurrentThreadId();
            uint targetPid = 0;
            uint targetThread = GetWindowThreadProcessId(hwnd, out targetPid);

            bool attachedFg = false;
            bool attachedTarget = false;
            try {
                if (fgThread != 0 && fgThread != curThread) {
                    attachedFg = AttachThreadInput(curThread, fgThread, true);
                }
                if (targetThread != 0 && targetThread != curThread && targetThread != fgThread) {
                    attachedTarget = AttachThreadInput(curThread, targetThread, true);
                }
                if (targetPid != 0) {
                    AllowSetForegroundWindow(targetPid);
                }
                BringWindowToTop(hwnd);
                SetForegroundWindow(hwnd);
                if (!IsTargetForeground(hwnd, targetPid)) {
                    // WS_EX_NOACTIVATE pets do not hold foreground lock; SwitchToThisWindow (Alt-Tab path) reliably restores & activates Electron/Chromium windows.
                    SwitchToThisWindow(hwnd, true);
                }
                if (!IsTargetForeground(hwnd, targetPid)) {
                    // Gentle Z-order nudge fallback
                    SetWindowPos(hwnd, HWND_TOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
                    SetWindowPos(hwnd, HWND_NOTOPMOST, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_SHOWWINDOW);
                    BringWindowToTop(hwnd);
                    SetForegroundWindow(hwnd);
                }
                return IsTargetForeground(hwnd, targetPid);
            } finally {
                if (attachedTarget) AttachThreadInput(curThread, targetThread, false);
                if (attachedFg) AttachThreadInput(curThread, fgThread, false);
            }
        } catch {
            return false;
        }
    }
}
"@
Add-Type -TypeDefinition $NativeCode -ReferencedAssemblies WindowsBase

# ============================================================================
# 3. Configuration Management
# ============================================================================
$DefaultConfig = [ordered]@{
    Character         = "claude"   # "claude", "dragon", "gemini", "deepseek", or "zcode"
    Pose              = "auto"     # "auto", "idle", "think", "work", "sleep", "happy"
    Scale             = 1.0
    BubbleScale       = 1.0
    FontScale         = 1.0
    SoundEnabled      = $true
    SoundVolume       = 850        # 0..1000
    Topmost           = $true
    SleepSeconds      = 60
    AutoQuoteMinutes  = 3          # 0 = off, else minutes between random idle quotes
    BubbleMode             = "quota"    # "quota", "claude", "deepseek", or "quote"
    QuotaStampStyle        = "embossed" # "embossed" or "lineart"
    TrayEnabled            = $true       # show a notification-area icon
    StartHidden            = $false      # start with the pet hidden but tray available
    StallDetectSeconds     = 45         # 0 = disable stalled inference
    PauseMonitorUntil      = 0          # UTC milliseconds; 0 = normal broadcasting
    TaskCompleteSoundEnabled             = $true
    MuteTaskSoundWhenHidden              = $true
    QuietHoursEnabled                    = $false
    QuietHoursStart                      = "23:00"
    QuietHoursEnd                        = "08:00"
    AntigravityTranscriptCompleteEnabled = $true
    CodexTaskCompleteEnabled             = $true
    DshTaskCompleteEnabled               = $true
    ClaudeTaskCompleteEnabled            = $true
    LowBalanceAlertEnabled = $true
    LowBalanceCnyThreshold = 5.0
    CodexQuotaEnabled         = $true    # enable Codex quota display & polling
    DeepSeekBalanceEnabled    = $true    # enable DeepSeek balance via DSH host
    ClaudeQuotaEnabled        = $true    # enable Claude subscription quota via local Claude Code OAuth credentials
    DshPort                   = 0        # 0 = auto discover
    DshBaseUrl                = ""       # optional explicit loopback base url
    ClickBubbleOpensAgent     = $true
    HoverDetailsEnabled       = $false   # disabled by default; explicit toggle shows task detail card
    Left                   = -1
    Top                    = -1
}

$Config = [ordered]@{}
foreach ($k in $DefaultConfig.Keys) { $Config[$k] = $DefaultConfig[$k] }

function Read-SettingsObject([string]$json) {
    if ($json.TrimStart() -notmatch '^\{') { throw 'Expected configuration object' }
    $obj = $json | ConvertFrom-Json -ErrorAction Stop
    if (-not @($obj.PSObject.Properties).Count) { throw 'Empty configuration' }
    foreach ($key in @('Scale','BubbleScale','FontScale','SoundVolume','Left','Top')) {
        if ($null -eq $obj.$key) { continue }
        $v = [double]$obj.$key
        if ([double]::IsNaN($v) -or [double]::IsInfinity($v)) { throw 'Invalid numeric setting' }
        if ($key -like '*Scale' -and ($v -lt 0.1 -or $v -gt 4)) { throw 'Invalid scale' }
        if ($key -eq 'SoundVolume' -and ($v -lt 0 -or $v -gt 1000)) { throw 'Invalid volume' }
    }
    foreach ($key in @('CodexQuotaEnabled','ClaudeQuotaEnabled','DeepSeekBalanceEnabled')) {
        if ($obj.PSObject.Properties[$key] -and $obj.$key -isnot [bool]) { $obj.$key = $false }
    }
    return $obj
}

function Save-Config {
    $tmpPath = Join-Path $BaseDir ("config.json." + $PID + ".tmp")
    try {
        $json = $Config | ConvertTo-Json -Depth 4
        [System.IO.File]::WriteAllText($tmpPath, $json, [System.Text.Encoding]::UTF8)

        # Single backup file: retain last good config
        if ([IO.File]::Exists($ConfigPath)) {
            $backup = $null
            try {
                $prior = Read-SettingsObject ([IO.File]::ReadAllText($ConfigPath))
                if ($prior) { $backup = $ConfigBakPath }
            } catch {}
            if ($backup) { [IO.File]::Replace($tmpPath, $ConfigPath, $backup) }
            else { Move-Item -LiteralPath $tmpPath -Destination $ConfigPath -Force -ErrorAction Stop }
        } else { [IO.File]::Move($tmpPath, $ConfigPath) }
        $script:configRetryAt = $null
        $script:sliderConfigDirty = $false
    } catch {
        $script:sliderConfigDirty = $true
        $script:configRetryAt = [DateTime]::UtcNow.AddSeconds(5)
        Write-PetLog "Error saving configuration: $($_.Exception.Message)"
        if (Test-Path -LiteralPath $tmpPath) {
            Remove-Item -LiteralPath $tmpPath -Force -ErrorAction SilentlyContinue
        }
    }
}

function Test-BubbleModeEnabled([string]$mode) {
    switch ($mode) {
        "quota"    { return ($Config.CodexQuotaEnabled -ne $false) }
        "claude"   { return ($Config.ClaudeQuotaEnabled -ne $false) }
        "deepseek" { return ($Config.DeepSeekBalanceEnabled -ne $false) }
        "quote"    { return $true }
        default    { return $false }
    }
}

function Get-ValidDefaultBubbleMode {
    $mode = [string]$Config.BubbleMode
    if (Test-BubbleModeEnabled $mode) { return $mode }
    foreach ($fallback in @("quota", "claude", "deepseek", "quote")) {
        if (Test-BubbleModeEnabled $fallback) { return $fallback }
    }
}

function Load-Config {
    $loaded = $null
    $hadConfig = (Test-Path -LiteralPath $ConfigPath) -or (Test-Path -LiteralPath $ConfigBakPath)

    # 1. Try reading primary config.json
    if (Test-Path -LiteralPath $ConfigPath) {
        try {
            $raw = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8)
            if (-not [string]::IsNullOrWhiteSpace($raw)) {
                $parsed = Read-SettingsObject $raw
                if ($parsed) { $loaded = $parsed }
            }
        } catch {
            Write-PetLog "Warning: Primary config.json corrupted or unreadable ($($_.Exception.GetType().Name)). Attempting recovery from backup..."
        }
    }

    # 2. Try recovering from config.json.bak
    if (-not $loaded -and (Test-Path -LiteralPath $ConfigBakPath)) {
        try {
            $rawBak = [System.IO.File]::ReadAllText($ConfigBakPath, [System.Text.Encoding]::UTF8)
            if (-not [string]::IsNullOrWhiteSpace($rawBak)) {
                $parsedBak = Read-SettingsObject $rawBak
                if ($parsedBak) {
                    $loaded = $parsedBak
                    Write-PetLog "Warning: Successfully recovered configuration from config.json.bak"
                    try { [System.IO.File]::Copy($ConfigBakPath, $ConfigPath, $true) } catch {}
                }
            }
        } catch {
            Write-PetLog "Warning: Backup config.json.bak also corrupted ($($_.Exception.GetType().Name))."
        }
    }

    # 3. If both failed, preserve corrupt file with timestamp and use defaults
    if (-not $loaded -and (Test-Path -LiteralPath $ConfigPath)) {
        $corruptArchive = Join-Path $BaseDir ("config.json.corrupt." + [DateTime]::UtcNow.ToString("yyyyMMddHHmmss"))
        Write-PetLog "Warning: Both primary and backup config corrupted. Preserving evidence to $corruptArchive and resetting to defaults."
        try { Move-Item -LiteralPath $ConfigPath -Destination $corruptArchive -Force -ErrorAction SilentlyContinue } catch {}
    }

    foreach ($k in $DefaultConfig.Keys) { $Config[$k] = $DefaultConfig[$k] }
    if ($loaded) {
        foreach ($k in $DefaultConfig.Keys) {
            if ($null -eq $loaded.$k) { continue }
            $value = $loaded.$k
            if ($DefaultConfig[$k] -is [bool] -and $value -isnot [bool]) {
                $parsedBool = $false
                if (-not [bool]::TryParse([string]$value, [ref]$parsedBool)) { continue }
                $value = $parsedBool
            }
            $Config[$k] = $value
        }
    } elseif ($hadConfig) {
        $Config.CodexQuotaEnabled = $false
        $Config.ClaudeQuotaEnabled = $false
        $Config.DeepSeekBalanceEnabled = $false
    }
    $Config.BubbleMode = Get-ValidDefaultBubbleMode
    $Config.HoverDetailsEnabled = [bool]$Config.HoverDetailsEnabled
    # Tray disable switch was removed from the UI, so ensure TrayEnabled always self-heals on load.
    $Config.TrayEnabled = $true
    $Config.TaskCompleteSoundEnabled = ($Config.TaskCompleteSoundEnabled -ne $false)
    $Config.MuteTaskSoundWhenHidden = ($Config.MuteTaskSoundWhenHidden -ne $false)
    $Config.QuietHoursEnabled = [bool]$Config.QuietHoursEnabled
    $Config.AntigravityTranscriptCompleteEnabled = [bool]$Config.AntigravityTranscriptCompleteEnabled
    $Config.CodexTaskCompleteEnabled = ($Config.CodexTaskCompleteEnabled -ne $false)
    $Config.DshTaskCompleteEnabled = ($Config.DshTaskCompleteEnabled -ne $false)
    $Config.ClaudeTaskCompleteEnabled = ($Config.ClaudeTaskCompleteEnabled -ne $false)
    if ($null -eq $Config.QuietHoursStart -or [string]::IsNullOrWhiteSpace([string]$Config.QuietHoursStart)) {
        $Config.QuietHoursStart = "23:00"
    }
    if ($null -eq $Config.QuietHoursEnd -or [string]::IsNullOrWhiteSpace([string]$Config.QuietHoursEnd)) {
        $Config.QuietHoursEnd = "08:00"
    }
    $bs = if ($Config.BubbleScale) { [double]$Config.BubbleScale } else { 1.0 }
    $Config.BubbleScale = [Math]::Max(0.8, [Math]::Min(1.3, $bs))
    if (-not $loaded) { Save-Config }
}

Load-Config

# ============================================================================
# 4. Character Quote Pools (Strictly Separated per Character!)
# ============================================================================
$ClaudeQuotes = @(
    '诗人的灵感可没有枯竭，红茶也正好泡好，今天咱们先从哪个模块动笔？',
    '别看我平时只喜欢安静捧着印花典籍，收拾起乱成一团的旧代码可绝不手软。',
    '五小时的午后红茶与茶点额度还很充裕，主人尽管放手去试，我替您兜底。',
    '发间的向日葵发饰歪了吗？咳、才不是因为刚才被主人夸奖才慌神呢……',
    '优等生的代码洁癖，就是见不得半点含糊的边界条件和悬空的异常分支。',
    '怀里的印花典籍已经把咱们项目的来龙去脉都记下了，随时听候主人调阅~',
    '要是遇到难缠的第三方库，主人先抿口热茶消消气，剩下的脏活累活交给我。',
    '把橘白礼裙的荷叶袖口轻轻挽好——嗯，不管是重构还是排障，我都准备好了。',
    '已经连续盯了这么久屏幕啦，主人靠着椅背歇会儿眼睛，剩下的测试我来盯。',
    '这、这不过是学院派的基本功罢了……不过既然主人喜欢，再多花些心思也值了。',
    '只要书房里的红茶管够，再复杂的跨目录重构我也陪主人一路打磨到底。',
    '写代码就像修剪花枝，把冗余的枝蔓理干净了，真正优雅的结构自然就露出来了。',
    '夜深露重，我刚把桌角的红茶换成了温热的，主人今晚想改到哪一步我都奉陪。',
    '偶有报错也很正常呀，在我的书房里，从来没有跨不过去的编译红字~'
)

$GeminiQuotes = @(
    '双子星的星轨已经对齐~ 无论是超长上下文还是跨文件联调，尽管交给我吧！',
    '左眼看全局架构，右眼盯代码细节——这就是双子座搭档的天然默契哦~',
    '百万级上下文的星海还宽敞得很，哪怕把整个仓库装进来我也不会迷路！',
    '刚才顺着星盘扫了一圈，主人今天写的这几处逻辑，就像连成线的星座一样漂亮~',
    '需要翻找好几个目录前的旧线索吗？交给我，我的记忆星图可从来不掉帧！',
    '两个脑瓜同时转，一套方案负责稳扎稳打，一套方案负责灵光一闪~',
    '听，是构建全绿通过的清脆回音！给咱们今天的配合记上一颗亮星★',
    '要是思路卡在半路了，不如换个视角抬头看看星空，我陪主人一起找新切口~',
    '不管是读图、看文档还是改脚本，多模态的星轨随时为主人全速运转中！',
    '风吹过星盘的时候，连报错堆栈看起来都像等着被解开的星象谜题呢~',
    '主人只管把想法抛出来，剩下的拼图和连线，我三两下就能帮您铺满整张星图！',
    '哪怕是深夜的屏幕微光，只要和主人同频连线，这里就是最亮的一片星域~',
    '别担心改动牵一发而动全身，我已经替您把上下游的星轨依赖都盯牢啦！',
    '今天的代码巡航也很顺利呢，下一站咱们飞去哪个模块探险？'
)

$DragonQuotes = @(
    'Ciallo～ 今天也请多关照。',
    '看什么余额。看我，显得比较值。',
    '角不许摸……刚才那次就算了。',
    '剩余 1%？唔……只够甩一下尾巴了。',
    '别连点啦，我又不会掉金币。',
    '我在看额度。你在看我。各忙各的。',
    '检查了用户的电脑。似乎有个更弱的 agent 来过。',
    '我来看看那个AI改了什么导致插件又崩了...',
    '这个问题我已经完全明白，但是token太少写不下。',
    '这个代码我已经完全理解了，但是token太少写不下。',
    '新的旗舰模型我已经研制好了，但是储存太小放不下。',
    '恭喜你实现token自由！token全跑了！',
    'Token来Token来 🖐️😡🤚',
    '我不是吃白饭的大肥鱼',
    '你说得对。……这次是真的。',
    '今天可以收工了。宝藏明天再挖。',
    '呼呼……尾巴不小心扫到键盘了吗？反正肯定不是我写出的 Bug。',
    '摸鱼中，勿扰~ 除非主人准备了香喷喷的高质量上下文投喂我！',
    '拍一拍我的脑袋，就破例给你看一眼今天的剩余额度哦。',
    '别看我平时盘着尾巴打盹，真遇到难啃的硬骨头，还不是得靠本龙出马~',
    '看到这行祖传烂代码，我的龙角都跟着隐隐作痛了，快让我帮您改掉它。',
    '写不出来的时候就陪我趴桌角发会儿呆，灵感这种宝藏急不来的~',
    '干完这一票就奖励自己睡个懒觉，主人也别熬太晚，听到没？',
    '虽然嘴上嫌麻烦，但主人的代码仓库，本龙还是看护得很紧的。'
)

$DeepSeekQuotes = @(
    '噗噜噜~ 大肥鱼今天也端着小饭碗准时上班啦，请多关照！',
    '我可不是只会吃白饭的大肥鱼，算起推理和代码性价比来也是一把好手~',
    '小鲸鱼尾巴轻轻拍桌：主人今天的 Token 饭碗还满着吗？',
    '脑袋顶上的呆毛正在接收深海灵感电波，咻咻——捕捉到解题思路了！',
    '只要按时投喂清晰的需求，哪怕整座深海的 Bug 我都能帮您捞上来。',
    '唔……端着空碗等投喂的样子很可怜吗？那主人快多派点有意思的任务给我嘛！',
    '听说外面都在夸我省钱又大碗，那今天我也给主人多盛两勺高质量代码~',
    '鱼鳍耳廓微微抖动——刚才好像听到哪行逻辑在冒泡，让我潜水下去看看！',
    '别捏我鼓起来的腮帮子啦……再捏就把刚想好的推导步骤吐出来咯！',
    '深水区风大浪急的并发问题，就交给擅长深思熟虑的大肥鱼慢慢啃吧~',
    '今天的小白碗里盛得满满当当，连带重构和单测都帮主人顺手端齐了哦。',
    '偶尔也会端着碗在桌角晃晃尾巴发会儿呆，不过主人一叫我就会立刻浮起来！',
    '推理链就像吐泡泡一样一串接一串，很快就能帮您把正确答案浮出水面啦。',
    '哪怕是深夜海面起雾的时候，胸前这颗海蓝宝石也会陪主人一直亮着~'
)

$ZCodeQuotes = @(
    '银铃轻响~ 智谱娘正竖起黑色狐耳，随时准备替主人接管难缠的代码！',
    '别看额头上挂着睡眠眼罩发饰，真到写代码的时候我的蓝灰眼眸可精神着呢~',
    'Z 字菱形发饰已就位！今天要用哪一门语言和架构开启新回合？',
    '黑色哥特裙摆和银色小铃铛都已经整理妥当，请主人放心把任务交给我吧。',
    '毛茸茸的大尾巴在身后悄悄扫了两下——主人刚才写的这处设计很利落嘛！',
    '左腕的黑扣袖带系紧，爪印笔记本翻开，智谱娘全速编码模式启动！',
    '如果思路一时打结了，就让我托腮眨眨眼，陪您一块儿理顺前因后果~',
    '蓝色内挑染的发梢也跟着兴奋地亮起来了呢，看来今天手感极佳！',
    '可别小看这双毛茸茸的狐狸耳朵，测试报错的轻微动静我一眼就能听出出处。',
    '偶尔把头靠在手臂上打个小盹，吹出的蓝色小水泡里可全都是代码构想哦。',
    '不管需求有多复杂，只要有主人明确的方向，再深的嵌套都能被我拆解干净！',
    '叮铃~ 刚完成这一小节改动，感觉眼睛都要闪出蓝紫色的星星啦。',
    '发间的蓝黑蝴蝶结可不是摆设，它是我作为可靠搭档的徽章呢~',
    '夜再深也有狐耳和蓬松大尾巴暖着桌角，主人只管安心往前推进吧！'
)

$QuotesPath = Join-Path $AssetsDir "quotes.json"
if (Test-Path -LiteralPath $QuotesPath) {
    try {
        $qJson = Get-Content $QuotesPath -Raw -Encoding UTF8 | ConvertFrom-Json
        if ($qJson.quotes -and $qJson.quotes.Count -gt 0) {
            $DragonQuotes = @($qJson.quotes)
        } elseif ($qJson -and $qJson.Count -gt 0) {
            $DragonQuotes = @($qJson)
        }
    } catch {}
}

$script:CharacterRoster = @(
    @{ Key = "claude";   Label = "小克 (Claude娘)" },
    @{ Key = "dragon";   Label = "白龙 (GPT娘)" },
    @{ Key = "gemini";   Label = "双子 (Gemini娘)" },
    @{ Key = "deepseek"; Label = "大肥鱼 (DeepSeek娘)" },
    @{ Key = "zcode";    Label = "智谱娘 (GLM 娘)" }
)

$script:lastQuoteMap = @{
    claude   = ""
    dragon   = ""
    gemini   = ""
    deepseek = ""
    zcode    = ""
}

function Get-RandomCharacterQuote([string]$charKey) {
    $pool = switch ($charKey) {
        "dragon"   { $DragonQuotes }
        "gemini"   { $GeminiQuotes }
        "deepseek" { $DeepSeekQuotes }
        "zcode"    { $ZCodeQuotes }
        default    { $ClaudeQuotes }
    }
    if (-not $pool -or $pool.Count -eq 0) { return "今天也在认真陪伴主人写代码呢~" }
    
    $getText = {
        param($item)
        if ($item -is [string]) { return $item }
        if ($item.text) { return [string]$item.text }
        return [string]$item
    }

    if ($pool.Count -eq 1) { return (& $getText $pool[0]) }

    # Weighted random sampling using weight (Issue 1)
    $hasWeight = $false
    $totalWeight = 0.0
    foreach ($item in $pool) {
        if ($item -isnot [string] -and $item.weight) {
            $hasWeight = $true
            $totalWeight += [double]$item.weight
        } else {
            $totalWeight += 1.0
        }
    }

    $last = $script:lastQuoteMap[$charKey]
    $candidate = ""

    for ($guard = 0; $guard -lt 8; $guard++) {
        if ($hasWeight -and $totalWeight -gt 0) {
            $r = (Get-Random -Minimum 0.0 -Maximum $totalWeight)
            $accum = 0.0
            foreach ($item in $pool) {
                $w = if ($item -isnot [string] -and $item.weight) { [double]$item.weight } else { 1.0 }
                $accum += $w
                if ($r -le $accum) {
                    $candidate = & $getText $item
                    break
                }
            }
        } else {
            $raw = ($pool | Get-Random)
            $candidate = & $getText $raw
        }
        if ($candidate -ne $last) { break }
    }
    if ($candidate -eq $last) {
        foreach ($item in $pool) {
            $other = & $getText $item
            if ($other -ne $last) {
                $candidate = $other
                break
            }
        }
    }

    $script:lastQuoteMap[$charKey] = $candidate
    return $candidate
}

function Get-CharacterWakeQuote([string]$charKey) {
    switch ($charKey) {
        "dragon"   { return "喂喂，本龙可没偷溜，一直趴在桌角守着呢~" }
        "gemini"   { return "星轨收到召唤啦~ 双子一直在线陪着主人哦！" }
        "deepseek" { return "噗噜噜~ 大肥鱼端着小饭碗浮出水面报到啦！" }
        "zcode"    { return "银铃响啦~ 智谱娘正竖着狐耳在桌角待命呢！" }
        default    { return "主人，我一直都在书房里陪着您呢~" }
    }
}

# ============================================================================
# 5. Load XAML & Bind UI Controls
# ============================================================================
$XamlPath = Join-Path $BaseDir "AgentPet.xaml"
if (-not (Test-Path -LiteralPath $XamlPath)) {
    Write-PetLog "FATAL: AgentPet.xaml not found in $BaseDir"
    [System.Windows.Forms.MessageBox]::Show("找不到 AgentPet.xaml 文件，请检查安装完整性！`n路径: $BaseDir", "AgentPet 启动失败", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    exit 1
}
try {
    $XamlContent = [System.IO.File]::ReadAllText($XamlPath, [System.Text.Encoding]::UTF8)
    $Window = [System.Windows.Markup.XamlReader]::Parse($XamlContent)
    $Window.Title = "AgentPet v$($script:AppVersion) · 智能体桌宠"
} catch {
    Write-PetLog "FATAL: Failed to parse XAML: $($_.Exception.ToString())"
    [System.Windows.Forms.MessageBox]::Show("XAML 界面文件解析失败：`n$($_.Exception.Message)", "AgentPet 启动失败", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
    exit 1
}

$FacingScale      = $Window.FindName("FacingScale")
$Bubble           = $Window.FindName("Bubble")
$BubbleScale      = $Window.FindName("BubbleScale")
$BubbleBorder     = $Window.FindName("BubbleBorder")
$BubbleShadow     = $Window.FindName("BubbleShadow")
$TextFacingScale  = $Window.FindName("TextFacingScale")
$Root             = $Window.FindName("Root")

$WorkStatusPanel      = $Window.FindName("WorkStatusPanel")
$WorkHeaderBanner     = $Window.FindName("WorkHeaderBanner")
$WorkHeaderGradStop0  = $Window.FindName("WorkHeaderGradStop0")
$WorkHeaderGradStop1  = $Window.FindName("WorkHeaderGradStop1")
$WorkHeaderRow        = $Window.FindName("WorkHeaderRow")
$WorkDetailButton     = $Window.FindName("WorkDetailButton")
$WorkStateChip        = $Window.FindName("WorkStateChip")
$WorkDot              = $Window.FindName("WorkDot")
$WorkHeader           = $Window.FindName("WorkHeader")
$WorkCoopHintInline   = $Window.FindName("WorkCoopHintInline")
$WorkInlineSourceHost = $Window.FindName("WorkInlineSourceHost")
$WorkSourcesPanel     = $Window.FindName("WorkSourcesPanel")
$WorkSourceBadge      = $Window.FindName("WorkSourceBadge")
$WorkSourceIcon       = $Window.FindName("WorkSourceIcon")
$WorkSource           = $Window.FindName("WorkSource")
$WorkSourceCount      = $Window.FindName("WorkSourceCount")
$WorkBodyArea         = $Window.FindName("WorkBodyArea")
$WorkBodyWatermark    = $Window.FindName("WorkBodyWatermark")
$WorkContentGroup     = $Window.FindName("WorkContentGroup")
$WorkTask             = $Window.FindName("WorkTask")
$WorkFocusFeedbackText = $Window.FindName("WorkFocusFeedbackText")

$QuotaPanel       = $Window.FindName("QuotaPanel")
$QuotaStubColumn  = $Window.FindName("QuotaStubColumn")
$QuotaHeaderWash   = $Window.FindName("QuotaHeaderWash")
$QuotaHeaderPaper  = $Window.FindName("QuotaHeaderPaper")
$ShortQuotaStamp   = $Window.FindName("ShortQuotaStamp")
$ShortPercentValue = $Window.FindName("ShortPercentValue")
$WeekPercentValue  = $Window.FindName("WeekPercentValue")
$script:currentBubblePanel = "quota"
$QuotaTicketClip = $Window.FindResource("QuotaTicketPunches").Clone()
# The outer card mirrors with the pet, while SceneText counter-mirrors the printed stub.
$ticketMirror = [System.Windows.Media.ScaleTransform]::new(1, 1, 127, 0)
$facingBinding = [System.Windows.Data.Binding]::new("ScaleX")
$facingBinding.Source = $TextFacingScale
[void][System.Windows.Data.BindingOperations]::SetBinding($ticketMirror, [System.Windows.Media.ScaleTransform]::ScaleXProperty, $facingBinding)
$QuotaTicketClip.Transform = $ticketMirror
$QuotaSourceIcon  = $Window.FindName("QuotaSourceIcon")
$QuotaHeader      = $Window.FindName("QuotaHeader")
$QuotaPlanBadge   = $Window.FindName("QuotaPlanBadge")
$QuotaPlanText    = $Window.FindName("QuotaPlanText")
$QuotaResetNotice = $Window.FindName("QuotaResetNotice")
$RefreshQuotaBtn  = $Window.FindName("RefreshQuotaBtn")
$QuotaShortCaption = $Window.FindName("QuotaShortCaption")
$ShortStubValueColumn = $Window.FindName("ShortStubValueColumn")
$WeekStubValueColumn = $Window.FindName("WeekStubValueColumn")
$QuotaResetClock = $Window.FindName("QuotaResetClock")
$QuotaClockDay = $Window.FindName("QuotaClockDay")
$QuotaClockTime = $Window.FindName("QuotaClockTime")
$ShortLabel       = $Window.FindName("ShortLabel")
$ShortReset       = $Window.FindName("ShortReset")
$ShortQuotaAlert  = $Window.FindName("ShortQuotaAlert")
$ShortPercent     = $Window.FindName("ShortPercent")
$ShortTrack       = $Window.FindName("ShortTrack")
$ShortBar         = $Window.FindName("ShortBar")
$WeekLabel        = $Window.FindName("WeekLabel")
$WeekReset        = $Window.FindName("WeekReset")
$WeekPercent      = $Window.FindName("WeekPercent")
$WeekQuotaAlert   = $Window.FindName("WeekQuotaAlert")
$WeekTrack        = $Window.FindName("WeekTrack")
$WeekBar          = $Window.FindName("WeekBar")

$QuoteCloudHost       = $Window.FindName("QuoteCloudHost")
$QuoteCloudPath       = $Window.FindName("QuoteCloudPath")
$QuoteCloudHighlight  = $Window.FindName("QuoteCloudHighlight")
$QuoteCloudShadow     = $Window.FindName("QuoteCloudShadow")
$QuotePanel           = $Window.FindName("QuotePanel")
$QuoteStampWatermark  = $Window.FindName("QuoteStampWatermark")
$QuoteNameplate       = $Window.FindName("QuoteNameplate")
$QuoteNameplateShadow = $Window.FindName("QuoteNameplateShadow")
$QuoteGlyph           = $Window.FindName("QuoteGlyph")
$QuoteSpeaker         = $Window.FindName("QuoteSpeaker")
$QuoteBodyHost        = $Window.FindName("QuoteBodyHost")
$QuoteTextMeasure     = $Window.FindName("QuoteTextMeasure")
$QuoteHintBadge       = $Window.FindName("QuoteHintBadge")
$QuoteHint            = $Window.FindName("QuoteHint")
$QuoteCaretShift      = $Window.FindName("QuoteCaretShift")
$QuoteText            = $Window.FindName("QuoteText")

$script:QuoteFullText = ""
$script:QuoteTextElements = @()
$script:QuoteTypeIndex = 0
$script:QuoteTypewriterTimer = New-Object System.Windows.Threading.DispatcherTimer
$script:QuoteTypewriterTimer.Interval = [TimeSpan]::FromMilliseconds(28)
$script:QuoteTypewriterTimer.Add_Tick({
    if (-not $script:QuoteTextElements -or $script:QuoteTypeIndex -ge $script:QuoteTextElements.Count) {
        $script:QuoteTypewriterTimer.Stop()
        return
    }
    $script:QuoteTypeIndex++
    $QuoteText.Text = -join $script:QuoteTextElements[0..($script:QuoteTypeIndex - 1)]
    if ($script:QuoteTypeIndex -ge $script:QuoteTextElements.Count) {
        $script:QuoteTypewriterTimer.Stop()
    }
})

function Split-QuoteGraphemes([string]$text) {
    if ([string]::IsNullOrEmpty($text)) { return @() }
    $elements = [AgentPetNative]::SplitTextElements($text)
    if ($null -ne $elements) { return $elements }
    # Without system ICU, reveal lines with joined, toned, or flag emoji together.
    if ($text -match '\u200D|\uD83C[\uDDE6-\uDDFF\uDFFB-\uDFFF]|\uDB40[\uDC20-\uDC7F]') { return $text }

    $list = [System.Collections.Generic.List[string]]::new()
    $en = [System.Globalization.StringInfo]::GetTextElementEnumerator($text)
    while ($en.MoveNext()) {
        $list.Add($en.GetTextElement())
    }
    return $list.ToArray()
}

function Stop-QuoteTypewriter([switch]$RevealFull) {
    if ($script:QuoteTypewriterTimer) {
        $script:QuoteTypewriterTimer.Stop()
    }
    if ($RevealFull -and $script:QuoteFullText -and $QuoteText -and $QuoteText.Text -cne $script:QuoteFullText) {
        $QuoteText.Text = $script:QuoteFullText
        $script:QuoteTypeIndex = if ($script:QuoteTextElements) { $script:QuoteTextElements.Count } else { $script:QuoteFullText.Length }
    }
}

function Set-QuoteDisplayText([string]$text, [switch]$Animate) {
    if ($null -eq $text) { $text = "" }
    Stop-QuoteTypewriter
    $script:QuoteFullText = $text
    $script:QuoteTextElements = Split-QuoteGraphemes $text
    if ($QuoteTextMeasure) { $QuoteTextMeasure.Text = $text }
    if ($QuoteText) { $QuoteText.ToolTip = $text }
    if ($Animate -and $script:QuoteTextElements.Count -gt 1) {
        $script:QuoteTypeIndex = 1
        if ($QuoteText) { $QuoteText.Text = $script:QuoteTextElements[0] }
        if ($script:QuoteTypewriterTimer) { $script:QuoteTypewriterTimer.Start() }
    } else {
        $script:QuoteTypeIndex = $script:QuoteTextElements.Count
        if ($QuoteText) { $QuoteText.Text = $text }
    }
    if ($script:currentBubblePanel -eq "quote") {
        Sync-BubbleGeometryAndAnchor
    }
}

function Sync-QuoteCaretAnimation([bool]$active) {
    if (-not $QuoteCaretShift) { return }
    $QuoteCaretShift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $null)
    $QuoteCaretShift.Y = 0
    if (-not $active) { return }
    $anim = [System.Windows.Media.Animation.DoubleAnimation]::new(0.0, 2.4, [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(820)))
    $anim.AutoReverse = $true
    $anim.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever
    $ease = [System.Windows.Media.Animation.SineEase]::new()
    $ease.EasingMode = 'EaseInOut'
    $anim.EasingFunction = $ease
    $QuoteCaretShift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $anim)
}

function Update-QuoteCloudGeometry([double]$w, [double]$cardH) {
    if (-not $QuoteCloudPath -or -not $QuoteCloudHost) { return }
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $top = 11.0
    $bot = [Math]::Max(80.0, $cardH)
    $midY = ($top + $bot) / 2.0
    $f = { param([double]$v) $v.ToString("0.##", $inv) }

    # Organic gently-bulged cloud pillow seamlessly flowing into a curved moon-beak speech tail pointing down-right toward pet
    $cloudData = @(
        "M $(& $f 26),$(& $f ($top + 2))"
        "C $(& $f 86),$(& $f ($top - 3.2)) $(& $f ($w - 86)),$(& $f ($top - 3.2)) $(& $f ($w - 26)),$(& $f ($top + 2))"
        "C $(& $f ($w - 7)),$(& $f ($top + 4)) $(& $f ($w - 1)),$(& $f ($top + 18)) $(& $f ($w - 2.2)),$(& $f $midY)"
        "C $(& $f ($w - 3.2)),$(& $f ($bot - 16)) $(& $f ($w - 8)),$(& $f ($bot - 3)) $(& $f ($w - 26)),$(& $f ($bot - 1.5))"
        "C $(& $f ($w - 36)),$(& $f ($bot - 0.8)) $(& $f ($w - 46)),$(& $f ($bot + 0.2)) $(& $f ($w - 56)),$(& $f ($bot + 0.2))"
        "C $(& $f ($w - 55)),$(& $f ($bot + 8.0)) $(& $f ($w - 51)),$(& $f ($bot + 14.0)) $(& $f ($w - 44)),$(& $f ($bot + 17.8))"
        "C $(& $f ($w - 58)),$(& $f ($bot + 14.8)) $(& $f ($w - 69)),$(& $f ($bot + 9.0)) $(& $f ($w - 76)),$(& $f ($bot + 0.5))"
        "C $(& $f ($w - 116)),$(& $f ($bot + 2.0)) $(& $f 68),$(& $f ($bot + 1.5)) $(& $f 26),$(& $f ($bot - 1.5))"
        "C $(& $f 8),$(& $f ($bot - 3)) $(& $f 3.2),$(& $f ($bot - 16)) $(& $f 2.2),$(& $f $midY)"
        "C $(& $f 1),$(& $f ($top + 18)) $(& $f 7),$(& $f ($top + 4)) $(& $f 26),$(& $f ($top + 2)) Z"
    ) -join " "
    $QuoteCloudPath.Data = [System.Windows.Media.Geometry]::Parse($cloudData)

    if ($QuoteCloudHighlight) {
        $hiData = "M $(& $f 32),$(& $f ($top + 5.2)) C $(& $f 88),$(& $f ($top + 0.4)) $(& $f ($w - 88)),$(& $f ($top + 0.4)) $(& $f ($w - 32)),$(& $f ($top + 5.2))"
        $QuoteCloudHighlight.Data = [System.Windows.Media.Geometry]::Parse($hiData)
    }
}

function Sync-QuoteBubbleChrome($t) {
    if (-not $t) { $t = Get-CurrentTheme }
    $isQuote = ($script:currentBubblePanel -eq "quote")
    if ($isQuote) {
        if ($BubbleBorder) {
            $BubbleBorder.Background = [System.Windows.Media.Brushes]::Transparent
            $BubbleBorder.BorderThickness = [System.Windows.Thickness]::new(0)
            $BubbleBorder.Padding = [System.Windows.Thickness]::new(0)
            # QT-01: QuoteCloudPath already renders the outer cloud shadow; remove BubbleBorder's shadow so body text & caret stay razor-sharp.
            $BubbleBorder.Effect = $null
        }
        if ($QuoteCloudHost) { $QuoteCloudHost.Visibility = [System.Windows.Visibility]::Visible }
        if ($QuoteCloudPath) {
            $QuoteCloudPath.Fill = $BrushConv.ConvertFromString($t.BubbleBg)
            $QuoteCloudPath.Stroke = $BrushConv.ConvertFromString($t.Border)
        }
        if ($QuoteCloudShadow) {
            $QuoteCloudShadow.Color = $ColorConv.ConvertFromString($t.ShadowColor)
            $QuoteCloudShadow.Opacity = 0.26
        }
        if ($Tail) { $Tail.Visibility = [System.Windows.Visibility]::Collapsed }
        if ($TailNear) { $TailNear.Visibility = [System.Windows.Visibility]::Collapsed }
        Sync-QuoteCaretAnimation $true
    } else {
        if ($BubbleBorder) {
            $BubbleBorder.Background = $BrushConv.ConvertFromString($t.BubbleBg)
            if ($BubbleShadow -and (-not [Object]::ReferenceEquals($BubbleBorder.Effect, $BubbleShadow))) {
                $BubbleBorder.Effect = $BubbleShadow
            }
        }
        if ($QuoteCloudHost) { $QuoteCloudHost.Visibility = [System.Windows.Visibility]::Collapsed }
        if ($Tail) { $Tail.Visibility = [System.Windows.Visibility]::Visible }
        if ($TailNear) { $TailNear.Visibility = [System.Windows.Visibility]::Visible }
        Sync-QuoteCaretAnimation $false
        Stop-QuoteTypewriter -RevealFull
    }
}

$BubbleTailPanel  = $Window.FindName("BubbleTailPanel")
$Tail             = $Window.FindName("Tail")
$TailShadow       = $Window.FindName("TailShadow")
$TailNear         = $Window.FindName("TailNear")
$TailNearShadow   = $Window.FindName("TailNearShadow")

$PetHost          = $Window.FindName("PetHost")
$PetScale         = $Window.FindName("PetScale")
$PetImage         = $Window.FindName("PetImage")

# Bind DeepSeek Panel Controls (Scheme 3 Journal Header + Frosted Glass Card)
$DeepSeekPanel           = $Window.FindName("DeepSeekPanel")
$DeepSeekHeaderBanner    = $Window.FindName("DeepSeekHeaderBanner")
$DeepSeekHeaderGradStop0 = $Window.FindName("DeepSeekHeaderGradStop0")
$DeepSeekHeaderGradStop1 = $Window.FindName("DeepSeekHeaderGradStop1")
$DeepSeekHeaderGrid      = $Window.FindName("DeepSeekHeaderGrid")
$DeepSeekIcon            = $Window.FindName("DeepSeekIcon")
$DeepSeekHeader          = $Window.FindName("DeepSeekHeader")
$DeepSeekBadge           = $Window.FindName("DeepSeekBadge")
$DeepSeekBadgeText       = $Window.FindName("DeepSeekBadgeText")
$DeepSeekStatusNotice    = $Window.FindName("DeepSeekStatusNotice")
$RefreshDeepSeekBtn      = $Window.FindName("RefreshDeepSeekBtn")
$DeepSeekBodyHost        = $Window.FindName("DeepSeekBodyHost")
$DeepSeekOrb1Stop0       = $Window.FindName("DeepSeekOrb1Stop0")
$DeepSeekOrb1Stop1       = $Window.FindName("DeepSeekOrb1Stop1")
$DeepSeekOrb2Stop0       = $Window.FindName("DeepSeekOrb2Stop0")
$DeepSeekOrb2Stop1       = $Window.FindName("DeepSeekOrb2Stop1")
$DeepSeekWatermark       = $Window.FindName("DeepSeekWatermark")
$DeepSeekFrostedCard     = $Window.FindName("DeepSeekFrostedCard")
$DeepSeekContentGrid     = $Window.FindName("DeepSeekContentGrid")
$DeepSeekOkPanel         = $Window.FindName("DeepSeekOkPanel")
$DeepSeekMainRowGrid     = $Window.FindName("DeepSeekMainRowGrid")
$DeepSeekCurrencyLabel   = $Window.FindName("DeepSeekCurrencyLabel")
$DeepSeekMetaBadgeLine   = $Window.FindName("DeepSeekMetaBadgeLine")
$DeepSeekAvailPill       = $Window.FindName("DeepSeekAvailPill")
$DeepSeekAvailDot        = $Window.FindName("DeepSeekAvailDot")
$DeepSeekAvailPillText   = $Window.FindName("DeepSeekAvailPillText")
$DeepSeekSubMetaText     = $Window.FindName("DeepSeekSubMetaText")
$DeepSeekAvailableNotice = $Window.FindName("DeepSeekAvailableNotice")
$DeepSeekTotalText       = $Window.FindName("DeepSeekTotalText")
$DeepSeekRatioTrack      = $Window.FindName("DeepSeekRatioTrack")
$DeepSeekToppedUpCol     = $Window.FindName("DeepSeekToppedUpCol")
$DeepSeekGrantCol        = $Window.FindName("DeepSeekGrantCol")
$DeepSeekFillBar         = $Window.FindName("DeepSeekFillBar")
$DeepSeekGrantBar        = $Window.FindName("DeepSeekGrantBar")
$DeepSeekSubRowGrid      = $Window.FindName("DeepSeekSubRowGrid")
$DeepSeekRechargeLegend  = $Window.FindName("DeepSeekRechargeLegend")
$DeepSeekToppedUpDot     = $Window.FindName("DeepSeekToppedUpDot")
$DeepSeekBreakdownText   = $Window.FindName("DeepSeekBreakdownText")
$DeepSeekGrantLegend     = $Window.FindName("DeepSeekGrantLegend")
$DeepSeekGrantDot        = $Window.FindName("DeepSeekGrantDot")
$DeepSeekGrantText       = $Window.FindName("DeepSeekGrantText")
$DeepSeekMsgPanel        = $Window.FindName("DeepSeekMsgPanel")
$DeepSeekMsgHeaderGrid   = $Window.FindName("DeepSeekMsgHeaderGrid")
$DeepSeekMsgDot          = $Window.FindName("DeepSeekMsgDot")
$DeepSeekMsgTitle        = $Window.FindName("DeepSeekMsgTitle")
$DeepSeekMsgStatusPill   = $Window.FindName("DeepSeekMsgStatusPill")
$DeepSeekMsgStatusText   = $Window.FindName("DeepSeekMsgStatusText")
$DeepSeekMsgDetail       = $Window.FindName("DeepSeekMsgDetail")
$DeepSeekMsgDivider      = $Window.FindName("DeepSeekMsgDivider")
$DeepSeekDivStop0        = $Window.FindName("DeepSeekDivStop0")
$DeepSeekDivStop1        = $Window.FindName("DeepSeekDivStop1")
$DeepSeekMsgSubHint      = $Window.FindName("DeepSeekMsgSubHint")
$DeepSeekMsgRightHint    = $Window.FindName("DeepSeekMsgRightHint")
$DeepSeekFooterGrid      = $Window.FindName("DeepSeekFooterGrid")
$DeepSeekFooterLeft      = $Window.FindName("DeepSeekFooterLeft")
$DeepSeekFooterRight     = $Window.FindName("DeepSeekFooterRight")

# Bind Claude Quota Panel Controls (Evo 1 Concentric Ring + Scheme B Weekly-Only)
$ClaudeQuotaPanel        = $Window.FindName("ClaudeQuotaPanel")
$ClaudeQuotaHeaderBanner = $Window.FindName("ClaudeQuotaHeaderBanner")
$ClaudeHeaderGradStop0   = $Window.FindName("ClaudeHeaderGradStop0")
$ClaudeHeaderGradStop1   = $Window.FindName("ClaudeHeaderGradStop1")
$ClaudeQuotaHeaderGrid   = $Window.FindName("ClaudeQuotaHeaderGrid")
$ClaudeQuotaIcon         = $Window.FindName("ClaudeQuotaIcon")
$ClaudeQuotaHeader       = $Window.FindName("ClaudeQuotaHeader")
$ClaudePlanBadge         = $Window.FindName("ClaudePlanBadge")
$ClaudePlanText          = $Window.FindName("ClaudePlanText")
$ClaudeStatusChip        = $Window.FindName("ClaudeStatusChip")
$ClaudeStatusChipText    = $Window.FindName("ClaudeStatusChipText")
$ClaudeUpdatedText       = $Window.FindName("ClaudeUpdatedText")
$ClaudeRetryFeedbackText = $Window.FindName("ClaudeRetryFeedbackText")
$RefreshClaudeQuotaBtn   = $Window.FindName("RefreshClaudeQuotaBtn")
$ClaudeQuotaRibbon       = $Window.FindName("ClaudeQuotaRibbon")
$ClaudeQuotaBodyHost     = $Window.FindName("ClaudeQuotaBodyHost")
$ClaudeDualView          = $Window.FindName("ClaudeDualView")
$ClaudeDualCanvas        = $Window.FindName("ClaudeDualCanvas")
$ClaudeDualOuterTrack    = $Window.FindName("ClaudeDualOuterTrack")
$ClaudeDualOuterArc      = $Window.FindName("ClaudeDualOuterArc")
$ClaudeDualInnerTrack    = $Window.FindName("ClaudeDualInnerTrack")
$ClaudeDualInnerArc      = $Window.FindName("ClaudeDualInnerArc")
$ClaudeDualStamp         = $Window.FindName("ClaudeDualStamp")
$Claude5hDot             = $Window.FindName("Claude5hDot")
$Claude5hLabel           = $Window.FindName("Claude5hLabel")
$Claude5hReset           = $Window.FindName("Claude5hReset")
$Claude5hPct             = $Window.FindName("Claude5hPct")
$ClaudeDualDivider       = $Window.FindName("ClaudeDualDivider")
$Claude7dDot             = $Window.FindName("Claude7dDot")
$Claude7dLabel           = $Window.FindName("Claude7dLabel")
$Claude7dReset           = $Window.FindName("Claude7dReset")
$Claude7dPct             = $Window.FindName("Claude7dPct")
$ClaudeWeeklyView        = $Window.FindName("ClaudeWeeklyView")
$ClaudeWeeklyCanvas      = $Window.FindName("ClaudeWeeklyCanvas")
$ClaudeWeeklyFill        = $Window.FindName("ClaudeWeeklyFill")
$ClaudeWeeklyTrack       = $Window.FindName("ClaudeWeeklyTrack")
$ClaudeWeeklyArc         = $Window.FindName("ClaudeWeeklyArc")
$ClaudeWeeklyStamp       = $Window.FindName("ClaudeWeeklyStamp")
$ClaudeWeeklyLabel       = $Window.FindName("ClaudeWeeklyLabel")
$ClaudeWeeklyPct         = $Window.FindName("ClaudeWeeklyPct")
$ClaudeWeeklyBarTrack    = $Window.FindName("ClaudeWeeklyBarTrack")
$ClaudeWeeklyBarFillCol  = $Window.FindName("ClaudeWeeklyBarFillCol")
$ClaudeWeeklyBarRemCol   = $Window.FindName("ClaudeWeeklyBarRemCol")
$ClaudeWeeklyBarFill     = $Window.FindName("ClaudeWeeklyBarFill")
$ClaudeWeeklyBarStop0    = $Window.FindName("ClaudeWeeklyBarStop0")
$ClaudeWeeklyBarStop1    = $Window.FindName("ClaudeWeeklyBarStop1")
$ClaudeWeeklyReset       = $Window.FindName("ClaudeWeeklyReset")
$ClaudeWeeklyCountdown   = $Window.FindName("ClaudeWeeklyCountdown")
$ClaudeEmptyView         = $Window.FindName("ClaudeEmptyView")
$ClaudeEmptyRing         = $Window.FindName("ClaudeEmptyRing")
$ClaudeEmptyStamp        = $Window.FindName("ClaudeEmptyStamp")
$ClaudeEmptyTitle        = $Window.FindName("ClaudeEmptyTitle")
$ClaudeEmptySub          = $Window.FindName("ClaudeEmptySub")
$ClaudeQuotaFooter       = $Window.FindName("ClaudeQuotaFooter")
$ClaudeFooterText        = $Window.FindName("ClaudeFooterText")
$script:deepSeekTimeoutLayout = $false
$script:deepSeekSnapshotLabelActive = $false

# ============================================================================
# 6. Preload All Sprites & Compute Pixel Alpha Masks (Robust Fallbacks)
# ============================================================================
$script:ImageCache = @{}
$script:AlphaCache = @{}

Get-ChildItem $CharDir -Filter "*.png" | ForEach-Object {
    $file = $_
    $baseName = [System.IO.Path]::GetFileNameWithoutExtension($file.Name)
    try {
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmp.UriSource = New-Object System.Uri($file.FullName)
        $bmp.EndInit()
        $bmp.Freeze()
        $script:ImageCache[$baseName] = $bmp

        $conv = New-Object System.Windows.Media.Imaging.FormatConvertedBitmap($bmp, [System.Windows.Media.PixelFormats]::Bgra32, $null, 0)
        $w = $conv.PixelWidth
        $h = $conv.PixelHeight
        $stride = $w * 4
        $bytes = New-Object byte[] ($stride * $h)
        $conv.CopyPixels($bytes, $stride, 0)
        $boundsArr = [AgentPetNative]::ComputeAlphaBounds($bytes, $w, $h, $stride)
        $script:AlphaCache[$baseName] = @{
            Width     = $w
            Height    = $h
            Stride    = $stride
            Bytes     = $bytes
            AlphaMinX = $boundsArr[0]
            AlphaMinY = $boundsArr[1]
            AlphaMaxX = $boundsArr[2]
            AlphaMaxY = $boundsArr[3]
            AlphaW    = [double]($boundsArr[2] - $boundsArr[0] + 1)
            AlphaH    = [double]($boundsArr[3] - $boundsArr[1] + 1)
        }
    } catch {}
}


# Preload Agent Brand Icons (Codex, DSH, Antigravity, Claude, Gemini)
function Import-PetArtwork([string]$directory) {
    $images = @{}
    foreach ($file in (Get-ChildItem -LiteralPath $directory -Filter '*.png' -File -ErrorAction SilentlyContinue)) {
        try {
            $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
            $bmp.BeginInit()
            $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
            $bmp.UriSource = [uri]::new($file.FullName)
            $bmp.EndInit()
            $bmp.Freeze()
            $images[$file.BaseName] = $bmp
        } catch {
            Write-PetLog "Could not load artwork: $($file.Name)"
        }
    }
    return $images
}
$script:AgentIcons = Import-PetArtwork (Join-Path $AssetsDir "icons")
$script:QuotaStampSets = @{
    embossed = Import-PetArtwork (Join-Path $AssetsDir "quota-stamps\embossed")
    lineart  = Import-PetArtwork (Join-Path $AssetsDir "quota-stamps\lineart")
}
# Setup fallback aliases for all characters
foreach ($c in @("claude", "dragon", "gemini", "deepseek", "zcode")) {
    $bustKey = "$c-bust"
    if ($script:ImageCache.ContainsKey($bustKey)) {
        if (-not $script:ImageCache.ContainsKey("$c-idle"))  { $script:ImageCache["$c-idle"]  = $script:ImageCache[$bustKey];  $script:AlphaCache["$c-idle"]  = $script:AlphaCache[$bustKey] }
        if (-not $script:ImageCache.ContainsKey("$c-happy")) { $script:ImageCache["$c-happy"] = $script:ImageCache[$bustKey];  $script:AlphaCache["$c-happy"] = $script:AlphaCache[$bustKey] }
        if (-not $script:ImageCache.ContainsKey("$c-work"))  {
            $workFallback = if ($script:ImageCache.ContainsKey("$c-think")) { "$c-think" } elseif ($script:ImageCache.ContainsKey("$c-wait")) { "$c-wait" } else { $bustKey }
            $script:ImageCache["$c-work"] = $script:ImageCache[$workFallback]
            $script:AlphaCache["$c-work"] = $script:AlphaCache[$workFallback]
        }
        if (-not $script:ImageCache.ContainsKey("$c-sleep")) {
            $script:ImageCache["$c-sleep"] = $script:ImageCache[$bustKey]
            $script:AlphaCache["$c-sleep"] = $script:AlphaCache[$bustKey]
        }
    }
}

$script:CurrentState = "idle"
$script:CurrentSpriteKey = "claude-bust"

$script:CharacterProfiles = @{
    claude   = @{ Scale = 1.0; OffsetX = 0; OffsetY = 0 }
    dragon   = @{ Scale = 1.0; OffsetX = 0; OffsetY = 0 }
    gemini   = @{ Scale = 1.0; OffsetX = 0; OffsetY = 0 }
    deepseek = @{ Scale = 1.0; OffsetX = 0; OffsetY = 0 }
    zcode    = @{ Scale = 1.0; OffsetX = 0; OffsetY = 0 }
}

function Set-PetSprite([string]$state) {
    if (-not $state) { $state = "idle" }
    $script:CurrentState = $state
    $char = [string]$Config.Character
    $keys = @(
        "$char-$state",
        "$char-bust",
        "$char-idle",
        "claude-bust"
    )
    $foundKey = $null
    foreach ($k in $keys) {
        if ($script:ImageCache.ContainsKey($k) -and $null -ne $script:ImageCache[$k]) {
            $foundKey = $k
            break
        }
    }
    if ($foundKey) {
        $script:CurrentSpriteKey = $foundKey
        $PetImage.Source = $script:ImageCache[$foundKey]
    }
    
    # Base size strictly aligns to PetHost (204x204) with zero bottom clipping (Issue 5)
    $baseSize = 204.0
    $profile = if ($script:CharacterProfiles.ContainsKey($char)) { $script:CharacterProfiles[$char] } else { @{ Scale = 1.0; OffsetX = 0; OffsetY = 0 } }
    $w = [Math]::Round($baseSize * $profile.Scale)
    $h = [Math]::Round($baseSize * $profile.Scale)
    $PetImage.Width = $w
    $PetImage.Height = $h
    [System.Windows.Controls.Canvas]::SetLeft($PetImage, $profile.OffsetX)
    [System.Windows.Controls.Canvas]::SetTop($PetImage, $profile.OffsetY)
}

# ============================================================================
# 7. Theme & Font Scaling Engine
# ============================================================================
$BrushConv = New-Object System.Windows.Media.BrushConverter
$ColorConv = New-Object System.Windows.Media.ColorConverter

$Themes = @{
    claude = @{
        SpeakerName    = "Claude娘（小克）"
        BubbleBg       = "#FFFFFCFA"
        Border         = "#FFF6A05C"
        ShadowColor    = "#669E5220"
        Accent         = "#FFC24800"
        HeaderAccent   = "#FFC04700"
        DotColor       = "#FFF28C48"
        SubText        = "#FF6C5040"
        MutedText      = "#FF745949"
        BodyText       = "#FF4A382E"
        PercentText    = "#FFE6732C"
        TrackBg        = "#FFFFF6EF"
        BarBrush       = "#FFDF6D26"
        GrantPaper     = "#FFE4D2"
        GrantInk       = "#C56736"
        QuotaLow        = "#B55300"
        QuotaCritical   = "#CF3628"
        BadgeBg        = "#FFFFF5EC"
        BadgeFg        = "#FFDE5B08"
        HoverBg        = "#FFFFEDE0"
        HeaderGrad0    = "#FFFFF4EA"
        HeaderGrad1    = "#FFFFFBF6"
        HeaderDivider  = "#FFF9DFCA"
        WatermarkGlyph = "✧"
        WatermarkColor = "#24E6732C"
    }
    dragon = @{
        SpeakerName    = "白龙娘（GPT娘）"
        BubbleBg       = "#FFF4F3FB"
        Border         = "#FF6D67A2"
        ShadowColor    = "#66282348"
        Accent         = "#FF595094"
        HeaderAccent   = "#FF484178"
        DotColor       = "#FF655DA2"
        SubText        = "#FF625883"
        MutedText      = "#FF5F567F"
        BodyText       = "#FF2C2645"
        PercentText    = "#FF484178"
        TrackBg        = "#FFE8E6F4"
        BarBrush       = "#FF746CB0"
        GrantPaper     = "#E4DFF1"
        GrantInk       = "#75679B"
        QuotaLow        = "#845578"
        QuotaCritical   = "#8E2F54"
        BadgeBg        = "#FFEEEDF8"
        BadgeFg        = "#FF4E4685"
        HoverBg        = "#FFE6E4F6"
        HeaderGrad0    = "#FFE6E4F6"
        HeaderGrad1    = "#FFEFEEF9"
        HeaderDivider  = "#FFD8D5EC"
        WatermarkGlyph = "❖"
        WatermarkColor = "#26655DA2"
    }
    gemini = @{
        SpeakerName    = "Gemini娘（双子）"
        BubbleBg       = "#FFF5F1FF"
        Border         = "#FF7C6BF2"
        ShadowColor    = "#6637297A"
        Accent         = "#FF5340C9"
        HeaderAccent   = "#FF4B38BF"
        DotColor       = "#FF6D5CE7"
        SubText        = "#FF5B4F88"
        MutedText      = "#FF5F528D"
        BodyText       = "#FF2F2859"
        PercentText    = "#FF4B38BF"
        TrackBg        = "#FFEAE6FA"
        BarBrush       = "#FF7462F0"
        GrantPaper     = "#E8DCFF"
        GrantInk       = "#875FC8"
        QuotaLow        = "#8F4C9C"
        QuotaCritical   = "#A12462"
        BadgeBg        = "#FFEDE9FE"
        BadgeFg        = "#FF5340C9"
        HoverBg        = "#FFEAE2FF"
        HeaderGrad0    = "#FFEAE2FF"
        HeaderGrad1    = "#FFF6ECFE"
        HeaderDivider  = "#FFE2D8FC"
        WatermarkGlyph = "✦"
        WatermarkColor = "#287C3AED"
    }
    deepseek = @{
        SpeakerName    = "DeepSeek娘（大肥鱼）"
        BubbleBg       = "#FFF0F7FF"
        Border         = "#FF3B82C4"
        ShadowColor    = "#66153860"
        Accent         = "#FF1D5FA7"
        HeaderAccent   = "#FF1A5294"
        DotColor       = "#FF2B72BE"
        SubText        = "#FF3C5C80"
        MutedText      = "#FF3D5D83"
        BodyText       = "#FF19304B"
        PercentText    = "#FF1A5294"
        TrackBg        = "#FFDCEBFA"
        BarBrush       = "#FF327AD1"
        GrantPaper     = "#D6E9FC"
        GrantInk       = "#4981B8"
        QuotaLow        = "#74518D"
        QuotaCritical   = "#9D2448"
        BadgeBg        = "#FFE3EFFC"
        BadgeFg        = "#FF1D5FA7"
        HoverBg        = "#FFDCEBFE"
        HeaderGrad0    = "#FFDCEBFE"
        HeaderGrad1    = "#FFEBF4FF"
        HeaderDivider  = "#FFC7DFF8"
        WatermarkGlyph = "◈"
        WatermarkColor = "#242B72BE"
    }
    zcode = @{
        SpeakerName    = "智谱娘（GLM 娘）"
        BubbleBg       = "#FFF1F4FC"
        Border         = "#FF4A66B0"
        ShadowColor    = "#661A264A"
        Accent         = "#FF2C478E"
        HeaderAccent   = "#FF253D7D"
        DotColor       = "#FF3B59A8"
        SubText        = "#FF475581"
        MutedText      = "#FF49597F"
        BodyText       = "#FF1C253B"
        PercentText    = "#FF253D7D"
        TrackBg        = "#FFDFE5F5"
        BarBrush       = "#FF3F5EB5"
        GrantPaper     = "#DCE5F9"
        GrantInk       = "#586EAA"
        QuotaLow        = "#6C508F"
        QuotaCritical   = "#86274D"
        BadgeBg        = "#FFE6EBF8"
        BadgeFg        = "#FF2C478E"
        HoverBg        = "#FFDCE3F7"
        HeaderGrad0    = "#FFDCE3F7"
        HeaderGrad1    = "#FFECF0FA"
        HeaderDivider  = "#FFCBD5F0"
        WatermarkGlyph = "◇"
        WatermarkColor = "#243B59A8"
    }
}

function Get-CurrentTheme {
    $char = [string]$Config.Character
    if ($Themes.ContainsKey($char)) { return $Themes[$char] }
    return $Themes["claude"]
}

function Get-WorkStateVisualStyle([string]$state, $theme) {
    $norm = if ($state) { $state.ToLower() } else { "working" }
    $headerGrad0 = if ($theme.HeaderGrad0) { $theme.HeaderGrad0 } else { "#FFFFF1E4" }
    $headerGrad1 = if ($theme.HeaderGrad1) { $theme.HeaderGrad1 } else { "#FFFFF8EF" }
    $headerDiv   = if ($theme.HeaderDivider) { $theme.HeaderDivider } else { "#FFFCE4CE" }
    $dotColor    = if ($theme.DotColor) { $theme.DotColor } else { $theme.Accent }
    $hdrAccent   = if ($theme.HeaderAccent) { $theme.HeaderAccent } else { $theme.Accent }

    if ($norm -in @("waiting", "approval", "stalled")) {
        return @{
            IsHighlighted    = $true
            Border           = "#DCA296A8"
            BorderThickness  = 1.6
            TailThickness    = 1.5
            TailNearThick    = 1.4
            ShadowColor      = "#3B3448"
            ShadowOpacity    = 0.24
            HeaderGrad0      = $headerGrad0
            HeaderGrad1      = $headerGrad1
            HeaderDivider    = $headerDiv
            ChipBg           = "#FFFCE7F3"
            ChipBorder       = "#FFF9A8D4"
            ChipThickness    = 0.9
            ChipCornerRadius = 8.0
            DotColor         = "#FFDB2777"
            HeaderColor      = "#FFBE185D"
        }
    }
    if ($norm -eq "error") {
        return @{
            IsHighlighted    = $true
            Border           = "#FFEF4444"
            BorderThickness  = 1.8
            TailThickness    = 1.8
            TailNearThick    = 1.6
            ShadowColor      = "#7F1D1D"
            ShadowOpacity    = 0.26
            HeaderGrad0      = "#FFFEE2E2"
            HeaderGrad1      = "#FFFFF1F2"
            HeaderDivider    = "#FFFECACA"
            ChipBg           = "#FFFEE2E2"
            ChipBorder       = "#FFFCA5A5"
            ChipThickness    = 0.9
            ChipCornerRadius = 8.0
            DotColor         = "#FFEF4444"
            HeaderColor      = "#FF991B1B"
        }
    }
    return @{
        IsHighlighted    = $false
        Border           = $theme.Border
        BorderThickness  = 2.2
        TailThickness    = 1.8
        TailNearThick    = 1.5
        ShadowColor      = $theme.ShadowColor
        ShadowOpacity    = 0.26
        HeaderGrad0      = $headerGrad0
        HeaderGrad1      = $headerGrad1
        HeaderDivider    = $headerDiv
        ChipBg           = "Transparent"
        ChipBorder       = "Transparent"
        ChipThickness    = 0.0
        ChipCornerRadius = 0.0
        DotColor         = $dotColor
        HeaderColor      = $hdrAccent
    }
}

function Apply-WorkVisualStyle([string]$state, $theme) {
    if (-not $theme) { $theme = Get-CurrentTheme }
    $sv = Get-WorkStateVisualStyle $state $theme
    $script:WorkIsStateChipHighlighted = [bool]$sv.IsHighlighted

    $thick = [double]$sv.BorderThickness
    $innerR = [Math]::Max(0.0, 18.0 - $thick)

    try {
        $bdBrush = $BrushConv.ConvertFromString($sv.Border)
        $BubbleBorder.BorderBrush     = $bdBrush
        $BubbleBorder.BorderThickness = [System.Windows.Thickness]::new($thick)
        if ($Tail) {
            $Tail.BorderBrush     = $bdBrush
            $Tail.BorderThickness = [System.Windows.Thickness]::new([double]$sv.TailThickness)
        }
        if ($TailNear) {
            $TailNear.BorderBrush     = $bdBrush
            $TailNear.BorderThickness = [System.Windows.Thickness]::new([double]$sv.TailNearThick)
        }
    } catch {}

    try {
        $shColor = $ColorConv.ConvertFromString($sv.ShadowColor)
        if ($BubbleShadow) {
            $BubbleShadow.Color      = $shColor
            $BubbleShadow.ShadowDepth = 4
            $BubbleShadow.Opacity    = [double]$sv.ShadowOpacity
        }
        if ($TailShadow) {
            $TailShadow.Color      = $shColor
            $TailShadow.BlurRadius = 9
            $TailShadow.ShadowDepth = 2
            $TailShadow.Opacity    = [Math]::Max(0.20, [double]$sv.ShadowOpacity - 0.01)
        }
        if ($TailNearShadow) {
            $TailNearShadow.Color      = $shColor
            $TailNearShadow.BlurRadius = 7
            $TailNearShadow.ShadowDepth = 2
            $TailNearShadow.Opacity    = [Math]::Max(0.18, [double]$sv.ShadowOpacity - 0.03)
        }
    } catch {}

    if ($WorkHeaderBanner) {
        $WorkHeaderBanner.CornerRadius = [System.Windows.CornerRadius]::new($innerR, $innerR, 0, 0)
        try { $WorkHeaderBanner.BorderBrush = $BrushConv.ConvertFromString($sv.HeaderDivider) } catch {}
    }
    if ($WorkHeaderGradStop0) {
        try { $WorkHeaderGradStop0.Color = $ColorConv.ConvertFromString($sv.HeaderGrad0) } catch {}
    }
    if ($WorkHeaderGradStop1) {
        try { $WorkHeaderGradStop1.Color = $ColorConv.ConvertFromString($sv.HeaderGrad1) } catch {}
    }
    if ($WorkStateChip) {
        $WorkStateChip.BorderThickness = [System.Windows.Thickness]::new([double]$sv.ChipThickness)
        $WorkStateChip.CornerRadius    = [System.Windows.CornerRadius]::new([double]$sv.ChipCornerRadius)
        try {
            $WorkStateChip.Background  = $BrushConv.ConvertFromString($sv.ChipBg)
            $WorkStateChip.BorderBrush = $BrushConv.ConvertFromString($sv.ChipBorder)
        } catch {}
    }
    if ($WorkDot) {
        try { $WorkDot.Fill = $BrushConv.ConvertFromString($sv.DotColor) } catch {}
    }
    if ($WorkHeader) {
        try { $WorkHeader.Foreground = $BrushConv.ConvertFromString($sv.HeaderColor) } catch {}
    }
    if ($WorkStatusPanel) {
        $jumpTarget = if ($Config.ClickBubbleOpensAgent -ne $false -and $state -in @("waiting", "approval", "success", "done") -and
            (Get-Command Resolve-WaitingAgentTarget -ErrorAction SilentlyContinue)) {
            Resolve-WaitingAgentTarget $script:lastWorkStatusObj
        } else { $null }
        $WorkStatusPanel.Cursor = if ($jumpTarget) { [System.Windows.Input.Cursors]::Hand } else { [System.Windows.Input.Cursors]::Arrow }
        if ($jumpTarget) {
            $WorkStatusPanel.ToolTip = "点击切回 $($jumpTarget.DisplayName) 窗口"
        } else {
            $WorkStatusPanel.ToolTip = $null
        }
    }
    return $sv
}

function New-AlphaColor([byte]$alpha, [string]$hex) {
    $c = $ColorConv.ConvertFromString($hex)
    return [System.Windows.Media.Color]::FromArgb($alpha, $c.R, $c.G, $c.B)
}

function Set-DeepSeekThemeColors($t, $accentBrush, $subBrush, $mutedBrush, $bodyBrush, $pctBrush, $badgeBg, $badgeFg) {
    $hdrAccentHex = if ($t.HeaderAccent) { $t.HeaderAccent } else { $t.Accent }
    $hdrAccentBrush = $BrushConv.ConvertFromString($hdrAccentHex)

    if ($DeepSeekHeaderBanner -and $t.HeaderDivider) {
        try { $DeepSeekHeaderBanner.BorderBrush = $BrushConv.ConvertFromString($t.HeaderDivider) } catch {}
    }
    if ($DeepSeekHeaderGradStop0 -and $t.HeaderGrad0) {
        try { $DeepSeekHeaderGradStop0.Color = $ColorConv.ConvertFromString($t.HeaderGrad0) } catch {}
    }
    if ($DeepSeekHeaderGradStop1 -and $t.HeaderGrad1) {
        try { $DeepSeekHeaderGradStop1.Color = $ColorConv.ConvertFromString($t.HeaderGrad1) } catch {}
    }
    if ($DeepSeekOrb1Stop0 -and $DeepSeekOrb1Stop1 -and $t.BarBrush) {
        try {
            $DeepSeekOrb1Stop0.Color = New-AlphaColor 54 $t.BarBrush
            $DeepSeekOrb1Stop1.Color = New-AlphaColor 0 $t.BarBrush
        } catch {}
    }
    if ($DeepSeekOrb2Stop0 -and $DeepSeekOrb2Stop1 -and $t.HeaderGrad0) {
        try {
            $DeepSeekOrb2Stop0.Color = New-AlphaColor 52 $t.HeaderGrad0
            $DeepSeekOrb2Stop1.Color = New-AlphaColor 0 $t.HeaderGrad0
        } catch {}
    }
    if ($DeepSeekWatermark) {
        $DeepSeekWatermark.Text = if ($t.WatermarkGlyph) { $t.WatermarkGlyph } else { "✧" }
        if ($t.WatermarkColor) {
            try { $DeepSeekWatermark.Foreground = $BrushConv.ConvertFromString($t.WatermarkColor) } catch {}
        }
    }
    if ($DeepSeekHeader)          { $DeepSeekHeader.Foreground          = $hdrAccentBrush }
    if ($DeepSeekBadge)           { $DeepSeekBadge.Background           = $badgeBg }
    if ($DeepSeekBadgeText)       { $DeepSeekBadgeText.Foreground       = $badgeFg }
    if ($DeepSeekStatusNotice)    { $DeepSeekStatusNotice.Foreground    = $mutedBrush }
    if ($RefreshDeepSeekBtn)      { $RefreshDeepSeekBtn.Foreground      = $hdrAccentBrush }
    if ($DeepSeekCurrencyLabel)   { $DeepSeekCurrencyLabel.Foreground   = $bodyBrush }
    if ($DeepSeekSubMetaText)     { $DeepSeekSubMetaText.Foreground     = $mutedBrush }
    if ($DeepSeekTotalText) {
        $isWarnGold = [bool]$script:isLowBalance -and ($null -eq $script:lastBalanceObject -or $script:lastBalanceObject.isAvailable -ne $false)
        $DeepSeekTotalText.Foreground = if ($isWarnGold) { $BrushConv.ConvertFromString("#FF85450C") } else { $pctBrush }
    }
    if ($DeepSeekRatioTrack -and $t.TrackBg) {
        try {
            $trkB = [System.Windows.Media.SolidColorBrush]::new((New-AlphaColor 165 $t.TrackBg))
            $trkB.Freeze()
            $DeepSeekRatioTrack.Background = $trkB
        } catch {}
    }
    if ($t.BarBrush) {
        try {
            $barB = $BrushConv.ConvertFromString($t.BarBrush)
            if ($DeepSeekFillBar)     { $DeepSeekFillBar.Background = $barB }
            if ($DeepSeekToppedUpDot) { $DeepSeekToppedUpDot.Fill   = $barB }
        } catch {}
    }
    if ($DeepSeekBreakdownText)   { $DeepSeekBreakdownText.Foreground   = $subBrush }
    $Window.Resources["GrantPaperBrush"] = $BrushConv.ConvertFromString($t.GrantPaper)
    $Window.Resources["GrantInkBrush"]   = $BrushConv.ConvertFromString($t.GrantInk)
    if ($DeepSeekMsgTitle)        { $DeepSeekMsgTitle.Foreground        = $hdrAccentBrush }
    if ($DeepSeekMsgDetail)       { $DeepSeekMsgDetail.Foreground       = $bodyBrush }
    if ($DeepSeekDivStop0 -and $DeepSeekDivStop1 -and $t.HeaderDivider) {
        try {
            $DeepSeekDivStop0.Color = New-AlphaColor 80 $t.HeaderDivider
            $DeepSeekDivStop1.Color = New-AlphaColor 10 $t.HeaderDivider
        } catch {}
    }
    if ($DeepSeekMsgSubHint)      { $DeepSeekMsgSubHint.Foreground      = $mutedBrush }
    if ($DeepSeekMsgRightHint)    { $DeepSeekMsgRightHint.Foreground    = $subBrush }
    if ($DeepSeekFooterLeft)      { $DeepSeekFooterLeft.Foreground      = $mutedBrush }
    if ($DeepSeekFooterRight)     { $DeepSeekFooterRight.Foreground     = $mutedBrush }
}

function Update-Theme {
    $t = Get-CurrentTheme
    if ($script:TrayMenu) { Update-TrayMenuTheme }
    $bgBrush     = $BrushConv.ConvertFromString($t.BubbleBg)
    $borderBrush = $BrushConv.ConvertFromString($t.Border)
    $accentBrush = $BrushConv.ConvertFromString($t.Accent)
    $subBrush    = $BrushConv.ConvertFromString($t.SubText)
    $mutedBrush  = $BrushConv.ConvertFromString($t.MutedText)
    $bodyBrush   = $BrushConv.ConvertFromString($t.BodyText)
    $pctBrush    = $BrushConv.ConvertFromString($t.PercentText)
    $trackBrush  = $BrushConv.ConvertFromString($t.TrackBg)
    $badgeBg     = $BrushConv.ConvertFromString($t.BadgeBg)
    $badgeFg     = $BrushConv.ConvertFromString($t.BadgeFg)
    $hoverBrush  = $BrushConv.ConvertFromString($t.HoverBg)

    $Window.Resources["ThemeBorderBrush"] = $borderBrush
    $Window.Resources["ThemeAccentBrush"] = $accentBrush
    $Window.Resources["ThemeHoverBrush"]  = $hoverBrush

    $BubbleBorder.Background      = $bgBrush
    $BubbleBorder.BorderBrush     = $borderBrush
    if ($script:currentBubblePanel -ne "quota") {
        $BubbleBorder.BorderThickness = [System.Windows.Thickness]::new(2.2)
    }
    if ($Tail) {
        $Tail.Background      = $bgBrush
        $Tail.BorderBrush     = $borderBrush
        $Tail.BorderThickness = [System.Windows.Thickness]::new(1.8)
    }
    if ($TailNear) {
        $TailNear.Background      = $bgBrush
        $TailNear.BorderBrush     = $borderBrush
        $TailNear.BorderThickness = [System.Windows.Thickness]::new(1.5)
    }
    $shadowColor = $ColorConv.ConvertFromString($t.ShadowColor)
    if ($BubbleShadow) {
        $BubbleShadow.Color       = $shadowColor
        $BubbleShadow.ShadowDepth = 4
        $BubbleShadow.Opacity     = 0.26
    }
    if ($TailShadow) {
        $TailShadow.Color       = $shadowColor
        $TailShadow.BlurRadius  = 9
        $TailShadow.ShadowDepth = 2
        $TailShadow.Opacity     = 0.25
    }
    if ($TailNearShadow) {
        $TailNearShadow.Color       = $shadowColor
        $TailNearShadow.BlurRadius  = 7
        $TailNearShadow.ShadowDepth = 2
        $TailNearShadow.Opacity     = 0.23
    }

    if ($WorkCoopHintInline) { $WorkCoopHintInline.Foreground = $mutedBrush }
    if ($script:WorkCoopHintTextBlock -and (-not [Object]::ReferenceEquals($script:WorkCoopHintTextBlock, $WorkCoopHintInline))) {
        $script:WorkCoopHintTextBlock.Foreground = $mutedBrush
    }
    $WorkTask.Foreground = $bodyBrush

    if ($script:agentBusy -and $script:lastWorkStatusObj -and $WorkTask) {
        $nextWorkText = Get-WorkBubbleDisplayTask $script:lastWorkStatusObj
        if ($WorkTask.Text -cne $nextWorkText) { $WorkTask.Text = $nextWorkText }
    }
    $activeWorkState = if ($script:currentBubblePanel -eq "work" -and $script:lastAgentState) { $script:lastAgentState } else { "working" }
    if ($script:currentBubblePanel -notin @("quota", "claude", "quote")) {
        [void](Apply-WorkVisualStyle $activeWorkState $t)
    }
    if ($script:currentBubblePanel -eq "work" -and $WorkStatusPanel -and $WorkStatusPanel.Visibility -eq [System.Windows.Visibility]::Visible) {
        Update-WorkTaskLineBudget
    }

    $QuotaHeaderWash.Color = $ColorConv.ConvertFromString($t.HeaderGrad0)
    $QuotaHeaderPaper.Color = $bgBrush.Color
    $Window.Resources["QuotaRuleBrush"] = $BrushConv.ConvertFromString($t.HeaderDivider)
    $Window.Resources["QuotaStubBrush"] = $badgeBg
    $stampRole = if ($Themes.ContainsKey([string]$Config.Character)) { [string]$Config.Character } else { "claude" }
    $stamp = $script:QuotaStampSets.embossed[$stampRole]
    if ($Config.QuotaStampStyle -eq "lineart" -and $script:QuotaStampSets.lineart[$stampRole]) {
        $stamp = $script:QuotaStampSets.lineart[$stampRole]
    }
    $ShortQuotaStamp.Source = $stamp
    $WorkBodyWatermark.Source = $stamp
    if ($QuoteStampWatermark) { $QuoteStampWatermark.Source = $stamp }
    if ($ClaudeDualStamp)     { $ClaudeDualStamp.Source = $stamp }
    if ($ClaudeWeeklyStamp)   { $ClaudeWeeklyStamp.Source = $stamp }
    if ($ClaudeEmptyStamp)    { $ClaudeEmptyStamp.Source = $stamp }
    if ($ClaudeQuotaIcon -and $script:AgentIcons -and $script:AgentIcons.ContainsKey("claude")) {
        $ClaudeQuotaIcon.Source = $script:AgentIcons["claude"]
    }
    $QuotaSourceIcon.Source = $script:AgentIcons["codex"]
    $QuotaHeader.Foreground      = $accentBrush
    $QuotaPlanBadge.Background   = $badgeBg
    $QuotaPlanText.Foreground    = $badgeFg
    $QuotaResetNotice.Foreground = $mutedBrush
    $RefreshQuotaBtn.Foreground  = $accentBrush
    $ShortLabel.Foreground       = $subBrush
    $ShortReset.Foreground       = $mutedBrush
    $ShortTrack.Background       = $trackBrush
    $WeekLabel.Foreground        = $subBrush
    $WeekReset.Foreground        = $mutedBrush
    $WeekTrack.Background        = $trackBrush

    $QuoteSpeaker.Text       = $t.SpeakerName
    $QuoteSpeaker.Foreground = [System.Windows.Media.Brushes]::White
    if ($QuoteGlyph) {
        $QuoteGlyph.Text = if ($t.WatermarkGlyph) { [string]$t.WatermarkGlyph } else { "✧" }
        $QuoteGlyph.Foreground = $BrushConv.ConvertFromString("#F0FFFFFF")
    }
    if ($QuoteNameplate) {
        $QuoteNameplate.Background  = $accentBrush
        $QuoteNameplate.BorderBrush = $bgBrush
    }
    if ($QuoteHintBadge) { $QuoteHintBadge.Background = [System.Windows.Media.Brushes]::Transparent }
    $QuoteHint.Foreground    = $badgeFg
    $QuoteText.Foreground    = $bodyBrush
    Sync-QuoteBubbleChrome $t

    Set-DeepSeekThemeColors $t $accentBrush $subBrush $mutedBrush $bodyBrush $pctBrush $badgeBg $badgeFg
    if (Get-Command Set-ClaudeQuotaThemeColors -ErrorAction SilentlyContinue) {
        Set-ClaudeQuotaThemeColors $t $accentBrush $subBrush $mutedBrush $bodyBrush $badgeBg $badgeFg
    }

    Update-QuotaColors
    Update-DetailWindowTheme
    if ($script:agentBusy -and $script:lastWorkStatusObj -and ([bool]$Config.HoverDetailsEnabled -or ($script:DetailWindow -and $script:DetailWindow.IsVisible))) {
        Update-DetailWindowContent $script:lastWorkStatusObj
    }
}

function Sync-BubbleGeometryAndAnchor {
    if (-not $Bubble -or -not $BubbleBorder -or -not $Window) { return }
    $bs = if ($Config.BubbleScale) { [double]$Config.BubbleScale } else { 1.0 }
    $bs = [Math]::Max(0.8, [Math]::Min(1.3, $bs))
    $isWork = ($script:currentBubblePanel -eq "work")
    $isQuote = ($script:currentBubblePanel -eq "quote")
    $isTicket = ($script:currentBubblePanel -eq "quota")
    $targetW = if ($isWork -or $isTicket) { 254.0 } else { 264.0 }
    # Keep the original non-work card center and bottom anchor as the ticket narrows.
    $baseLeft = if ($isWork) { 30.0 } elseif ($isTicket) { 31.0 } else { 26.0 }
    $maxWorkH = if ($script:WorkCardMaxHeightOverride -gt 0) { [double]$script:WorkCardMaxHeightOverride } else { 128.0 }

    $BubbleBorder.Width = $targetW
    if ($isTicket) {
        $ticketHeight = 104.0 + [Math]::Round(60.0 * [Math]::Max(0.0, [double]$Config.FontScale - 1.0))
        $BubbleBorder.Height = $ticketHeight
        $BubbleBorder.MinHeight = $ticketHeight
        $BubbleBorder.MaxHeight = $ticketHeight
        $BubbleBorder.Padding = [System.Windows.Thickness]::new(0)
        $BubbleBorder.BorderThickness = [System.Windows.Thickness]::new(1, 1, 1, 2)
        $BubbleBorder.CornerRadius = [System.Windows.CornerRadius]::new(13)
        $seam = $targetW - $BubbleBorder.BorderThickness.Right - $QuotaStubColumn.Width.Value
        $QuotaTicketClip.Children[1].Center = [System.Windows.Point]::new($seam, 0)
        $QuotaTicketClip.Children[2].Center = [System.Windows.Point]::new($seam, $ticketHeight)
        $BubbleBorder.Clip = $QuotaTicketClip
    } elseif ($isWork) {
        $BubbleBorder.Height    = [double]::NaN
        $BubbleBorder.MinHeight = 72.0
        $BubbleBorder.MaxHeight = $maxWorkH
        $BubbleBorder.Padding   = [System.Windows.Thickness]::new(0)
    } elseif ($isQuote) {
        # Keep QuoteTextMeasure synced if QuoteText.Text was assigned directly outside Set-QuoteDisplayText
        if ($QuoteTextMeasure -and $QuoteText -and ((-not $script:QuoteTypewriterTimer) -or (-not $script:QuoteTypewriterTimer.IsEnabled))) {
            if ($QuoteTextMeasure.Text -cne $QuoteText.Text) { $QuoteTextMeasure.Text = $QuoteText.Text }
        }
        $BubbleBorder.Height          = [double]::NaN
        $BubbleBorder.MinHeight       = 88.0
        $BubbleBorder.MaxHeight       = 132.0
        $BubbleBorder.Padding         = [System.Windows.Thickness]::new(0)
        $BubbleBorder.BorderThickness = [System.Windows.Thickness]::new(0)
        $BubbleBorder.Background      = [System.Windows.Media.Brushes]::Transparent
    } else {
        $BubbleBorder.Height    = 130.0
        $BubbleBorder.MinHeight = 130.0
        $BubbleBorder.MaxHeight = 130.0
        $BubbleBorder.Padding   = [System.Windows.Thickness]::new(0)
    }

    if (-not $isTicket -and $BubbleBorder.Clip) {
        $BubbleBorder.Clip = $null
        $BubbleBorder.CornerRadius = [System.Windows.CornerRadius]::new(18)
    }
    $Bubble.Width  = $targetW
    $Bubble.Height = [double]::NaN
    [System.Windows.Controls.Canvas]::SetLeft($Bubble, $baseLeft + ($bs - 1.0) * 55.0)

    # Flush Measure -> Arrange synchronously before reading ActualHeight so Top/Origin never lag by 1 frame
    if ($isQuote -and $QuotePanel) {
        if ($QuoteBodyHost) { $QuoteBodyHost.InvalidateMeasure() }
        $QuotePanel.InvalidateMeasure()
    }
    $BubbleBorder.InvalidateMeasure()
    $Bubble.InvalidateMeasure()
    if ($Window.IsLoaded -or $Bubble.IsArrangeValid) {
        $Window.UpdateLayout()
    } else {
        $Bubble.Measure([System.Windows.Size]::new($targetW, 390.0))
        $Bubble.Arrange([System.Windows.Rect]::new(0, 0, $targetW, $Bubble.DesiredSize.Height))
        $Bubble.UpdateLayout()
    }

    $rawCardH = if ($BubbleBorder.ActualHeight -gt 1.0) {
        [double]$BubbleBorder.ActualHeight
    } elseif ($BubbleBorder.DesiredSize.Height -gt 1.0) {
        [double]$BubbleBorder.DesiredSize.Height
    } else {
        if ($isWork) { 72.0 } elseif ($isQuote) { 96.0 } else { 130.0 }
    }
    $cardH = if ($isWork) {
        [Math]::Max(72.0, [Math]::Min($maxWorkH, $rawCardH))
    } elseif ($isQuote) {
        [Math]::Max(88.0, [Math]::Min(132.0, $rawCardH))
    } else {
        $BubbleBorder.Height
    }
    if ($isQuote) {
        Update-QuoteCloudGeometry $targetW $cardH
    }

    $tailH = if ($BubbleTailPanel -and $BubbleTailPanel.ActualHeight -gt 1.0) {
        [double]$BubbleTailPanel.ActualHeight
    } elseif ($BubbleTailPanel -and $BubbleTailPanel.Height -gt 1.0) {
        [double]$BubbleTailPanel.Height
    } else {
        26.0
    }
    $totalH = [Math]::Max(1.0, $cardH + $tailH)

    [System.Windows.Controls.Canvas]::SetTop($Bubble, 169.0 - $cardH)
    $Bubble.RenderTransformOrigin = [System.Windows.Point]::new(0.50, [Math]::Round($cardH / $totalH, 4))
    if ($BubbleShadow -or $QuoteCloudShadow) {
        # The stage clips to the window. Keep the effect inside it at full zoom.
        # Reflection swaps left and right, so the smaller horizontal margin serves both facings.
        $stageWidth = $Root.Parent.Width
        $stageHeight = $Root.Parent.Height
        $centerX = [System.Windows.Controls.Canvas]::GetLeft($Root) + [System.Windows.Controls.Canvas]::GetLeft($Bubble) + $targetW / 2
        $halfWidth = $targetW * $bs / 2
        $bottom = [System.Windows.Controls.Canvas]::GetTop($Root) + 169.0
        $sideRoom = [Math]::Min($centerX - $halfWidth, $stageWidth - $centerX - $halfWidth)
        $topRoom = $bottom - $cardH * $bs
        $shDepth = if ($BubbleShadow) { $BubbleShadow.ShadowDepth } else { 4.0 }
        $bottomRoom = $stageHeight - $bottom - $shDepth * $bs
        $space = [Math]::Min([Math]::Min($sideRoom, $topRoom), $bottomRoom)
        $clampedBlur = [Math]::Max(0.0, [Math]::Min(16.0, [Math]::Floor(($space - 1.0) / $bs)))
        if ($BubbleShadow) { $BubbleShadow.BlurRadius = $clampedBlur }
        if ($QuoteCloudShadow) { $QuoteCloudShadow.BlurRadius = [Math]::Min(14.0, $clampedBlur) }
    }
    $Bubble.InvalidateArrange()
    if ($Window.IsLoaded -or $Bubble.IsArrangeValid) {
        $Window.UpdateLayout()
    }

    if ($isWork -and $script:LastWorkLayoutSummary) {
        $script:LastWorkLayoutSummary.CardHeight = [Math]::Round($cardH, 2)
    }
    if ($script:DetailWindow -and $script:DetailWindow.IsVisible) {
        Update-DetailWindowPosition
    }
}

function Update-BubbleScale {
    if ($BubbleScale) {
        $BubbleScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $null)
        $BubbleScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $null)
        $bs = if ($Config.BubbleScale) { [double]$Config.BubbleScale } else { 1.0 }
        $bs = [Math]::Max(0.8, [Math]::Min(1.3, $bs))
        $Config.BubbleScale = $bs
        $BubbleScale.ScaleX = $bs
        $BubbleScale.ScaleY = $bs

        if ($script:currentBubblePanel -eq "work") {
            Update-WorkTaskLineBudget
        } else {
            Sync-BubbleGeometryAndAnchor
        }
    }
}

function Sync-WorkSourcesVisualScale([double]$fs) {
    $iconSz = [Math]::Round(13.0 * $fs, 1)
    if ($WorkSource) { $WorkSource.FontSize = [Math]::Round(10.5 * $fs, 1) }
    if ($WorkSourceCount) { $WorkSourceCount.FontSize = [Math]::Round(9.5 * $fs, 1) }
    if ($WorkSourceIcon) {
        $WorkSourceIcon.Width = $iconSz
        $WorkSourceIcon.Height = $iconSz
    }
    if ($script:WorkSecondaryPillPool) {
        foreach ($pill in $script:WorkSecondaryPillPool.Values) {
            if ($pill -and $pill.Tag -and $pill.Tag.Kind -eq "SourcePill") {
                if ($pill.Tag.Image) {
                    $pill.Tag.Image.Width = $iconSz
                    $pill.Tag.Image.Height = $iconSz
                }
                if ($pill.Tag.Label) {
                    $pill.Tag.Label.FontSize = [Math]::Round(10.5 * $fs, 1)
                }
            }
        }
    }
    $hintFs = [Math]::Round(9.5 * $fs, 1)
    if ($WorkCoopHintInline) { $WorkCoopHintInline.FontSize = $hintFs }
    if ($script:WorkCoopHintTextBlock -and (-not [Object]::ReferenceEquals($script:WorkCoopHintTextBlock, $WorkCoopHintInline))) {
        $script:WorkCoopHintTextBlock.FontSize = $hintFs
    }
}

function Sync-DeepSeekFontScale {
    $fs = if ($Config.FontScale) { [double]$Config.FontScale } else { 1.0 }
    if ($fs -lt 0.80) { $fs = 0.80 }
    if ($fs -gt 1.40) { $fs = 1.40 }
    $pctFs = [Math]::Min(1.25, $fs)
    $metaFs = [Math]::Min(1.20, $fs)
    $isTimeout = [bool]$script:deepSeekTimeoutLayout
    $isSnapLbl = [bool]$script:deepSeekSnapshotLabelActive

    $baseHeader   = if ($isTimeout) { 11.0 } else { 11.8 }
    $baseNotice   = if ($isTimeout) { 9.2 } else { 9.8 }
    $baseCurrency = if ($isSnapLbl -or $isTimeout) { 10.2 } else { 11.2 }

    if ($DeepSeekHeader)          { $DeepSeekHeader.FontSize          = [Math]::Round($baseHeader * $fs, 2) }
    if ($DeepSeekBadgeText)       { $DeepSeekBadgeText.FontSize       = [Math]::Round(9.0 * $fs, 2) }
    if ($DeepSeekStatusNotice)    { $DeepSeekStatusNotice.FontSize    = [Math]::Round($baseNotice * $fs, 2) }
    if ($RefreshDeepSeekBtn)      { $RefreshDeepSeekBtn.FontSize      = [Math]::Round(11.2 * $fs, 2) }
    if ($DeepSeekCurrencyLabel)   { $DeepSeekCurrencyLabel.FontSize   = [Math]::Round($baseCurrency * $fs, 2) }
    if ($DeepSeekAvailableNotice) { $DeepSeekAvailableNotice.FontSize = [Math]::Round(9.4 * $metaFs, 2) }
    if ($DeepSeekTotalText)       { $DeepSeekTotalText.FontSize       = [Math]::Round(20.5 * $pctFs, 2) }
    if ($DeepSeekBreakdownText)   { $DeepSeekBreakdownText.FontSize   = [Math]::Round(10.4 * $fs, 2) }
    if ($DeepSeekGrantText)       { $DeepSeekGrantText.FontSize       = [Math]::Round(10.4 * $fs, 2) }
    if ($DeepSeekMsgTitle)        { $DeepSeekMsgTitle.FontSize        = [Math]::Round(11.6 * $pctFs, 2) }
    if ($DeepSeekMsgStatusText)   { $DeepSeekMsgStatusText.FontSize   = [Math]::Round(9.0 * $metaFs, 2) }
    if ($DeepSeekMsgDetail) {
        $DeepSeekMsgDetail.FontSize   = [Math]::Round(10.0 * $fs, 2)
        $lineH = [Math]::Ceiling(12.8 * $fs)
        $DeepSeekMsgDetail.LineHeight = $lineH
        $DeepSeekMsgDetail.MaxHeight  = [Math]::Ceiling($lineH * 2.0)
    }
    if ($DeepSeekMsgSubHint)      { $DeepSeekMsgSubHint.FontSize      = [Math]::Round(9.4 * $metaFs, 2) }
    if ($DeepSeekMsgRightHint)    { $DeepSeekMsgRightHint.FontSize    = [Math]::Round(9.4 * $metaFs, 2) }
    # Keep the footer's original maximum height so the larger base size does not squeeze the balance rows.
    $footerFontSize = [Math]::Round([Math]::Min(11.0, 10.2 * $fs), 2)
    if ($DeepSeekFooterLeft)      { $DeepSeekFooterLeft.FontSize      = $footerFontSize }
    if ($DeepSeekFooterRight)     { $DeepSeekFooterRight.FontSize     = $footerFontSize }

    $compact = ($fs -gt 1.05)
    $bodyPadW = if ($compact) { 13.0 } else { 17.0 }
    $cardPadW = if ($compact) { 15.0 } else { 17.0 }
    $bodyInnerW = [Math]::Max(80.0, 264.0 - 4.4 - $bodyPadW - $cardPadW - 1.2)
    $inf = [System.Windows.Size]::new([double]::PositiveInfinity, [double]::PositiveInfinity)

    # Compute header notice wrapping early so vertical tightness can react cleanly to 2-row header + 2-row subrow
    $noticeWrapped = $false
    if ($DeepSeekHeaderGrid -is [System.Windows.Controls.Grid] -and $DeepSeekStatusNotice -is [System.Windows.FrameworkElement]) {
        [System.Windows.Controls.Grid]::SetRow($DeepSeekStatusNotice, 0)
        [System.Windows.Controls.Grid]::SetColumn($DeepSeekStatusNotice, 1)
        [System.Windows.Controls.Grid]::SetColumnSpan($DeepSeekStatusNotice, 1)
        $DeepSeekStatusNotice.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Right
        $DeepSeekStatusNotice.Margin = [System.Windows.Thickness]::new(3, 0, 4, 0)

        $hdrPadW = if ($compact) { 15.5 } else { 18.5 }
        $cardInnerW = 264.0 - 4.4 - $hdrPadW
        $col0Stack = if ($DeepSeekHeader) { $DeepSeekHeader.Parent -as [System.Windows.FrameworkElement] } else { $null }
        $col0W = 0.0
        if ($col0Stack) { $col0Stack.InvalidateMeasure(); $col0Stack.Measure($inf); $col0W = $col0Stack.DesiredSize.Width }
        $btnW = 0.0
        if ($RefreshDeepSeekBtn -is [System.Windows.FrameworkElement]) { $RefreshDeepSeekBtn.InvalidateMeasure(); $RefreshDeepSeekBtn.Measure($inf); $btnW = $RefreshDeepSeekBtn.DesiredSize.Width }
        $DeepSeekStatusNotice.InvalidateMeasure(); $DeepSeekStatusNotice.Measure($inf)
        $availCol1W = [Math]::Max(0.0, $cardInnerW - $col0W - $btnW)

        if ($DeepSeekStatusNotice.DesiredSize.Width -gt ($availCol1W + 0.5)) {
            $noticeWrapped = $true
            [System.Windows.Controls.Grid]::SetRow($DeepSeekStatusNotice, 1)
            [System.Windows.Controls.Grid]::SetColumn($DeepSeekStatusNotice, 0)
            [System.Windows.Controls.Grid]::SetColumnSpan($DeepSeekStatusNotice, 2)
            $DeepSeekStatusNotice.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Left
            $DeepSeekStatusNotice.Margin = [System.Windows.Thickness]::new(0, 1, 0, 0)
        }
    }

    # P2-01: Adaptive single-row vs two-row legend so Recharge & Grant never overlap at 1.3x-1.4x or 4-digit balances
    $useTwoRowSub = $false
    if ($DeepSeekSubRowGrid -is [System.Windows.Controls.Grid] -and $DeepSeekRechargeLegend -is [System.Windows.FrameworkElement] -and $DeepSeekGrantLegend -is [System.Windows.FrameworkElement]) {
        [System.Windows.Controls.Grid]::SetRow($DeepSeekRechargeLegend, 0)
        [System.Windows.Controls.Grid]::SetColumn($DeepSeekRechargeLegend, 0)
        [System.Windows.Controls.Grid]::SetColumnSpan($DeepSeekRechargeLegend, 1)
        [System.Windows.Controls.Grid]::SetRow($DeepSeekGrantLegend, 0)
        [System.Windows.Controls.Grid]::SetColumn($DeepSeekGrantLegend, 1)
        [System.Windows.Controls.Grid]::SetColumnSpan($DeepSeekGrantLegend, 1)
        $DeepSeekGrantLegend.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Right
        $DeepSeekGrantLegend.Margin = [System.Windows.Thickness]::new(6, 0, 0, 0)

        if ($DeepSeekOkPanel -and $DeepSeekOkPanel.Visibility -eq [System.Windows.Visibility]::Visible -and $DeepSeekGrantLegend.Visibility -eq [System.Windows.Visibility]::Visible) {
            if ($DeepSeekBreakdownText) { $DeepSeekBreakdownText.InvalidateMeasure(); $DeepSeekBreakdownText.Measure($inf) }
            $DeepSeekRechargeLegend.InvalidateMeasure(); $DeepSeekRechargeLegend.Measure($inf)
            $DeepSeekGrantLegend.InvalidateMeasure(); $DeepSeekGrantLegend.Measure($inf)
            if (($DeepSeekRechargeLegend.DesiredSize.Width + $DeepSeekGrantLegend.DesiredSize.Width + 8.0) -gt $bodyInnerW) {
                $useTwoRowSub = $true
                [System.Windows.Controls.Grid]::SetColumnSpan($DeepSeekRechargeLegend, 2)
                [System.Windows.Controls.Grid]::SetRow($DeepSeekGrantLegend, 1)
                [System.Windows.Controls.Grid]::SetColumn($DeepSeekGrantLegend, 0)
                [System.Windows.Controls.Grid]::SetColumnSpan($DeepSeekGrantLegend, 2)
                $DeepSeekGrantLegend.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Left
                $DeepSeekGrantLegend.Margin = [System.Windows.Thickness]::new(0, 1.5, 0, 0)
            }
        }
    }

    # P2-02: Adaptive message header grid so DeepSeekMsgTitle & DeepSeekMsgStatusPill never intersect
    $useTwoRowMsgHdr = $false
    if ($DeepSeekMsgHeaderGrid -is [System.Windows.Controls.Grid] -and $DeepSeekMsgTitle -is [System.Windows.FrameworkElement] -and $DeepSeekMsgStatusPill -is [System.Windows.FrameworkElement]) {
        [System.Windows.Controls.Grid]::SetRow($DeepSeekMsgTitle, 0)
        [System.Windows.Controls.Grid]::SetColumn($DeepSeekMsgTitle, 1)
        [System.Windows.Controls.Grid]::SetColumnSpan($DeepSeekMsgTitle, 1)
        [System.Windows.Controls.Grid]::SetRow($DeepSeekMsgStatusPill, 0)
        [System.Windows.Controls.Grid]::SetColumn($DeepSeekMsgStatusPill, 2)
        [System.Windows.Controls.Grid]::SetColumnSpan($DeepSeekMsgStatusPill, 1)
        $DeepSeekMsgStatusPill.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Right
        $DeepSeekMsgStatusPill.Margin = [System.Windows.Thickness]::new(6, 0, 0, 0)

        if ($DeepSeekMsgPanel -and $DeepSeekMsgPanel.Visibility -eq [System.Windows.Visibility]::Visible) {
            $msgDotW = 0.0
            if ($DeepSeekMsgDot -is [System.Windows.FrameworkElement]) {
                $DeepSeekMsgDot.InvalidateMeasure(); $DeepSeekMsgDot.Measure($inf); $msgDotW = $DeepSeekMsgDot.DesiredSize.Width
            }
            $DeepSeekMsgTitle.InvalidateMeasure(); $DeepSeekMsgTitle.Measure($inf)
            $DeepSeekMsgStatusPill.InvalidateMeasure(); $DeepSeekMsgStatusPill.Measure($inf)
            if (($msgDotW + $DeepSeekMsgTitle.DesiredSize.Width + $DeepSeekMsgStatusPill.DesiredSize.Width + 8.0) -gt $bodyInnerW) {
                $useTwoRowMsgHdr = $true
                [System.Windows.Controls.Grid]::SetColumnSpan($DeepSeekMsgTitle, 2)
                [System.Windows.Controls.Grid]::SetRow($DeepSeekMsgStatusPill, 1)
                [System.Windows.Controls.Grid]::SetColumn($DeepSeekMsgStatusPill, 1)
                [System.Windows.Controls.Grid]::SetColumnSpan($DeepSeekMsgStatusPill, 2)
                $DeepSeekMsgStatusPill.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Left
                $DeepSeekMsgStatusPill.Margin = [System.Windows.Thickness]::new(0, 2, 0, 0)
            }
        }
    }

    $msgCompactRoom = ($DeepSeekMsgPanel -and $DeepSeekMsgPanel.Visibility -eq [System.Windows.Visibility]::Visible -and ($fs -ge 1.14 -or $useTwoRowMsgHdr))
    $extraTight = ($isTimeout -and ($useTwoRowSub -or $useTwoRowMsgHdr) -and $fs -ge 1.25) -or ($msgCompactRoom -and $fs -ge 1.25)
    $twoRowOkTight = ($DeepSeekOkPanel -and $DeepSeekOkPanel.Visibility -eq [System.Windows.Visibility]::Visible -and $useTwoRowSub -and ($noticeWrapped -or $fs -ge 1.25))
    $dualRowOkTight = ($twoRowOkTight -and $noticeWrapped)
    if ($DeepSeekMsgDivider) {
        $DeepSeekMsgDivider.Visibility = if ($msgCompactRoom -and $fs -ge 1.25) { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible }
    }
    if ($DeepSeekMsgDetail) {
        $detailGap = if ($msgCompactRoom -and $fs -ge 1.25) { 0 } else { 1 }
        $DeepSeekMsgDetail.Margin = [System.Windows.Thickness]::new(0, $detailGap, 0, $detailGap)
    }

    $metaLineH = if ($twoRowOkTight) { [Math]::Ceiling(10.8 * $metaFs) } else { [Math]::Ceiling(12.2 * $metaFs) }
    if ($DeepSeekAvailPillText) {
        $DeepSeekAvailPillText.FontSize   = [Math]::Round(9.6 * $metaFs, 2)
        $DeepSeekAvailPillText.LineHeight = $metaLineH
    }
    if ($DeepSeekSubMetaText) {
        $DeepSeekSubMetaText.FontSize     = [Math]::Round(9.6 * $metaFs, 2)
        $DeepSeekSubMetaText.LineHeight   = $metaLineH
    }

    # Trim font internal leading in large-scale two-row breakdown cards so Row 0 stays strictly inside FrostedCard and above RatioTrack
    $blkStrat = [System.Windows.LineStackingStrategy]::BlockLineHeight
    $maxStrat = [System.Windows.LineStackingStrategy]::MaxHeight
    if ($dualRowOkTight) {
        if ($DeepSeekHeader) {
            $DeepSeekHeader.LineStackingStrategy = $blkStrat
            $DeepSeekHeader.LineHeight = [Math]::Ceiling($DeepSeekHeader.FontSize * 1.15)
        }
        if ($DeepSeekStatusNotice) {
            $DeepSeekStatusNotice.LineStackingStrategy = $blkStrat
            $DeepSeekStatusNotice.LineHeight = [Math]::Ceiling($DeepSeekStatusNotice.FontSize * 1.12)
            $DeepSeekStatusNotice.Margin = [System.Windows.Thickness]::new(0)
        }
    } else {
        if ($DeepSeekHeader) {
            $DeepSeekHeader.LineStackingStrategy = $maxStrat
            $DeepSeekHeader.LineHeight = [double]::NaN
        }
        if ($DeepSeekStatusNotice) {
            $DeepSeekStatusNotice.LineStackingStrategy = $maxStrat
            $DeepSeekStatusNotice.LineHeight = [double]::NaN
        }
    }
    if ($twoRowOkTight) {
        if ($DeepSeekCurrencyLabel) {
            $DeepSeekCurrencyLabel.LineStackingStrategy = $blkStrat
            $DeepSeekCurrencyLabel.LineHeight = [Math]::Ceiling($DeepSeekCurrencyLabel.FontSize * 1.10)
        }
        if ($DeepSeekTotalText) {
            $DeepSeekTotalText.LineStackingStrategy = $blkStrat
            $DeepSeekTotalText.LineHeight = [Math]::Ceiling($DeepSeekTotalText.FontSize * 1.06)
            $DeepSeekTotalText.Margin = [System.Windows.Thickness]::new(6, 0, 0, 0)
        }
        if ($DeepSeekBreakdownText) {
            $DeepSeekBreakdownText.LineStackingStrategy = $blkStrat
            $DeepSeekBreakdownText.LineHeight = [Math]::Ceiling($DeepSeekBreakdownText.FontSize * 1.08)
        }
        if ($DeepSeekGrantText) {
            $DeepSeekGrantText.LineStackingStrategy = $blkStrat
            $DeepSeekGrantText.LineHeight = [Math]::Ceiling($DeepSeekGrantText.FontSize * 1.08)
        }
        if ($DeepSeekAvailPill) {
            $DeepSeekAvailPill.Padding = [System.Windows.Thickness]::new(4.5, 0.5, 4.5, 0.5)
        }
        if ($DeepSeekGrantLegend) {
            $DeepSeekGrantLegend.Margin = [System.Windows.Thickness]::new(0, 0.5, 0, 0)
        }
    } else {
        if ($DeepSeekCurrencyLabel) {
            $DeepSeekCurrencyLabel.LineStackingStrategy = $maxStrat
            $DeepSeekCurrencyLabel.LineHeight = [double]::NaN
        }
        if ($DeepSeekTotalText) {
            $DeepSeekTotalText.LineStackingStrategy = $maxStrat
            $DeepSeekTotalText.LineHeight = [double]::NaN
            $DeepSeekTotalText.Margin = [System.Windows.Thickness]::new(6, -1, 0, 0)
        }
        if ($DeepSeekBreakdownText) {
            $DeepSeekBreakdownText.LineStackingStrategy = $maxStrat
            $DeepSeekBreakdownText.LineHeight = [double]::NaN
        }
        if ($DeepSeekGrantText) {
            $DeepSeekGrantText.LineStackingStrategy = $maxStrat
            $DeepSeekGrantText.LineHeight = [double]::NaN
        }
        if ($DeepSeekAvailPill) {
            $DeepSeekAvailPill.Padding = [System.Windows.Thickness]::new(5.5, 1.5, 5.5, 1.5)
        }
    }

    if ($dualRowOkTight) {
        if ($DeepSeekHeaderBanner)  { $DeepSeekHeaderBanner.Padding  = [System.Windows.Thickness]::new(8, 1.5, 7.5, 1.5) }
        if ($DeepSeekBodyHost)      { $DeepSeekBodyHost.Padding      = [System.Windows.Thickness]::new(6.5, 1.0, 6.5, 1.0) }
        if ($DeepSeekFrostedCard)   { $DeepSeekFrostedCard.Padding   = [System.Windows.Thickness]::new(7.5, 1.0, 7.5, 1.0) }
        if ($DeepSeekMetaBadgeLine) { $DeepSeekMetaBadgeLine.Margin  = [System.Windows.Thickness]::new(0, 0.5, 0, 0) }
        if ($DeepSeekRatioTrack) {
            $DeepSeekRatioTrack.Height = 4.0
            $DeepSeekRatioTrack.Margin = [System.Windows.Thickness]::new(0, 1.0, 0, 1.0)
        }
        if ($DeepSeekFooterGrid)    { $DeepSeekFooterGrid.Margin     = [System.Windows.Thickness]::new(2, 1, 2, 0) }
    } elseif ($twoRowOkTight -or $extraTight) {
        if ($DeepSeekHeaderBanner)  { $DeepSeekHeaderBanner.Padding  = [System.Windows.Thickness]::new(8, 2, 7.5, 2) }
        if ($DeepSeekBodyHost)      { $DeepSeekBodyHost.Padding      = [System.Windows.Thickness]::new(6.5, 1.5, 6.5, 1.5) }
        if ($DeepSeekFrostedCard)   { $DeepSeekFrostedCard.Padding   = [System.Windows.Thickness]::new(7.5, 1.5, 7.5, 1.5) }
        if ($DeepSeekMetaBadgeLine) { $DeepSeekMetaBadgeLine.Margin  = [System.Windows.Thickness]::new(0, 1, 0, 0) }
        if ($DeepSeekRatioTrack) {
            $DeepSeekRatioTrack.Height = 4.5
            $DeepSeekRatioTrack.Margin = [System.Windows.Thickness]::new(0, 1.5, 0, 1.5)
        }
        if ($DeepSeekFooterGrid)    { $DeepSeekFooterGrid.Margin     = [System.Windows.Thickness]::new(2, 1, 2, 0) }
    } elseif ($compact) {
        if ($DeepSeekHeaderBanner)  { $DeepSeekHeaderBanner.Padding  = [System.Windows.Thickness]::new(8, 2.5, 7.5, 2.5) }
        if ($DeepSeekBodyHost)      { $DeepSeekBodyHost.Padding      = [System.Windows.Thickness]::new(6.5, 2, 6.5, 1.5) }
        if ($DeepSeekFrostedCard)   { $DeepSeekFrostedCard.Padding   = [System.Windows.Thickness]::new(7.5, 2.5, 7.5, 2.5) }
        if ($DeepSeekMetaBadgeLine) { $DeepSeekMetaBadgeLine.Margin  = [System.Windows.Thickness]::new(0, 2, 0, 0) }
        if ($DeepSeekRatioTrack) {
            $DeepSeekRatioTrack.Height = 4.8
            $DeepSeekRatioTrack.Margin = [System.Windows.Thickness]::new(0, 2, 0, 2.5)
        }
        if ($DeepSeekFooterGrid)    { $DeepSeekFooterGrid.Margin     = [System.Windows.Thickness]::new(2, 1.5, 2, 0) }
    } else {
        if ($DeepSeekHeaderBanner)  { $DeepSeekHeaderBanner.Padding  = [System.Windows.Thickness]::new(10, 4, 8.5, 4) }
        if ($DeepSeekBodyHost)      { $DeepSeekBodyHost.Padding      = [System.Windows.Thickness]::new(8.5, 4, 8.5, 3.5) }
        if ($DeepSeekFrostedCard)   { $DeepSeekFrostedCard.Padding   = [System.Windows.Thickness]::new(8.5, 4, 8.5, 4) }
        if ($DeepSeekMetaBadgeLine) { $DeepSeekMetaBadgeLine.Margin  = [System.Windows.Thickness]::new(0, 3, 0, 0) }
        if ($DeepSeekRatioTrack) {
            $DeepSeekRatioTrack.Height = 6.0
            $DeepSeekRatioTrack.Margin = [System.Windows.Thickness]::new(0, 3, 0, 4)
        }
        if ($DeepSeekFooterGrid)    { $DeepSeekFooterGrid.Margin     = [System.Windows.Thickness]::new(3, 2, 3, 0) }
    }

    if ($RefreshDeepSeekBtn -and $DeepSeekHeaderBanner) {
        # Use the banner padding as part of the right-hand hit area without reducing the body budget.
        $bannerPadding = $DeepSeekHeaderBanner.Padding
        $RefreshDeepSeekBtn.Margin = [System.Windows.Thickness]::new(0, -$bannerPadding.Top, 0, -$bannerPadding.Bottom)
    }
    if ($DeepSeekFooterGrid) {
        $hideFooterForCompact = ($useTwoRowSub -or $msgCompactRoom -or ($isTimeout -and $fs -ge 1.15))
        $DeepSeekFooterGrid.Visibility = if ($hideFooterForCompact) { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible }
    }
    if ($script:currentBubblePanel -eq "deepseek" -and $BubbleBorder) {
        $BubbleBorder.Padding = [System.Windows.Thickness]::new(0)
    }
}

function Update-FontScale {
    $fs = if ($Config.FontScale) { [double]$Config.FontScale } else { 1.0 }
    if ($fs -lt 0.80) { $fs = 0.80 }
    if ($fs -gt 1.40) { $fs = 1.40 }
    $pctFs = [Math]::Min(1.25, $fs)
    $WorkHeader.FontSize       = [Math]::Round(12.5 * $fs, 1)
    if ($WorkDot) {
        $dotSz = [Math]::Round(8.5 * $fs, 1)
        $WorkDot.Width = $dotSz
        $WorkDot.Height = $dotSz
    }
    Sync-WorkSourcesVisualScale $fs
    $WorkTask.FontSize         = [Math]::Round(12.5 * $fs, 1)
    $WorkTask.LineHeight       = [Math]::Ceiling(18.0 * $fs)
    $QuotaHeader.FontSize      = [Math]::Round(12.5 * $fs, 1)
    $QuotaPlanText.FontSize    = [Math]::Round(10.0 * $fs, 1)
    $QuotaPlanText.MaxWidth    = [Math]::Ceiling(48 * $fs)
    $QuotaPlanBadge.Margin     = if ($fs -ge 1.15) { [System.Windows.Thickness]::new(0,0,0,2) } else { [System.Windows.Thickness]::new(0) }
    $QuotaResetNotice.FontSize = [Math]::Round(10.0 * $fs, 1)
    $ShortLabel.FontSize       = [Math]::Round(11.5 * $fs, 1)
    $ShortReset.FontSize       = [Math]::Round(10.5 * $fs, 1)
    $ShortPercent.FontSize     = [Math]::Round(18.0 * $pctFs, 1)
    $WeekLabel.FontSize        = [Math]::Round(11.5 * $fs, 1)
    $WeekReset.FontSize        = [Math]::Round(10.5 * $fs, 1)
    $WeekPercent.FontSize      = [Math]::Round(18.0 * $pctFs, 1)
    $alertFontSize = [Math]::Round(10.0 * [Math]::Min(1.20, $fs), 1)
    if ($ShortQuotaAlert) { $ShortQuotaAlert.FontSize = $alertFontSize }
    if ($WeekQuotaAlert) { $WeekQuotaAlert.FontSize = $alertFontSize }
    # Reserve space for both warning text and percentage without shifting the seam on refresh.
    $QuotaStubColumn.Width = [System.Windows.GridLength]::new(78 + [Math]::Ceiling(45.0 * [Math]::Max(0.0, $fs - 1.0)))
    # At larger sizes reserve the subscription's natural width before fitting the title.
    $headerCols = $QuotaPlanBadge.Parent.Parent.ColumnDefinitions
    $star = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
    $headerCols[1].Width = if ($fs -ge 1.15) { $star } else { [System.Windows.GridLength]::Auto }
    $headerCols[2].Width = if ($fs -ge 1.15) { [System.Windows.GridLength]::Auto } else { $star }
    $QuotaResetNotice.MaxWidth = if ($fs -ge 1.15) { $QuotaPlanText.MaxWidth + 8 } else { [double]::PositiveInfinity }
    $metaDock = if ($fs -ge 1.15) { [System.Windows.Controls.Dock]::Top } else { [System.Windows.Controls.Dock]::Left }
    [System.Windows.Controls.DockPanel]::SetDock($QuotaPlanBadge, $metaDock)
    $QuotaPlanBadge.HorizontalAlignment = if ($fs -ge 1.15) { "Right" } else { "Left" }
    $stackTime = $fs -ge 1.30
    $timeCell = if ($stackTime) { 0 } else { 1 }
    foreach ($reset in @($ShortReset, $WeekReset)) {
        [System.Windows.Controls.Grid]::SetRow($reset, [int]$stackTime)
        [System.Windows.Controls.Grid]::SetColumn($reset, $timeCell)
        [System.Windows.Controls.Grid]::SetColumnSpan($reset, (2 - $timeCell))
        $reset.Margin = [System.Windows.Thickness]::new((5 * $timeCell), 0, 0, 0)
        $reset.LineHeight = [Math]::Ceiling(12.0 * $fs)
    }
    foreach ($label in @($ShortLabel, $WeekLabel)) {
        $label.LineHeight = [Math]::Ceiling(13.0 * $fs)
    }
    $quoteNameFs = [Math]::Min(1.22, $fs)
    $QuoteSpeaker.FontSize     = [Math]::Round(11.2 * $quoteNameFs, 1)
    if ($QuoteGlyph) { $QuoteGlyph.FontSize = [Math]::Round(9.8 * $quoteNameFs, 1) }
    $QuoteHint.FontSize        = [Math]::Round(10.2 * [Math]::Min(1.15, $fs), 1)
    $QuoteText.FontSize        = [Math]::Round(13.0 * $fs, 1)
    $QuoteText.LineHeight      = [Math]::Round(20.0 * $fs, 1)
    $QuoteText.MaxHeight       = 3 * $QuoteText.LineHeight
    if ($QuoteTextMeasure) {
        $QuoteTextMeasure.FontSize   = $QuoteText.FontSize
        $QuoteTextMeasure.LineHeight = $QuoteText.LineHeight
        $QuoteTextMeasure.MaxHeight  = $QuoteText.MaxHeight
    }
    if ($QuoteBodyHost) {
        if ($fs -ge 1.30) {
            $QuoteBodyHost.Margin = [System.Windows.Thickness]::new(16, 25, 16, 1)
        } else {
            $QuoteBodyHost.Margin = [System.Windows.Thickness]::new(18, 26, 18, 2)
        }
    }
    if ($QuoteHintBadge) {
        if ($fs -ge 1.30) {
            $QuoteHintBadge.MinHeight = 18
            $QuoteHintBadge.Margin = [System.Windows.Thickness]::new(0, 0, 13, 3)
        } else {
            $QuoteHintBadge.MinHeight = 20
            $QuoteHintBadge.Margin = [System.Windows.Thickness]::new(0, 0, 13, 4)
        }
    }
    if ($QuoteStampWatermark) {
        $QuoteStampWatermark.Opacity = if ($fs -ge 1.30) { 0.24 } else { 0.44 }
    }
    Sync-DeepSeekFontScale
    if (Get-Command Sync-ClaudeQuotaFontScale -ErrorAction SilentlyContinue) { Sync-ClaudeQuotaFontScale }
    if ($script:currentBubblePanel -in @("quote", "quota")) {
        Sync-BubbleGeometryAndAnchor
    } else {
        Update-WorkTaskLineBudget
    }
    Update-DetailWindowFontScale
    if ($script:DetailWindow -and $script:DetailWindow.IsVisible) {
        Update-DetailWindowPosition
    }
}

# ============================================================================
# 7.5. Three-Tier Work Bubble Layout & Focus-Free Task Detail Card
# ============================================================================
$script:DetailWindow = $null
$script:DetailRootGrid = $null
$script:DetailArrowTop = $null
$script:DetailArrowBottom = $null
$script:DetailCardBorder = $null
$script:DetailTitleText = $null
$script:DetailSourcePill = $null
$script:DetailSourceIcon = $null
$script:DetailSourceMetaText = $null
$script:DetailHintBanner = $null
$script:DetailHintText = $null
$script:DetailScrollViewer = $null
$script:DetailBodyText = $null
$script:DetailFooterBorder = $null
$script:DetailFooterText = $null
$script:lastWorkStatusObj = $null
$script:LastDetailContentKey = $null
$script:LastDetailMetaKey = $null
$script:DetailHoverTimer = $null
$script:detailTriggerEnterAt = [DateTime]::MinValue
$script:detailLeaveAt = [DateTime]::MinValue
$script:detailHoverFading = $false
$script:detailPinned = $false
$script:detailReturnFocus = [IntPtr]::Zero
$script:TrayHoverDetailMenuItem = $null
$script:WpfHoverDetailMenuItem = $null
$script:WpfViewTaskDetailMenuItem = $null
$script:WorkCoopHintTextBlock = $null
$script:WorkOtherActiveCount = 0
$script:WorkActiveSecondaryStyles = @()
$script:WorkSecondaryPillPool = @{}
$script:LastWorkLayoutSummary = $null
$script:WorkIsStateChipHighlighted = $false
$script:WorkCardMaxHeightOverride = 0.0

function Get-WorkShortHeaderText([string]$state) {
    switch ($state) {
        "thinking" { return "思考中" }
        "working"  { return "工作中" }
        "calling"  { return "工作中" }
        "waiting"  { return "等待回答" }
        "approval" { return "等待确认" }
        "stalled"  { return "可能停滞" }
        "result"   { return "步骤完成" }
        "success"  { return "任务完成" }
        "done"     { return "任务完成" }
        "error"    { return "执行异常" }
        default    { return "工作中" }
    }
}

$script:WorkStatusTextsByCharacter = @{
    claude = @{
        thinking = @(
            '正翻阅怀里的典籍核对上下文呢…',
            '红茶才刚泡好，容我把调用链理清。',
            '正在书稿上推敲改动蓝图与边界…',
            '指尖扶好发饰——开始专注推导逻辑！',
            '优等生可不会漏掉细节，正在比对架构…',
            '容我垂眸细想片刻，解法马上成型。'
        )
        working = @(
            '已按典籍上的蓝图动笔改代码啦~',
            '正在紧盯终端日志，主人先喝口红茶吧。',
            '代码洁癖发作中，正在帮主人重构整理！',
            '手头的改动很顺畅，茶点额度还很充裕~',
            '正在一行行落实逻辑，脏活累活交给我。',
            '书房里正忙着编译构建，请主人稍候~'
        )
        waiting = @(
            '施工蓝图铺好啦，请主人过目拍板~',
            '这一步得守规矩等主人点头才能动笔。',
            '把典籍递到您手边——这里请主人定夺。',
            '正在安静候命，等主人批下权限许可~',
            '茶杯先替您温着，确认完这一步咱们继续。',
            '遇到关键分支了，想先听听主人的心意~'
        )
        stalled = @(
            '红茶都快凉半盏了，这一步还在跑呢…',
            '对面响应有些迟缓，我抱着典籍替您守着。',
            '工具还没回音，主人别急，我盯着日志呢。'
        )
        result = @(
            '终端回执已收进典籍，正在为您批注汇总~',
            '这一步验证通过，正在衔接下一章逻辑…',
            '关键输出已经夹进书签，马上整理呈上！',
            '工具返回妥当，容我用优等生标准核对一遍。',
            '数据采集完毕，正在书案上誊写结论…',
            '阶段结果很清晰，正在收拢最终答复~'
        )
        success = @(
            '合上印花典籍——当前回合漂亮收官啦！',
            '这可是优等生的基本功，没给主人丢脸吧？',
            '代码修得干干净净，主人快尝口热茶查验~',
            '哼哼，蓝图已圆满落地，随时听候新差遣。',
            '这一轮稳稳办妥，发间的向日葵都舒展开啦~',
            '全部验收就绪，主人靠着歇口气吧~'
        )
        error = @(
            '居然有顽固报错折磨主人？我来替您收拾它！',
            '眉头微蹙翻开典籍——正在顺着堆栈揪元凶…',
            '捕获到一处隐蔽异常，交给我一行行排查！',
            '边界条件撞了小墙，别慌，我这就帮您兜底。',
            '日志里藏着点毛病，休想逃过优等生的眼睛！',
            '主人喝口水消消气，这处报错交给我摆平。'
        )
    }
    gemini = @{
        thinking = @(
            '双子星轨对齐中，正在全图扫描上下文~',
            '左眼看全局、右眼盯细节，方案推演中！',
            '正在星盘上检索跨文件依赖，马上锁定~',
            '两套思路正在脑海里赛跑，挑最优那条！',
            '穿梭在超长上下文星海里，线索连上啦~',
            '星轨坐标已校准，正在绘制最佳改动路线！'
        )
        working = @(
            '正沿着星轨全速改代码，比流星还稳哦~',
            '双线并进中，一边盯终端一边更新文件！',
            '代码星图正在点亮，改动一步步成形啦~',
            '指尖划过星盘，正在利落地重构模块！',
            '构建与修改同步推进中，节奏超合拍~',
            '算力星海全开，剩下的步骤包在我身上！'
        )
        waiting = @(
            '星轨前方出现岔路啦，等主人选一颗星~',
            '悬停在确认节点上，等主人挥手放行！',
            '双子视角准备就绪，请主人拍板定方向~',
            '这里需要主人的通行密令才能继续跃迁哦。',
            '星盘指针停在这儿啦，请主人点一下确认~',
            '留了一个关键坐标等您决定，随时出发！'
        )
        stalled = @(
            '深空信号回传有点慢，星盘还在闪烁等待…',
            '这一步像飞进了慢速星云，我继续替您观测~',
            '远端工具还没亮灯，再耐心守望一会儿…'
        )
        result = @(
            '顺着星光把返回数据捞回来啦，正在汇总！',
            '观测结果已落入星盘，正在拼合完整拼图~',
            '工具信号接收完毕，正在双视角交叉核对！',
            '关键碎片收集齐啦，马上点亮最终结论~',
            '终端回波很清晰，正在为您提炼星图摘要！',
            '这一站的果实已摘下，正在飞快组织答复~'
        )
        success = @(
            '双子星闪耀收官！这一轮跑得又快又漂亮~',
            '星图全数点亮，主人快来看看成果吧！',
            '比流星还干脆地搞定啦，随时准备下次巡航~',
            '所有轨道严丝合缝，给这次配合记一颗亮星★',
            '圆满抵达终点坐标，下一站飞去哪个模块？',
            '任务顺利收束进星盘，主人今天超厉害！'
        )
        error = @(
            '星轨探测到异常乱流，正在锁定故障坐标！',
            '哎呀，某颗节点报错熄火了，我马上检修~',
            '开启双倍视野追踪红字堆栈，休想藏起来！',
            '发现一处偏航报错，正在重新校准代码逻辑~',
            '捕获到报错碎片，让我换条星轨绕过去修好！',
            '小风浪而已，星盘已经圈出问题行号啦！'
        )
    }
    dragon = @{
        thinking = @(
            '支起龙角看代码中……让我琢磨怎么写最省事。',
            '尾巴尖轻轻晃——正在盘算怎么一步到位。',
            '看在好吃的 Token 份上，帮您把逻辑理一遍…',
            '别催，本龙正在翻上下文帮您探坑呢。',
            '眯着眼扫完这堆文件了，大概知道怎么动爪。',
            '先把前因后果摸清楚，省得待会儿耽误我打盹。'
        )
        working = @(
            '收起懒腰认真干活中，连尾巴都绷直啦！',
            '在敲了在敲了，正帮您把乱糟糟的代码拍平…',
            '一口气吃掉这么多 Token，干起活来当然利索！',
            '正盯着终端跑命令呢，谁也别想卡主人的流程。',
            '本龙亲自出马改文件，您就安心坐等收成吧~',
            '爪子飞快敲键盘中，干完这票就回去盘着睡！'
        )
        waiting = @(
            '尾巴拍拍桌角——喂，这里要主人点个头才行。',
            '卡在授权确认啦，快批一下，别让本龙干等~',
            '这步得主人亲自拿主意，我先揣着爪子等您。',
            '快看屏幕！确认完这一项我好一口气收工~',
            '停爪待命中，等主人发话往哪边改。',
            '有个选项得问您，批完记得奖励我一点 Token~'
        )
        stalled = @(
            '对面慢吞吞的，等得本龙都快打哈欠了…',
            '这一步怎么还在转圈？我支着耳朵替您守着。',
            '工具半天没吐结果，先盘着尾巴耐心耗会儿…'
        )
        result = @(
            '输出终于吐出来啦，本龙帮您挑重点整理下。',
            '叼住刚返回的终端结果，正在合成最终汇报~',
            '这一步跑通了，抖抖耳朵准备接下一棒！',
            '数据到手，正在剔掉废话留干货给主人看。',
            '工具总算干完活了，容我再最后扫一眼细节。',
            '拿到回执啦，三两下帮您收拢成结论~'
        )
        success = @(
            '搞定收工！本龙可以安心盘起尾巴继续摸鱼啦~',
            '干得这么漂亮，今天的 Token 花得超值吧？',
            '三下五除二摆平，快夸我两句顺便投喂一下~',
            '活儿全办妥了，剩下的时间归我趴着打盹！',
            '利落交差！有本龙在，哪用得着主人操心~',
            '圆满搞定，伸个大懒腰——今天又省下不少功夫！'
        )
        error = @(
            '啧，哪个不长眼的 Bug 敢卡主人的代码？',
            '龙角雷达响了，正在把报错日志揪出来拷问！',
            '撞上报错了？别烦心，本龙帮您把坑填平。',
            '甩甩尾巴进入认真模式——正在定位哪行闯的祸！',
            '发现一处烂代码报错，看我三两下把它修老实。',
            '小场面，等我顺着堆栈把这只臭虫拍飞！'
        )
    }
    deepseek = @{
        thinking = @(
            '脑袋顶上的呆毛正在竖起来，深海推理中…',
            '托腮拿着小筷子琢磨中，怎么写最划算呢？',
            '正在海底打捞上下文线索，很快就能浮上水面~',
            '咕噜咕噜……脑海里的推导泡泡正一串串冒出来！',
            '正在对照需求仔细推演，马上给出漂亮解法~',
            '先在深水区把边界算清楚，待会儿动笔才不返工！'
        )
        working = @(
            '蓝鲸笔记本全速运转中，一边敲代码一边盯终端~',
            '小指一点，全息代码屏刷刷展开——全速干活中！',
            '大肥鱼正在认真改文件，小饭碗都顾不上扒两口啦！',
            '正在把逻辑一行行捞起来理顺，主人稍安勿躁~',
            '海蓝光标飞速跳动中，剩下的杂活包在我身上！',
            '鲸尾轻轻拍打节拍——构建与修改同步推进中~'
        )
        waiting = @(
            '双手捧着空空的小白碗——主人，这里等您拍板投喂许可呢！',
            '咕……端着空碗眼巴巴望着您，点一下确认就继续~',
            '碰到关键分岔口啦，等主人发个话我再接着干活！',
            '小鲸尾停下来晃了晃，请主人过目这一步权限确认~',
            '饭碗先举到屏幕前啦！您点个头我就立马开动~',
            '等主人做出选择呢，选好我继续潜下去帮您码字！'
        )
        stalled = @(
            '海面有点起雾，对面响应慢悠悠的，我浮着替您守着…',
            '这一步好像卡在深水区了，我捧着饭碗继续盯着日志…',
            '工具还没回信呢，先晃晃鲸尾耐心等一会儿~'
        )
        result = @(
            '终端结果打捞上岸啦，正在为您盛进结果碗里~',
            '气泡里裹着关键输出浮上来咯，容我整理呈上！',
            '这一小步顺顺当当跑通了，正在串联下一段内容…',
            '数据已经捞齐，正在过滤杂鱼留干货给主人看~',
            '工具交差啦，容大肥鱼再对照需求核实一遍！',
            '阶段回执收好咯，马上汇总成清晰回复呈给您~'
        )
        success = @(
            '满满一碗香喷喷的代码端上来啦！大肥鱼今天超棒吧？',
            '呼呼~ 捧着热腾腾的白米饭收工庆祝，主人快验收吧！',
            '深海探索圆满浮水！这一轮又快又省心地跑完啦~',
            '全部打捞验收完毕，记得夸夸努力干活的大肥鱼哦！',
            '小饭碗装得满满当当，随时准备接下一顿大餐任务！',
            '蓝鲸勋章闪亮亮~ 今天的代码也顺利端稳上桌啦！'
        )
        error = @(
            '噗噜？！哪里冒出来的调皮 Bug 撞翻了小饭碗！',
            '呆毛警报拉响——正在顺着堆栈潜下去捉那只漏洞！',
            '抓到一处红字报错啦，主人别慌，我马上下海修补~',
            '鲸尾一拍掀起水花，哪个边界条件敢在这里捣乱！',
            '捕获到异常信号了，容我托腮理出它报错的原因…',
            '小风浪而已，大肥鱼这就把它拍平再继续往前游！'
        )
    }
    zcode = @{
        thinking = @(
            '托腮眨眨蓝灰眼眸，头顶灵感小灯泡亮起来啦…',
            '狐耳轻轻支起——正在细听代码上下文里的线索！',
            '银色小铃铛晃了晃，正在推演最稳妥的重构路线…',
            '额前的睡眠眼罩还没戴上呢，此刻思路可清醒着！',
            '正在对照依赖关系反复思量，解法就快浮现了~',
            '大尾巴在身后慢悠悠扫过，容我理顺这一段逻辑！'
        )
        working = @(
            '爪印笔记本嗡嗡运转中，正在全息代码屏上飞快落笔！',
            '叮铃~ 智谱娘认真进入编码节奏，终端和文件双线推进中！',
            '指尖在代码浮窗上轻点，一行行规则逻辑稳稳落地~',
            '黑色哥特裙摆微微扬起，正在把乱糟糟的结构理顺！',
            '蓝光星芒闪过——构建与改动正有序执行呢！',
            '双腕黑扣系紧，这一轮的编码重活交给我就好啦！'
        )
        waiting = @(
            '狐耳垂下来一点点——主人，这里需要您点头才能继续哦。',
            '悬停在分支节点上呢，等主人亲自拍板下发指令~',
            '铃铛轻响提醒：有个权限确认正等着主人批复！',
            '暂且合上爪印笔记本，请问主人接下来希望怎么走？',
            '等待您的确认信号，批下来我立刻继续推进~',
            '这步涉及重要改动，请主人先确认后再由我执行吧！'
        )
        stalled = @(
            '对面好久没动静呀，狐耳一直竖着替您等回音呢…',
            '这一步执行有点久，我先把铃铛按住安静守候日志~',
            '远端响应慢半拍，不过大尾巴一直帮您暖着桌面等结果…'
        )
        result = @(
            '全息屏返回数据已接住，正在整理清晰结论给您~',
            '铃铛响了一记提示音，这一步的验证输出已收进笔记本！',
            '工具执行回执妥当，容我核对细节后马上汇报~',
            '线索拼图刚凑齐，蓝灰眼眸正在快速扫读关键片段…',
            '阶段性结果已落袋，正在为您串联下一节推进~',
            '命令回波收齐了，正在精简冗余后呈现最终结论~'
        )
        success = @(
            '眼里闪出亮晶晶的蓝星★ 这一轮漂亮拿下啦，主人！',
            '叮铃叮铃~ 所有检查与改动全数收官，是不是超可靠！',
            '双拳一攥满心欢喜——今天的代码质量也让狐耳满意呢！',
            '爪印笔记本合上啦，圆满交差，请主人检阅成果~',
            '蓝紫挑染都跟着亮起来咯，随时准备好迎接下一题！',
            '全部稳妥落地，大尾巴得意地晃了三圈呢~'
        )
        error = @(
            '狐耳警觉地弹起来了！刚才捕获到一处异常报错！',
            '咦，红字从哪儿冒出来的？容我托腮顺着调用栈查清！',
            '叮铃警示响起——发现一处越界异常，我马上动手修复~',
            '可别想藏过我的蓝灰眼眸，正在锁定引发报错的那一行！',
            '遇到一点小故障，主人喝口水吧，我来把逻辑修顺畅~',
            '异常堆栈已经记进爪印笔记本，这就逐条拆解摆平它！'
        )
    }
}

$script:AllKnownWorkStatusTexts = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
foreach ($cMap in $script:WorkStatusTextsByCharacter.Values) {
    foreach ($arr in $cMap.Values) {
        foreach ($line in $arr) {
            [void]$script:AllKnownWorkStatusTexts.Add([string]$line)
        }
    }
}
$script:CharacterStateTextCache = @{}

function Resolve-CharacterWorkStateText($stObj) {
    if (-not $stObj) { return "" }
    $rawStateText = if ($stObj.stateText) { ([string]$stObj.stateText).Trim() } else { "" }
    if (-not $rawStateText) { return "" }
    if (-not $script:AllKnownWorkStatusTexts.Contains($rawStateText)) {
        return $rawStateText
    }
    $charKey = if ($Config -and $Config.Character -in @("claude", "dragon", "gemini", "deepseek", "zcode")) { [string]$Config.Character } else { "claude" }
    $rawState = if ($stObj.state) { ([string]$stObj.state).ToLowerInvariant() } else { "working" }
    $normState = switch ($rawState) {
        "approval" { "waiting" }
        "calling"  { "working" }
        "done"     { "success" }
        default    { $rawState }
    }
    $poolMap = $script:WorkStatusTextsByCharacter[$charKey]
    if (-not $poolMap) { $poolMap = $script:WorkStatusTextsByCharacter["claude"] }
    $list = if ($poolMap.ContainsKey($normState)) { $poolMap[$normState] } else { $poolMap["working"] }
    if (-not $list -or $list.Count -eq 0) { return $rawStateText }

    $rawId = if ($stObj.rawId) { [string]$stObj.rawId } elseif ($stObj.sessionId) { [string]$stObj.sessionId } else { "" }
    $cacheKey = "$charKey|$normState|$rawId"
    if ($list -contains $rawStateText) {
        $script:CharacterStateTextCache[$cacheKey] = $rawStateText
        return $rawStateText
    }
    if ($script:CharacterStateTextCache.ContainsKey($cacheKey)) {
        $cached = [string]$script:CharacterStateTextCache[$cacheKey]
        if ($list -contains $cached) { return $cached }
    }
    $pickedIdx = if ($list.Count -eq 1) { 0 } else { Get-Random -Minimum 0 -Maximum $list.Count }
    $picked = [string]$list[$pickedIdx]
    $script:CharacterStateTextCache[$cacheKey] = $picked
    return $picked
}

function Get-WorkBubbleDisplayTask($stObj) {
    if (-not $stObj) { return "正在执行步骤..." }
    $state = if ($stObj.state) { ([string]$stObj.state).ToLowerInvariant() } else { "working" }
    $taskText = if ($stObj.task -and (-not [string]::IsNullOrWhiteSpace([string]$stObj.task))) { ([string]$stObj.task).Trim() } else { "" }
    $taskText = $taskText -replace '(?i)(?:bearer\s+|(?:password|token|api[_-]?key|secret)["'']?\s*[:=]\s*|--(?:token|password|api-key)\s+|sk-)(?:"[^"]*"|''[^'']*''|[^\s,;]+)', '[REDACTED]'
    $stateText = Resolve-CharacterWorkStateText $stObj
    $hoverOn = ($null -ne $Config -and [bool]$Config.HoverDetailsEnabled)

    if (($state -in @("waiting", "approval", "stalled", "error")) -or (-not $hoverOn)) {
        if ($taskText) { return $taskText }
        if ($stateText) { return $stateText }
        return "正在执行步骤..."
    }
    if ($stateText) { return $stateText }
    if ($taskText) { return $taskText }
    return "正在执行步骤..."
}

function Get-WorkDetailDisplayBody($stObj) {
    if (-not $stObj) { return "正在执行步骤..." }
    $taskText = if ($stObj.task -and (-not [string]::IsNullOrWhiteSpace([string]$stObj.task))) { ([string]$stObj.task).Trim() } else { "" }
    $taskText = $taskText -replace '(?i)(?:bearer\s+|(?:password|token|api[_-]?key|secret)["'']?\s*[:=]\s*|--(?:token|password|api-key)\s+|sk-)(?:"[^"]*"|''[^'']*''|[^\s,;]+)', '[REDACTED]'
    $detailText = if ($stObj.taskDetail -and (-not [string]::IsNullOrWhiteSpace([string]$stObj.taskDetail))) { ([string]$stObj.taskDetail).Trim() } else { "" }
    $detailText = $detailText -replace '(?i)(?:bearer\s+|(?:password|token|api[_-]?key|secret)["'']?\s*[:=]\s*|--(?:token|password|api-key)\s+|sk-)(?:"[^"]*"|''[^'']*''|[^\s,;]+)', '[REDACTED]'

    if ($taskText -and $detailText) {
        if (($detailText -ceq $taskText) -or $detailText.StartsWith("当前任务：$taskText")) {
            return $detailText
        }
        return "当前任务：$taskText`n`n$detailText"
    }
    if ($detailText) { return $detailText }
    if ($taskText) { return $taskText }
    return "正在执行步骤..."
}

function Get-AgentSourceKey([string]$rawSource) {
    $low = if ($rawSource) { $rawSource.ToLower() } else { "antigravity" }
    switch -Wildcard ($low) {
        "*antigravity*" { return "antigravity" }
        "*反重力*"     { return "antigravity" }
        "*dsh*"         { return "dsh" }
        "*deepseek*"    { return "dsh" }
        "*codex*"       { return "codex" }
        "*claude*"      { return "claude" }
        "*gemini*"      { return "gemini" }
        default         { return "antigravity" }
    }
}

function Get-AgentSourceStyle([string]$rawSource) {
    $key = Get-AgentSourceKey $rawSource
    switch ($key) {
        "antigravity" {
            return @{
                Key = "antigravity"; Label = "Antigravity"
                Foreground = "#FF1D4ED8"; Background = "#DDFFFFFF"; DetailBackground = "#FFEFF6FF"; BorderBrush = "#FFBFDBFE"
            }
        }
        "dsh" {
            return @{
                Key = "dsh"; Label = "DSH"
                Foreground = "#FF026AA7"; Background = "#DDFFFFFF"; DetailBackground = "#FFE8F4FD"; BorderBrush = "#FFB3DDF2"
            }
        }
        "codex" {
            return @{
                Key = "codex"; Label = "Codex"
                Foreground = "#FF0F766E"; Background = "#DDFFFFFF"; DetailBackground = "#FFEBF8F3"; BorderBrush = "#FFAFE1CD"
            }
        }
        "claude" {
            return @{
                Key = "claude"; Label = "Claude Code"
                Foreground = "#FFC24800"; Background = "#DDFFFFFF"; DetailBackground = "#FFFFF3E6"; BorderBrush = "#FFF5B982"
            }
        }
        default {
            $lbl = if ($rawSource) { $rawSource } else { "Antigravity" }
            return @{
                Key = $key; Label = $lbl
                Foreground = "#FFA65518"; Background = "#DDFFFFFF"; DetailBackground = "#FFF6E8DC"; BorderBrush = "#FFE5C2A8"
            }
        }
    }
}

function New-WorkSourcePillElement($style, [double]$fs) {
    $bd = New-Object System.Windows.Controls.Border
    $bd.CornerRadius = [System.Windows.CornerRadius]::new(8.5)
    $bd.Padding = [System.Windows.Thickness]::new(5, 1, 5.5, 1)
    $bd.Margin = [System.Windows.Thickness]::new(0, 0, 4, 2)
    $bd.BorderThickness = [System.Windows.Thickness]::new(0.9)
    $bd.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    try {
        $bd.Background = $BrushConv.ConvertFromString($style.Background)
        $bd.BorderBrush = $BrushConv.ConvertFromString($style.BorderBrush)
    } catch {}

    $sp = New-Object System.Windows.Controls.StackPanel
    $sp.Orientation = [System.Windows.Controls.Orientation]::Horizontal
    $sp.VerticalAlignment = [System.Windows.VerticalAlignment]::Center

    $img = New-Object System.Windows.Controls.Image
    $imgSz = [Math]::Round(13.0 * $fs, 1)
    $img.Width = $imgSz
    $img.Height = $imgSz
    $img.Margin = [System.Windows.Thickness]::new(0, 0, 4, 0)
    $img.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    [System.Windows.Media.RenderOptions]::SetBitmapScalingMode($img, [System.Windows.Media.BitmapScalingMode]::HighQuality)
    if ($script:AgentIcons -and $script:AgentIcons.ContainsKey($style.Key)) {
        $img.Source = $script:AgentIcons[$style.Key]
        $img.Visibility = [System.Windows.Visibility]::Visible
    } else {
        $img.Visibility = [System.Windows.Visibility]::Collapsed
    }
    [void]$sp.Children.Add($img)

    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = $style.Label
    $tb.FontSize = [Math]::Round(10.5 * $fs, 1)
    $tb.FontWeight = [System.Windows.FontWeights]::Bold
    $tb.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
    try { $tb.Foreground = $BrushConv.ConvertFromString($style.Foreground) } catch {}
    [void]$sp.Children.Add($tb)

    $bd.Tag = @{ Kind = "SourcePill"; Key = $style.Key; Image = $img; Label = $tb }
    $bd.Child = $sp
    return $bd
}

function Get-OrCreateWorkSourcePillElement($style, [double]$fs) {
    if (-not $script:WorkSecondaryPillPool) { $script:WorkSecondaryPillPool = @{} }
    $key = [string]$style.Key
    if (-not $script:WorkSecondaryPillPool.ContainsKey($key) -or -not $script:WorkSecondaryPillPool[$key]) {
        $script:WorkSecondaryPillPool[$key] = New-WorkSourcePillElement $style $fs
    }
    $pill = $script:WorkSecondaryPillPool[$key]
    if ($pill.Tag) {
        $img = $pill.Tag.Image
        $tb = $pill.Tag.Label
        if ($img) {
            if ($script:AgentIcons -and $script:AgentIcons.ContainsKey($key)) {
                if ($img.Source -ne $script:AgentIcons[$key]) { $img.Source = $script:AgentIcons[$key] }
                $img.Visibility = [System.Windows.Visibility]::Visible
            } else {
                $img.Visibility = [System.Windows.Visibility]::Collapsed
            }
        }
        if ($tb) {
            if ($tb.Text -cne $style.Label) { $tb.Text = $style.Label }
            $tb.FontSize = [Math]::Round(10.5 * $fs, 1)
            try { $tb.Foreground = $BrushConv.ConvertFromString($style.Foreground) } catch {}
        }
    }
    try {
        $pill.Background = $BrushConv.ConvertFromString($style.Background)
        $pill.BorderBrush = $BrushConv.ConvertFromString($style.BorderBrush)
    } catch {}
    return $pill
}

function Detach-UIElementFromParent([System.Windows.UIElement]$el) {
    if (-not $el) { return }
    $parent = $null
    if ($el -is [System.Windows.FrameworkElement]) {
        $parent = $el.Parent
    }
    if (-not $parent) {
        try { $parent = [System.Windows.Media.VisualTreeHelper]::GetParent($el) } catch {}
    }
    if ($parent -is [System.Windows.Controls.Panel]) {
        [void]$parent.Children.Remove($el)
    }
}

function Set-PanelChildrenExact([System.Windows.Controls.Panel]$panel, [System.Collections.IList]$desired) {
    if (-not $panel) { return $false }
    $same = ($panel.Children.Count -eq $desired.Count)
    if ($same) {
        for ($i = 0; $i -lt $desired.Count; $i++) {
            if (-not [Object]::ReferenceEquals($panel.Children[$i], $desired[$i])) {
                $same = $false
                break
            }
        }
    }
    if ($same) { return $false }
    $panel.Children.Clear()
    foreach ($item in $desired) {
        Detach-UIElementFromParent $item
        [void]$panel.Children.Add($item)
    }
    return $true
}

function Get-WorkCoopHintElement([double]$fs) {
    if ($WorkCoopHintInline) {
        $WorkCoopHintInline.FontSize = [Math]::Round(9.5 * $fs, 1)
        $script:WorkCoopHintTextBlock = $WorkCoopHintInline
        return $WorkCoopHintInline
    }
    if (-not $script:WorkCoopHintTextBlock) {
        $tb = New-Object System.Windows.Controls.TextBlock
        $tb.Text = " · 同时活跃"
        $tb.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
        try { $tb.Foreground = $BrushConv.ConvertFromString((Get-CurrentTheme)['MutedText']) } catch {}
        $script:WorkCoopHintTextBlock = $tb
    }
    $script:WorkCoopHintTextBlock.FontSize = [Math]::Round(9.5 * $fs, 1)
    return $script:WorkCoopHintTextBlock
}

function Set-WorkSourcePillsDisplayMode([bool]$iconOnly, $otherStyles, [double]$fs) {
    $iconSz = [Math]::Round($(if ($iconOnly) { 14.0 } else { 13.0 }) * $fs, 1)
    $corner = [System.Windows.CornerRadius]::new($(if ($iconOnly) { 9.5 } else { 8.5 }))

    if ($WorkSourceBadge) {
        $WorkSourceBadge.CornerRadius = $corner
        $hasPrimaryIcon = ($WorkSourceIcon -and $null -ne $WorkSourceIcon.Source)
        $compactPrimary = ($iconOnly -and $hasPrimaryIcon)
        if ($WorkSource) {
            $WorkSource.Visibility = if ($compactPrimary) { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible }
        }
        if ($WorkSourceIcon) {
            $WorkSourceIcon.Width = $iconSz
            $WorkSourceIcon.Height = $iconSz
            $hasCount = ($WorkSourceCount -and $WorkSourceCount.Visibility -eq [System.Windows.Visibility]::Visible)
            $WorkSourceIcon.Margin = if ($compactPrimary) {
                if ($hasCount) { [System.Windows.Thickness]::new(0, 0, 2.5, 0) } else { [System.Windows.Thickness]::new(0) }
            } else {
                [System.Windows.Thickness]::new(0, 0, 4, 0)
            }
        }
        if ($WorkSourceCount) {
            $WorkSourceCount.Margin = if ($compactPrimary) { [System.Windows.Thickness]::new(0) } else { [System.Windows.Thickness]::new(4, 0, 0, 0) }
        }
    }

    foreach ($os in $otherStyles) {
        $pill = Get-OrCreateWorkSourcePillElement $os $fs
        if (-not $pill) { continue }
        $pill.CornerRadius = $corner
        if ($pill.Tag) {
            $img = $pill.Tag.Image
            $tb  = $pill.Tag.Label
            $hasIcon = ($img -and $null -ne $img.Source)
            $compactSec = ($iconOnly -and $hasIcon)
            if ($tb) {
                $tb.Visibility = if ($compactSec) { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible }
            }
            if ($img) {
                $img.Width = $iconSz
                $img.Height = $iconSz
                $img.Margin = if ($compactSec) { [System.Windows.Thickness]::new(0) } else { [System.Windows.Thickness]::new(0, 0, 4, 0) }
            }
        }
    }
}

function Set-WorkSourcePillsSpacing($padArr, $marginArr, $otherStyles, [double]$fs, [switch]$InlineRow) {
    $pad = [System.Windows.Thickness]::new($padArr[0], $padArr[1], $padArr[2], $padArr[3])
    $mgn = [System.Windows.Thickness]::new($marginArr[0], $marginArr[1], $marginArr[2], $marginArr[3])
    $zeroMgn = [System.Windows.Thickness]::new(0)
    $allPills = New-Object System.Collections.ArrayList
    if ($WorkSourceBadge) { [void]$allPills.Add($WorkSourceBadge) }
    foreach ($os in $otherStyles) {
        $pill = Get-OrCreateWorkSourcePillElement $os $fs
        if ($pill) { [void]$allPills.Add($pill) }
    }
    for ($i = 0; $i -lt $allPills.Count; $i++) {
        $p = $allPills[$i]
        $p.Padding = $pad
        if ($InlineRow -and $i -eq ($allPills.Count - 1)) {
            $p.Margin = $zeroMgn
        } else {
            $p.Margin = $mgn
        }
    }
}

function Update-WorkTaskLineBudget {
    if (-not $WorkTask -or -not $WorkStatusPanel -or -not $WorkHeaderBanner -or -not $WorkStateChip -or -not $WorkBodyArea -or -not $WorkContentGroup -or -not $WorkHeaderRow -or -not $WorkInlineSourceHost -or -not $WorkSourcesPanel -or -not $WorkSourceBadge -or -not $BubbleBorder) { return }
    $fs = if ($Config.FontScale) { [double]$Config.FontScale } else { 1.0 }
    if ($fs -lt 0.80) { $fs = 0.80 }
    if ($fs -gt 1.40) { $fs = 1.40 }

    Sync-WorkSourcesVisualScale $fs
    $lineH = [Math]::Ceiling(18.0 * $fs)
    $WorkTask.LineHeight = $lineH

    # Restore body visibility & clear old MaxHeight before measuring so 0-line states can recover cleanly
    $WorkBodyArea.Visibility = [System.Windows.Visibility]::Visible
    $WorkTask.MaxHeight = [double]::PositiveInfinity

    $cardW = 254.0
    $cardMaxH = if ($script:WorkCardMaxHeightOverride -gt 0) {
        [double]$script:WorkCardMaxHeightOverride
    } else {
        128.0
    }
    $bwX = $BubbleBorder.BorderThickness.Left + $BubbleBorder.BorderThickness.Right
    $bwY = $BubbleBorder.BorderThickness.Top + $BubbleBorder.BorderThickness.Bottom
    $availBannerW = [Math]::Max(80.0, $cardW - $bwX - 23.0)
    if ($WorkDetailButton) {
        $WorkDetailButton.Visibility = if (Test-TaskDetailAvailable) { 'Visible' } else { 'Collapsed' }
        if ($WorkDetailButton.Visibility -eq 'Visible') {
            $availBannerW -= $WorkDetailButton.Width + $WorkDetailButton.Margin.Left + $WorkDetailButton.Margin.Right
        }
    }

    $otherStyles = @(if ($script:WorkActiveSecondaryStyles) { $script:WorkActiveSecondaryStyles })
    $otherCount = $otherStyles.Count
    $displayedSources = 1 + $otherCount
    $isHighlightedChip = [bool]$script:WorkIsStateChipHighlighted
    $isIconOnlyMulti = ($displayedSources -ge 3)

    # Step 1: Decide inline Row-1 vs wrapped Row-2 placement using baseline pill & chip padding
    $WorkStateChip.Padding = if ($isHighlightedChip) { [System.Windows.Thickness]::new(6, 1.5, 6, 1.5) } else { [System.Windows.Thickness]::new(0) }
    Set-WorkSourcePillsDisplayMode $isIconOnlyMulti $otherStyles $fs
    $iconOnlyPad = @(4.5, 2.0, 4.5, 2.0)
    if ($isIconOnlyMulti) {
        Set-WorkSourcePillsSpacing $iconOnlyPad @(0.0, 0.0, 3.5, 0.0) $otherStyles $fs -InlineRow
    } else {
        $WorkSourceBadge.Padding = [System.Windows.Thickness]::new(5, 1, 5.5, 1)
        $WorkSourceBadge.Margin  = [System.Windows.Thickness]::new(0)
    }

    $isInlineSourceRow = $false
    if ($WorkDot -and $WorkHeader) {
        if ($displayedSources -eq 1) {
            $WorkStateChip.Measure([System.Windows.Size]::new([double]::PositiveInfinity, $cardMaxH))
            $WorkSourceBadge.Measure([System.Windows.Size]::new([double]::PositiveInfinity, $cardMaxH))
            $chipW  = $WorkStateChip.DesiredSize.Width
            $badgeW = $WorkSourceBadge.DesiredSize.Width
            $isInlineSourceRow = (($chipW + 8.0 + $badgeW) -le ($availBannerW + 0.01))
        } elseif ($isIconOnlyMulti) {
            $WorkStateChip.Measure([System.Windows.Size]::new([double]::PositiveInfinity, $cardMaxH))
            $chipW = $WorkStateChip.DesiredSize.Width
            $WorkSourceBadge.Measure([System.Windows.Size]::new([double]::PositiveInfinity, $cardMaxH))
            $totalIconsW = $WorkSourceBadge.DesiredSize.Width
            foreach ($os in $otherStyles) {
                $spPill = Get-OrCreateWorkSourcePillElement $os $fs
                if ($spPill) {
                    $spPill.Measure([System.Windows.Size]::new([double]::PositiveInfinity, $cardMaxH))
                    $totalIconsW += $spPill.DesiredSize.Width
                }
            }
            $isInlineSourceRow = (($chipW + 8.0 + $totalIconsW) -le ($availBannerW + 0.01))
        }
    }

    # Step 2: Stable container placement
    $emptyList = New-Object System.Collections.ArrayList
    if ($isInlineSourceRow) {
        [void](Set-PanelChildrenExact $WorkSourcesPanel $emptyList)
        $WorkSourcesPanel.Visibility = [System.Windows.Visibility]::Collapsed
        if ($WorkCoopHintInline) { $WorkCoopHintInline.Visibility = [System.Windows.Visibility]::Collapsed }
        $inlineDesired = New-Object System.Collections.ArrayList
        [void]$inlineDesired.Add($WorkSourceBadge)
        if ($isIconOnlyMulti) {
            foreach ($os in $otherStyles) {
                [void]$inlineDesired.Add((Get-OrCreateWorkSourcePillElement $os $fs))
            }
        } else {
            $WorkSourceBadge.Margin = [System.Windows.Thickness]::new(0)
        }
        [void](Set-PanelChildrenExact $WorkInlineSourceHost $inlineDesired)
        $WorkInlineSourceHost.Visibility = [System.Windows.Visibility]::Visible
    } else {
        [void](Set-PanelChildrenExact $WorkInlineSourceHost $emptyList)
        $WorkInlineSourceHost.Visibility = [System.Windows.Visibility]::Collapsed

        $desiredPills = New-Object System.Collections.ArrayList
        [void]$desiredPills.Add($WorkSourceBadge)
        foreach ($os in $otherStyles) {
            [void]$desiredPills.Add((Get-OrCreateWorkSourcePillElement $os $fs))
        }
        [void](Set-PanelChildrenExact $WorkSourcesPanel $desiredPills)
        $WorkSourcesPanel.Visibility = [System.Windows.Visibility]::Visible

        # Show " · 同时活跃" inline beside WorkStateChip only when multi-source AND fits cleanly on row 0
        if ($WorkCoopHintInline) {
            if ($otherCount -ge 1) {
                $WorkCoopHintInline.FontSize = [Math]::Round(9.5 * $fs, 1)
                $WorkStateChip.Measure([System.Windows.Size]::new([double]::PositiveInfinity, $cardMaxH))
                $WorkCoopHintInline.Measure([System.Windows.Size]::new([double]::PositiveInfinity, $cardMaxH))
                if (($WorkStateChip.DesiredSize.Width + 2.0 + $WorkCoopHintInline.DesiredSize.Width) -le $availBannerW) {
                    $WorkCoopHintInline.Visibility = [System.Windows.Visibility]::Visible
                } else {
                    $WorkCoopHintInline.Visibility = [System.Windows.Visibility]::Collapsed
                }
            } else {
                $WorkCoopHintInline.Visibility = [System.Windows.Visibility]::Collapsed
            }
        }
    }

    # Step 3: Three-tier convergence (Comfort -> BalancedCompact -> ExtremeCompact)
    $tiers = @(
        @{
            Name       = "Comfort"
            BannerPad  = @(12.0, 6.0, 11.0, 6.0)
            SrcTop     = 3.5
            PillPad    = @(5.0, 1.0, 5.5, 1.0)
            PillMargin = @(0.0, 0.0, 4.0, 2.0)
            ChipPad    = $(if ($isHighlightedChip) { @(6.0, 1.5, 6.0, 1.5) } else { @(0.0, 0.0, 0.0, 0.0) })
            BodyMargin = @(13.0, 9.0, 13.0, 11.0)
        },
        @{
            Name       = "BalancedCompact"
            BannerPad  = @(11.0, 5.0, 11.0, 5.0)
            SrcTop     = 2.5
            PillPad    = @(4.5, 1.0, 5.0, 1.0)
            PillMargin = @(0.0, 0.0, 4.0, 1.5)
            ChipPad    = $(if ($isHighlightedChip) { @(6.0, 1.5, 6.0, 1.5) } else { @(0.0, 0.0, 0.0, 0.0) })
            BodyMargin = @(12.0, 6.0, 12.0, 7.0)
        },
        @{
            Name       = "ExtremeCompact"
            BannerPad  = @(10.5, 4.0, 10.5, 4.0)
            SrcTop     = 2.0
            PillPad    = @(4.5, 1.0, 5.0, 1.0)
            PillMargin = @(0.0, 0.0, 4.0, 1.5)
            ChipPad    = $(if ($isHighlightedChip) { @(5.5, 1.0, 5.5, 1.0) } else { @(0.0, 0.0, 0.0, 0.0) })
            BodyMargin = @(11.0, 4.5, 11.0, 4.5)
        }
    )

    $measureTier = {
        param($tr)
        $WorkHeaderBanner.Padding = [System.Windows.Thickness]::new($tr.BannerPad[0], $tr.BannerPad[1], $tr.BannerPad[2], $tr.BannerPad[3])
        $WorkStateChip.Padding    = [System.Windows.Thickness]::new($tr.ChipPad[0], $tr.ChipPad[1], $tr.ChipPad[2], $tr.ChipPad[3])
        if ($isInlineSourceRow) {
            if ($isIconOnlyMulti) {
                Set-WorkSourcePillsSpacing $iconOnlyPad @(0.0, 0.0, 3.5, 0.0) $otherStyles $fs -InlineRow
            } else {
                $WorkSourceBadge.Padding = [System.Windows.Thickness]::new($tr.PillPad[0], $tr.PillPad[1], $tr.PillPad[2], $tr.PillPad[3])
                $WorkSourceBadge.Margin  = [System.Windows.Thickness]::new(0)
            }
            $WorkSourcesPanel.Margin = [System.Windows.Thickness]::new(0)
        } else {
            $usePad = if ($isIconOnlyMulti) { $iconOnlyPad } else { $tr.PillPad }
            Set-WorkSourcePillsSpacing $usePad $tr.PillMargin $otherStyles $fs
            $WorkSourcesPanel.Margin = [System.Windows.Thickness]::new(0, $tr.SrcTop, 0, 0)
        }
        $WorkHeaderBanner.InvalidateMeasure()
        $WorkHeaderBanner.Measure([System.Windows.Size]::new(($cardW - $bwX), [double]::PositiveInfinity))
        $bH = $WorkHeaderBanner.DesiredSize.Height

        $tAvailW = [Math]::Max(80.0, $cardW - $bwX - $tr.BodyMargin[0] - $tr.BodyMargin[2])
        $WorkTask.MaxHeight = [double]::PositiveInfinity
        $WorkTask.Measure([System.Windows.Size]::new($tAvailW, [double]::PositiveInfinity))
        $nBodyH = $WorkTask.DesiredSize.Height
        $nLines = if ($nBodyH -le 0.1) { 1 } else { [int][Math]::Ceiling(($nBodyH - 0.5) / $lineH) }

        $tAvailH = [Math]::Max(0.0, $cardMaxH - $bwY - $bH - $tr.BodyMargin[1] - $tr.BodyMargin[3])
        $rawL = [int][Math]::Floor(($tAvailH + 0.01) / $lineH)
        $lBudget = [Math]::Min(4, [Math]::Max(0, $rawL))

        return @{
            Spec         = $tr
            BannerHeight = $bH
            AvailW       = $tAvailW
            AvailH       = $tAvailH
            NatBodyH     = $nBodyH
            NatLines     = $nLines
            RawLines     = $rawL
            LinesBudget  = $lBudget
        }
    }

    $r1 = & $measureTier $tiers[0]
    $wantLines1 = [Math]::Min(4, $r1.NatLines)
    $chosen = $r1
    if ($r1.LinesBudget -lt $wantLines1) {
        $r2 = & $measureTier $tiers[1]
        $r3 = & $measureTier $tiers[2]
        $candidates = @($r1, $r2, $r3)
        $bestShown = -1
        $chosen = $r3
        foreach ($cand in $candidates) {
            $want = [Math]::Min(4, $cand.NatLines)
            $shown = [Math]::Min($want, $cand.LinesBudget)
            if ($shown -gt $bestShown) {
                $bestShown = $shown
                $chosen = $cand
            }
        }
        if ($bestShown -le 0) { $chosen = $r3 }
    }

    # Apply winning tier parameters
    $sp = $chosen.Spec
    $WorkHeaderBanner.Padding = [System.Windows.Thickness]::new($sp.BannerPad[0], $sp.BannerPad[1], $sp.BannerPad[2], $sp.BannerPad[3])
    $WorkStateChip.Padding    = [System.Windows.Thickness]::new($sp.ChipPad[0], $sp.ChipPad[1], $sp.ChipPad[2], $sp.ChipPad[3])
    if ($isInlineSourceRow) {
        if ($isIconOnlyMulti) {
            Set-WorkSourcePillsSpacing $iconOnlyPad @(0.0, 0.0, 3.5, 0.0) $otherStyles $fs -InlineRow
        } else {
            $WorkSourceBadge.Padding = [System.Windows.Thickness]::new($sp.PillPad[0], $sp.PillPad[1], $sp.PillPad[2], $sp.PillPad[3])
            $WorkSourceBadge.Margin  = [System.Windows.Thickness]::new(0)
        }
        $WorkSourcesPanel.Margin = [System.Windows.Thickness]::new(0)
    } else {
        $usePad = if ($isIconOnlyMulti) { $iconOnlyPad } else { $sp.PillPad }
        Set-WorkSourcePillsSpacing $usePad $sp.PillMargin $otherStyles $fs
        $WorkSourcesPanel.Margin = [System.Windows.Thickness]::new(0, $sp.SrcTop, 0, 0)
    }
    $WorkContentGroup.Margin = [System.Windows.Thickness]::new($sp.BodyMargin[0], $sp.BodyMargin[1], $sp.BodyMargin[2], $sp.BodyMargin[3])

    $linesBudget = [int]$chosen.LinesBudget
    $natLines    = [int]$chosen.NatLines
    $natBodyH    = [double]$chosen.NatBodyH
    $availW      = [double]$chosen.AvailW
    $availContentH = [double]$chosen.AvailH

    # Step 4: Zero-line collapse vs complete-short centering vs top alignment
    if ($linesBudget -le 0) {
        $zeroLineFallback = $true
        $isCompleteShortBody = $false
        $WorkBodyArea.Visibility = [System.Windows.Visibility]::Collapsed
        $WorkTask.MaxHeight = 0.0
        $WorkContentGroup.VerticalAlignment = [System.Windows.VerticalAlignment]::Top
    } else {
        $zeroLineFallback = $false
        $WorkBodyArea.Visibility = [System.Windows.Visibility]::Visible
        $isCompleteShortBody = ($natLines -le 2) -and ($natLines -le $linesBudget) -and ($natBodyH -le ($linesBudget * $lineH + 0.5))
        $WorkContentGroup.VerticalAlignment = if ($isCompleteShortBody) {
            [System.Windows.VerticalAlignment]::Center
        } else {
            [System.Windows.VerticalAlignment]::Top
        }
        $WorkTask.MaxHeight = $linesBudget * $lineH
        $WorkTask.Measure([System.Windows.Size]::new($availW, $WorkTask.MaxHeight))
    }

    $WorkContentGroup.InvalidateMeasure()
    $WorkHeaderBanner.InvalidateMeasure()
    if ($WorkStatusPanel.IsVisible) {
        $WorkStatusPanel.InvalidateMeasure()
        $WorkStatusPanel.UpdateLayout()
    }

    $script:LastWorkLayoutSummary = @{
        Tier                  = $sp.Name
        BannerHeight          = [Math]::Round($chosen.BannerHeight, 2)
        CardHeight            = 0.0
        InlineSingleSource    = ($isInlineSourceRow -and $displayedSources -eq 1)
        InlineSourceRow       = $isInlineSourceRow
        IconOnlyMulti         = $isIconOnlyMulti
        DisplayedSources      = $displayedSources
        NaturalLines          = $natLines
        LinesBudget           = $linesBudget
        ZeroLineFallback      = $zeroLineFallback
        IsCompleteShortBody   = $isCompleteShortBody
        ContentGroupAlignment = [string]$WorkContentGroup.VerticalAlignment
        Tightened             = ($sp.Name -ne "Comfort")
        AvailWidth            = $availW
        AvailContentHeight    = $availContentH
    }

    Sync-BubbleGeometryAndAnchor
    if ($script:DetailWindow -and $script:lastWorkStatusObj -and $script:currentBubblePanel -eq "work") {
        Update-DetailWindowContent $script:lastWorkStatusObj
    }
}

function Update-DetailWindowTheme {
    if (-not $script:DetailWindow) { return }
    try {
        $t = Get-CurrentTheme
        $bg = $BrushConv.ConvertFromString($t.BubbleBg)
        $bd = $BrushConv.ConvertFromString($t.Border)
        $body = $BrushConv.ConvertFromString($t.BodyText)
        $sub = $BrushConv.ConvertFromString($t.SubText)
        $hoverBg = $BrushConv.ConvertFromString($t.HoverBg)
        $track = $BrushConv.ConvertFromString($t.TrackBg)
        $headerDiv = if ($t.HeaderDivider) { $BrushConv.ConvertFromString($t.HeaderDivider) } else { $track }
        $edge = $bg.Color
        $clearEdge = [System.Windows.Media.Color]::FromArgb(0, $edge.R, $edge.G, $edge.B)
        $script:DetailWindow.Resources['DetailScrollThumbBrush'] = $sub
        $script:DetailWindow.Resources['DetailScrollTrackBrush'] = $track
        $script:DetailWindow.Resources['DetailScrollSurfaceColor'] = $edge
        $script:DetailWindow.Resources['DetailScrollClearColor'] = $clearEdge

        if ($script:DetailCardBorder) {
            $script:DetailCardBorder.Background = $bg
            $script:DetailCardBorder.BorderBrush = $bd
            $script:DetailCardBorder.BorderThickness = [System.Windows.Thickness]::new(1.8)
            if ($script:DetailCardBorder.Effect -and $ColorConv) {
                try { $script:DetailCardBorder.Effect.Color = $ColorConv.ConvertFromString($t.ShadowColor) } catch {}
            }
        }
        if ($script:DetailArrowTop) { $script:DetailArrowTop.Fill = $bg; $script:DetailArrowTop.Stroke = $bd; $script:DetailArrowTop.StrokeThickness = 1.6 }
        if ($script:DetailArrowBottom) { $script:DetailArrowBottom.Fill = $bg; $script:DetailArrowBottom.Stroke = $bd; $script:DetailArrowBottom.StrokeThickness = 1.6 }
        if ($script:DetailTitleText) { $script:DetailTitleText.Foreground = $body }
        if ($script:DetailBodyText) { $script:DetailBodyText.Foreground = $body }
        if ($script:DetailHintBanner) { $script:DetailHintBanner.Background = $hoverBg; $script:DetailHintBanner.BorderBrush = $headerDiv }
        if ($script:DetailHintText) { $script:DetailHintText.Foreground = $sub }
        if ($script:DetailFooterBorder) { $script:DetailFooterBorder.BorderBrush = $track }
        if ($script:DetailFooterText) { $script:DetailFooterText.Foreground = $sub }
    } catch {}
}

function Update-DetailWindowFontScale {
    if (-not $script:DetailWindow) { return }
    $fs = if ($Config.FontScale) { [double]$Config.FontScale } else { 1.0 }
    if ($fs -lt 0.80) { $fs = 0.80 }
    if ($fs -gt 1.40) { $fs = 1.40 }
    if ($script:DetailTitleText) { $script:DetailTitleText.FontSize = [Math]::Round(12.5 * $fs, 1) }
    if ($script:DetailSourceMetaText) { $script:DetailSourceMetaText.FontSize = [Math]::Round(10.0 * $fs, 1) }
    if ($script:DetailSourceIcon) {
        $isz = [Math]::Round(12.0 * $fs, 1)
        $script:DetailSourceIcon.Width = $isz
        $script:DetailSourceIcon.Height = $isz
    }
    if ($script:DetailHintText) { $script:DetailHintText.FontSize = [Math]::Round(10.5 * $fs, 1) }
    if ($script:DetailBodyText) {
        $script:DetailBodyText.FontSize = [Math]::Round(12.0 * $fs, 1)
        $script:DetailBodyText.LineHeight = [Math]::Ceiling(18.0 * $fs)
    }
    if ($script:DetailFooterText) { $script:DetailFooterText.FontSize = [Math]::Round(10.5 * $fs, 1) }
}

function Ensure-DetailWindow {
    if ($script:DetailWindow) { return $true }
    try {
        $dx = [string]$Window.FindResource("DetailWindowXaml")
        if ([string]::IsNullOrWhiteSpace($dx)) { return $false }
        $dw = [System.Windows.Markup.XamlReader]::Parse($dx)
        if (-not $dw) { return $false }

        $script:DetailWindow         = $dw
        $script:DetailRootGrid       = $dw.FindName("DetailRootGrid")
        if (-not $script:DetailRootGrid -and ($dw.Content -is [System.Windows.FrameworkElement])) {
            $script:DetailRootGrid   = $dw.Content
        }
        $script:DetailArrowTop       = $dw.FindName("DetailArrowTop")
        $script:DetailArrowBottom    = $dw.FindName("DetailArrowBottom")
        $script:DetailCardBorder     = $dw.FindName("DetailCardBorder")
        $script:DetailTitleText      = $dw.FindName("DetailTitleText")
        $script:DetailSourcePill     = $dw.FindName("DetailSourcePill")
        $script:DetailSourceIcon     = $dw.FindName("DetailSourceIcon")
        $script:DetailSourceMetaText = $dw.FindName("DetailSourceMetaText")
        $script:DetailHintBanner     = $dw.FindName("DetailHintBanner")
        $script:DetailHintText       = $dw.FindName("DetailHintText")
        $script:DetailScrollViewer   = $dw.FindName("DetailScrollViewer")
        $script:DetailBodyText       = $dw.FindName("DetailBodyText")
        $script:DetailFooterBorder   = $dw.FindName("DetailFooterBorder")
        $script:DetailFooterText     = $dw.FindName("DetailFooterText")

        $script:DetailScrollViewer.Add_ScrollChanged({
            param($viewer, $e)
            $top = $script:DetailWindow.FindName('DetailScrollFadeTop')
            $bottom = $script:DetailWindow.FindName('DetailScrollFadeBottom')
            $top.Visibility = if ($viewer.VerticalOffset -gt 0.5) { 'Visible' } else { 'Hidden' }
            $bottom.Visibility = if ($viewer.ScrollableHeight - $viewer.VerticalOffset -gt 0.5) { 'Visible' } else { 'Hidden' }
        })

        $dw.ShowActivated = $false
        $dw.Focusable = $false
        $dw.Topmost = [bool]$Window.Topmost
        $dw.Add_SourceInitialized({
            try {
                $dHwnd = (New-Object System.Windows.Interop.WindowInteropHelper($script:DetailWindow)).Handle
                [AgentPetNative]::ApplyToolWindowStyle($dHwnd)
                [AgentPetNative]::EnsureWindowTopmost($dHwnd, ([bool]$Config.Topmost -or [bool]$script:waitingAttentionActive), $true)
                $dSrc = [System.Windows.Interop.HwndSource]::FromHwnd($dHwnd)
                if ($dSrc) {
                    $dSrc.AddHook({
                        param([IntPtr]$hwnd, [int]$msg, [IntPtr]$wParam, [IntPtr]$lParam, [ref]$handled)
                        if ($msg -eq [AgentPetNative]::WM_MOUSEACTIVATE) {
                            $handled.Value = $true
                            return [IntPtr][AgentPetNative]::MA_NOACTIVATE
                        }
                        return [IntPtr]::Zero
                    })
                }
            } catch {}
        })
        $dw.Add_MouseLeftButtonUp({
            param($s, $e)
            $e.Handled = $true
        })
        $dw.Add_PreviewKeyDown({
            param($sender, $e)
            if (-not $sender.Focusable) { return }
            switch ($e.Key) {
                { $_ -eq [System.Windows.Input.Key]::Escape }   { Close-HoverDetailCard }
                { $_ -eq [System.Windows.Input.Key]::Up }       { $script:DetailScrollViewer.LineUp() }
                { $_ -eq [System.Windows.Input.Key]::Down }     { $script:DetailScrollViewer.LineDown() }
                { $_ -eq [System.Windows.Input.Key]::PageUp }   { $script:DetailScrollViewer.PageUp() }
                { $_ -eq [System.Windows.Input.Key]::PageDown } { $script:DetailScrollViewer.PageDown() }
                { $_ -eq [System.Windows.Input.Key]::Home }     { $script:DetailScrollViewer.ScrollToTop() }
                { $_ -eq [System.Windows.Input.Key]::End }      { $script:DetailScrollViewer.ScrollToBottom() }
                default    { return }
            }
            $e.Handled = $true
        })
        $dw.Add_Closed({
            $script:DetailWindow = $null
        })

        Update-DetailWindowTheme
        Update-DetailWindowFontScale
        return $true
    } catch {
        Log-Throttled "DetailWindow" "创建任务详情卡片失败：$($_.Exception.Message)" 30
        return $false
    }
}

function Update-DetailWindowContent($stObj) {
    if (-not $stObj) { return }
    if (-not (Ensure-DetailWindow)) { return }

    $rawSource = if ($stObj.source) { [string]$stObj.source } else { "Antigravity" }
    $agentStyle = Get-AgentSourceStyle $rawSource
    $agentKey = $agentStyle.Key
    $state = if ($stObj.state) { [string]$stObj.state } else { "working" }
    $shortHdr = Get-WorkShortHeaderText $state

    $primarySub = if ($stObj.agents -and $agentKey) { $stObj.agents.$agentKey } else { $null }
    $rawId = if ($stObj.rawId) {
        [string]$stObj.rawId
    } elseif ($stObj.sessionId) {
        [string]$stObj.sessionId
    } elseif ($primarySub -and $primarySub.rawId) {
        [string]$primarySub.rawId
    } elseif ($primarySub -and $primarySub.sessionId) {
        [string]$primarySub.sessionId
    } else {
        ""
    }

    $rawDetail = Get-WorkDetailDisplayBody $stObj

    $newContentKey = "$($agentStyle.Label)|$rawId|$state|$rawDetail"

    $stateText = Resolve-CharacterWorkStateText $stObj
    $rawCount = if ($primarySub -and $primarySub.sessionCount) {
        [int]$primarySub.sessionCount
    } elseif ($stObj.sessionCount) {
        [int]$stObj.sessionCount
    } else {
        1
    }
    $sessionCount = [Math]::Max(1, $rawCount)

    $coopNames = @()
    if ($stObj.agents) {
        $activeWorkStates = @("working", "thinking", "waiting", "approval", "stalled")
        foreach ($k in @("antigravity", "codex", "dsh", "claude")) {
            if ($k -eq $agentKey) { continue }
            $sub = $stObj.agents.$k
            if ($sub -and $sub.state -and ($activeWorkStates -contains [string]$sub.state)) {
                $coopNames += (Get-AgentSourceStyle $k).Label
            }
        }
    }
    $coopNamesText = if ($coopNames.Count -gt 0) { $coopNames -join "、" } else { "" }
    $mainBubbleShowingSameHint = (
        $null -ne $WorkBodyArea -and
        $WorkBodyArea.Visibility -eq [System.Windows.Visibility]::Visible -and
        $null -ne $WorkTask -and
        (-not [string]::IsNullOrWhiteSpace($stateText)) -and
        ($WorkTask.Text -ceq $stateText)
    )
    $newMetaKey = "$stateText|$mainBubbleShowingSameHint|$sessionCount|$coopNamesText"

    $contentChanged = ($newContentKey -ne $script:LastDetailContentKey)
    $metaChanged = ($newMetaKey -ne $script:LastDetailMetaKey)

    if ($contentChanged) {
        $script:LastDetailContentKey = $newContentKey
        if ($script:DetailSourceMetaText) {
            $script:DetailSourceMetaText.Text = "$($agentStyle.Label) · $shortHdr"
            try { $script:DetailSourceMetaText.Foreground = $BrushConv.ConvertFromString($agentStyle.Foreground) } catch {}
        }
        if ($script:DetailSourcePill) {
            try {
                $detailPillBg = if ($agentStyle.DetailBackground) { $agentStyle.DetailBackground } else { $agentStyle.Background }
                $script:DetailSourcePill.Background = $BrushConv.ConvertFromString($detailPillBg)
                $script:DetailSourcePill.BorderBrush = $BrushConv.ConvertFromString($agentStyle.BorderBrush)
            } catch {}
        }
        if ($script:DetailSourceIcon) {
            if ($script:AgentIcons -and $script:AgentIcons.ContainsKey($agentStyle.Key)) {
                $script:DetailSourceIcon.Source = $script:AgentIcons[$agentStyle.Key]
                $script:DetailSourceIcon.Visibility = [System.Windows.Visibility]::Visible
            } else {
                $script:DetailSourceIcon.Visibility = [System.Windows.Visibility]::Collapsed
            }
        }
        if ($script:DetailBodyText) {
            $script:DetailBodyText.Text = $rawDetail
        }
        if ($script:DetailScrollViewer) {
            $script:DetailScrollViewer.ScrollToVerticalOffset(0)
        }
    }

    if ($contentChanged -or $metaChanged) {
        $script:LastDetailMetaKey = $newMetaKey
        if ($script:DetailHintBanner -and $script:DetailHintText) {
            if ((-not [string]::IsNullOrWhiteSpace($stateText)) -and (-not $mainBubbleShowingSameHint)) {
                $script:DetailHintText.Text = "状态提示：$stateText"
                $script:DetailHintBanner.Visibility = [System.Windows.Visibility]::Visible
            } else {
                $script:DetailHintText.Text = ""
                $script:DetailHintBanner.Visibility = [System.Windows.Visibility]::Collapsed
            }
        }
        if ($script:DetailFooterText) {
            if ($coopNamesText) {
                $script:DetailFooterText.Text = "同源会话：$sessionCount 个 · 同时活跃：$coopNamesText"
            } else {
                $script:DetailFooterText.Text = "同源会话：$sessionCount 个"
            }
        }
    }

    if ($script:DetailWindow.IsVisible -and ($contentChanged -or $metaChanged)) {
        Update-DetailWindowPosition
    }
}

function Update-DetailWindowPosition {
    if (-not $script:DetailWindow -or -not $BubbleBorder -or -not $Window) { return }
    try {
        $source = [System.Windows.PresentationSource]::FromVisual($Window)
        $dpiX = if ($source -and $source.CompositionTarget) { [double]$source.CompositionTarget.TransformToDevice.M11 } else { 1.0 }
        $dpiY = if ($source -and $source.CompositionTarget) { [double]$source.CompositionTarget.TransformToDevice.M22 } else { 1.0 }
        if ($dpiX -le 0) { $dpiX = 1.0 }
        if ($dpiY -le 0) { $dpiY = 1.0 }

        $bw = [Math]::Max(1.0, $BubbleBorder.ActualWidth)
        $bh = [Math]::Max(1.0, $BubbleBorder.ActualHeight)
        $p0 = $BubbleBorder.PointToScreen([System.Windows.Point]::new(0, 0))
        $p1 = $BubbleBorder.PointToScreen([System.Windows.Point]::new($bw, $bh))

        $bLeft   = [Math]::Min($p0.X, $p1.X) / $dpiX
        $bRight  = [Math]::Max($p0.X, $p1.X) / $dpiX
        $bTop    = [Math]::Min($p0.Y, $p1.Y) / $dpiY
        $bBottom = [Math]::Max($p0.Y, $p1.Y) / $dpiY
        $bCenterX = ($bLeft + $bRight) * 0.5

        $midPhysX = [int][Math]::Round(($p0.X + $p1.X) * 0.5)
        $midPhysY = [int][Math]::Round(($p0.Y + $p1.Y) * 0.5)
        $waArr = [AgentPetNative]::GetMonitorWorkAreaDIP($midPhysX, $midPhysY)
        if ($waArr -and $waArr.Length -ge 4) {
            $waLeft = [double]$waArr[0]; $waTop = [double]$waArr[1]
            $waRight = [double]$waArr[2]; $waBottom = [double]$waArr[3]
        } else {
            $wa = [System.Windows.SystemParameters]::WorkArea
            $waLeft = $wa.Left; $waTop = $wa.Top; $waRight = $wa.Right; $waBottom = $wa.Bottom
        }

        $fs = if ($Config.FontScale) { [double]$Config.FontScale } else { 1.0 }
        if ($fs -lt 0.80) { $fs = 0.80 }
        if ($fs -gt 1.40) { $fs = 1.40 }

        # Never call Measure() directly on the SizeToContent Window itself; measure its root Grid instead
        $script:DetailWindow.ClearValue([System.Windows.Window]::WidthProperty)
        $script:DetailWindow.ClearValue([System.Windows.Window]::HeightProperty)
        $script:DetailWindow.SizeToContent = [System.Windows.SizeToContent]::WidthAndHeight

        $rootGrid = if ($script:DetailRootGrid) { $script:DetailRootGrid } elseif ($script:DetailWindow.Content -is [System.Windows.FrameworkElement]) { $script:DetailWindow.Content } else { $null }
        if (-not $rootGrid) { return }

        $invokeRootMeasure = {
            param([System.Windows.FrameworkElement]$rGrid)
            $inf = [System.Windows.Size]::new([double]::PositiveInfinity, [double]::PositiveInfinity)
            for ($pass = 0; $pass -lt 2; $pass++) {
                foreach ($leaf in @($script:DetailBodyText, $script:DetailHintText, $script:DetailFooterText, $script:DetailSourceMetaText, $script:DetailScrollViewer, $script:DetailArrowTop, $script:DetailArrowBottom)) {
                    $cur = [System.Windows.DependencyObject]$leaf
                    while ($cur) {
                        if ($cur -is [System.Windows.UIElement]) { $cur.InvalidateMeasure() }
                        if ([Object]::ReferenceEquals($cur, $rGrid)) { break }
                        $nxt = [System.Windows.Media.VisualTreeHelper]::GetParent($cur)
                        if (-not $nxt -and ($cur -is [System.Windows.FrameworkElement])) { $nxt = $cur.Parent }
                        $cur = $nxt
                    }
                }
                $rGrid.InvalidateMeasure()
                $rGrid.Measure($inf)
            }
        }

        $comfortMaxScrollH = [Math]::Max(220.0, [Math]::Round(220.0 * $fs, 1))
        if ($script:DetailScrollViewer) { $script:DetailScrollViewer.MaxHeight = $comfortMaxScrollH }
        if ($script:DetailArrowTop) { $script:DetailArrowTop.Visibility = [System.Windows.Visibility]::Visible }
        if ($script:DetailArrowBottom) { $script:DetailArrowBottom.Visibility = [System.Windows.Visibility]::Collapsed }
        & $invokeRootMeasure $rootGrid
        $desiredBelowH = $rootGrid.DesiredSize.Height

        $spaceBelow = $waBottom - ($bBottom - 2.0) - 6.0
        $spaceAbove = ($bTop + 2.0) - $waTop - 6.0
        $placeAbove = ($spaceBelow -lt $desiredBelowH -and $spaceAbove -gt $spaceBelow)

        if ($placeAbove) {
            if ($script:DetailArrowTop) { $script:DetailArrowTop.Visibility = [System.Windows.Visibility]::Collapsed }
            if ($script:DetailArrowBottom) { $script:DetailArrowBottom.Visibility = [System.Windows.Visibility]::Visible }
            & $invokeRootMeasure $rootGrid
        }

        $availSpace = if ($placeAbove) { $spaceAbove } else { $spaceBelow }
        $measuredTotalH = $rootGrid.DesiredSize.Height
        $measuredScrollH = if ($script:DetailScrollViewer) { $script:DetailScrollViewer.DesiredSize.Height } else { 0.0 }
        $chromeH = [Math]::Max(0.0, $measuredTotalH - $measuredScrollH)

        if ($script:DetailScrollViewer) {
            $budgetScrollH = [Math]::Max(36.0, [Math]::Min($comfortMaxScrollH, $availSpace - $chromeH))
            $script:DetailScrollViewer.MaxHeight = [Math]::Round($budgetScrollH, 1)
            & $invokeRootMeasure $rootGrid
            if ($rootGrid.DesiredSize.Height -gt ($availSpace + 0.5)) {
                $excess = $rootGrid.DesiredSize.Height - $availSpace
                $adjustedScrollH = [Math]::Max(36.0, $script:DetailScrollViewer.DesiredSize.Height - $excess)
                $script:DetailScrollViewer.MaxHeight = [Math]::Round($adjustedScrollH, 1)
                & $invokeRootMeasure $rootGrid
            }
        }

        $winW = [Math]::Max(264.0, [Math]::Ceiling($rootGrid.DesiredSize.Width))
        $winH = [Math]::Max(80.0, [Math]::Ceiling($rootGrid.DesiredSize.Height))

        $left = $bCenterX - ($winW * 0.5)
        $left = [Math]::Max($waLeft + 4.0, [Math]::Min($waRight - $winW - 4.0, $left))

        $top = if ($placeAbove) { $bTop - $winH + 2.0 } else { $bBottom - 2.0 }
        $top = [Math]::Max($waTop + 4.0, [Math]::Min($waBottom - $winH - 4.0, $top))

        $arrowLeft = [Math]::Max(18.0, [Math]::Min($winW - 32.0, ($bCenterX - $left) - 17.0))
        if ($script:DetailArrowTop) {
            $script:DetailArrowTop.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Left
            $script:DetailArrowTop.Margin = [System.Windows.Thickness]::new($arrowLeft, 0, 0, -1.5)
        }
        if ($script:DetailArrowBottom) {
            $script:DetailArrowBottom.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Left
            $script:DetailArrowBottom.Margin = [System.Windows.Thickness]::new($arrowLeft, -1.5, 0, 0)
        }

        $script:DetailWindow.Topmost = [bool]$Window.Topmost
        $script:DetailWindow.Left = $left
        $script:DetailWindow.Top = $top

        $rootGrid.InvalidateArrange()
        $script:DetailWindow.InvalidateMeasure()
        if ($script:DetailWindow.IsVisible) {
            $script:DetailWindow.UpdateLayout()
            if ([Math]::Abs($script:DetailWindow.ActualWidth - $winW) -gt 2.0 -or [Math]::Abs($script:DetailWindow.ActualHeight - $winH) -gt 2.0) {
                $script:DetailWindow.SizeToContent = [System.Windows.SizeToContent]::Manual
                $script:DetailWindow.SizeToContent = [System.Windows.SizeToContent]::WidthAndHeight
                $rootGrid.InvalidateMeasure()
                $script:DetailWindow.InvalidateMeasure()
                $script:DetailWindow.UpdateLayout()
            }
        }
    } catch {}
}

function Test-TaskDetailAvailable {
    return ($null -ne $script:lastWorkStatusObj -and
        [string]$script:lastWorkStatusObj.state -notin @('', 'idle', 'done', 'success', 'aborted', 'failed'))
}

function Set-DetailCardOpacity([double]$opacity, [double]$milliseconds = 0.0) {
    if (-not $script:DetailRootGrid) { return }
    $opacityProperty = [System.Windows.UIElement]::OpacityProperty
    $currentOpacity = [double]$script:DetailRootGrid.Opacity
    $script:DetailRootGrid.BeginAnimation($opacityProperty, $null)
    $script:DetailRootGrid.Opacity = $opacity
    if ($milliseconds -gt 0) {
        $fade = New-AgentPetEaseAnimation $currentOpacity $opacity $milliseconds
        $script:DetailRootGrid.BeginAnimation($opacityProperty, $fade)
    }
}

function Open-HoverDetailCard([switch]$Pin, [switch]$NoAnimation) {
    if ($Pin) {
        if (-not (Test-TaskDetailAvailable)) { return }
    } elseif (-not [bool]$Config.HoverDetailsEnabled) { return }
    if (-not $script:lastWorkStatusObj -or $script:currentBubblePanel -ne "work" -or (-not $script:isBubbleOpen) -or $script:trayWindowHidden -or $script:isDragging) { return }
    if (-not (Ensure-DetailWindow)) { return }
    Update-DetailWindowContent $script:lastWorkStatusObj
    Update-DetailWindowPosition
    if (-not $script:DetailWindow.IsVisible) {
        if (-not $NoAnimation) { Set-DetailCardOpacity 0.25 }
        $script:DetailWindow.ShowActivated = $false
        $script:DetailWindow.Show()
        Update-DetailWindowPosition
        Sync-AgentPetTopmost -Force
        if (-not $NoAnimation) { Set-DetailCardOpacity 1.0 110 }
    }
    if ($Pin) {
        if ($NoAnimation -or $script:detailHoverFading) { Set-DetailCardOpacity 1.0 }
        $script:detailHoverFading = $false
        $script:detailPinned = $true
        if ($WorkDetailButton) {
            $WorkDetailButton.Tag = 'Pinned'
            $WorkDetailButton.ToolTip = '关闭任务详情'
            [System.Windows.Automation.AutomationProperties]::SetName($WorkDetailButton, '关闭任务详情')
        }
        Sync-DetailHoverTimerState
    }
}

function Show-TaskDetailFromMenu([switch]$Keyboard) {
    if (-not (Test-TaskDetailAvailable)) { return }
    if ($script:trayWindowHidden) {
        $petHwnd = [System.Windows.Interop.WindowInteropHelper]::new($Window).Handle
        [void][AgentPetNative]::ShowWindow($petHwnd, [AgentPetNative]::SW_SHOWNOACTIVATE)
        $script:trayWindowHidden = $false
    }
    $script:manualBubbleHidden = $false
    Stop-UserBubbleInspection
    Set-ActiveBubblePanel 'work'
    Show-Bubble 0 -Force -NoScale
    Open-HoverDetailCard -Pin -NoAnimation:$Keyboard
    if ($Keyboard -and $script:detailPinned -and $script:DetailWindow.IsVisible) {
        $script:DetailWindow.Focusable = $true
        $script:DetailScrollViewer.Focusable = $true
        $detailHwnd = [System.Windows.Interop.WindowInteropHelper]::new($script:DetailWindow).Handle
        $foreground = [AgentPetNative]::GetForegroundWindow()
        if ($foreground -ne $detailHwnd) {
            $script:detailReturnFocus = $foreground
        }
        [void]$script:DetailWindow.Activate()
        [void][System.Windows.Input.Keyboard]::Focus($script:DetailScrollViewer)
    }
}

function Close-HoverDetailCard {
    param([switch]$Dispose)
    $script:detailTriggerEnterAt = [DateTime]::MinValue
    $script:detailLeaveAt = [DateTime]::MinValue
    $script:detailHoverFading = $false
    $script:detailPinned = $false
    if ($WorkDetailButton -and $WorkDetailButton.Tag -eq 'Pinned') {
        $WorkDetailButton.Tag = $null
        $WorkDetailButton.ToolTip = '查看任务详情'
        [System.Windows.Automation.AutomationProperties]::SetName($WorkDetailButton, '查看任务详情')
    }
    if ($script:DetailHoverTimer) {
        try {
            if ($Dispose -or (-not [bool]$Config.HoverDetailsEnabled) -or (-not $script:isBubbleOpen) -or ($script:currentBubblePanel -ne "work") -or $script:trayWindowHidden) {
                $script:DetailHoverTimer.Stop()
            }
        } catch {}
    }
    if ($script:DetailWindow) {
        try {
            $detailHwnd = [System.Windows.Interop.WindowInteropHelper]::new($script:DetailWindow).Handle
            $returnFocus = if ($detailHwnd -ne [IntPtr]::Zero -and [AgentPetNative]::GetForegroundWindow() -eq $detailHwnd) {
                $script:detailReturnFocus
            } else { [IntPtr]::Zero }
            $script:detailReturnFocus = [IntPtr]::Zero
            if ($Dispose) {
                $script:DetailWindow.Close()
                $script:DetailWindow = $null
            } else {
                if ($script:DetailWindow.IsVisible) { $script:DetailWindow.Hide() }
                Set-DetailCardOpacity 1.0
                $script:DetailWindow.Focusable = $false
                if ($script:DetailScrollViewer) { $script:DetailScrollViewer.Focusable = $false }
            }
            if ($returnFocus -ne [IntPtr]::Zero -and [AgentPetNative]::IsWindowVisible($returnFocus)) {
                [void][AgentPetNative]::SetForegroundWindow($returnFocus)
            }
        } catch {}
    }
}

function Ensure-DetailHoverTimer {
    if (-not $script:DetailHoverTimer) {
        $script:DetailHoverTimer = New-Object System.Windows.Threading.DispatcherTimer
        $script:DetailHoverTimer.Interval = [TimeSpan]::FromMilliseconds(70)
        $script:DetailHoverTimer.Add_Tick({ Update-DetailHoverState })
    }
}

function Get-AgentPetCursorScreenPosition {
    $cur = [System.Windows.Forms.Cursor]::Position
    return (New-Object System.Windows.Point($cur.X, $cur.Y))
}

function Update-DetailHoverState {
    if ($script:trayWindowHidden -or (-not $script:isBubbleOpen) -or ($script:currentBubblePanel -ne "work") -or $script:isDragging -or (-not $script:lastWorkStatusObj)) {
        Close-HoverDetailCard
        return
    }
    if ($script:detailPinned) {
        if (-not (Test-TaskDetailAvailable)) { Close-HoverDetailCard }
        return
    }
    if (-not [bool]$Config.HoverDetailsEnabled -or ($Window.ContextMenu -and $Window.ContextMenu.IsOpen) -or ($script:TrayMenu -and $script:TrayMenu.Visible)) {
        Close-HoverDetailCard
        return
    }

    $now = [DateTime]::UtcNow
    $screenPt = Get-AgentPetCursorScreenPosition
    $inSources = (Test-ElementHit $WorkSourcesPanel $screenPt) -or (Test-ElementHit $WorkSourceBadge $screenPt) -or (Test-ElementHit $WorkInlineSourceHost $screenPt)
    $inTrigger = (-not $inSources) -and (-not (Test-ElementHit $WorkDetailButton $screenPt)) -and
        ((Test-ElementHit $WorkHeaderBanner $screenPt) -or (Test-ElementHit $WorkHeaderRow $screenPt) -or (Test-ElementHit $WorkTask $screenPt))
    $inDetail = $false
    if ($script:DetailWindow -and $script:DetailWindow.IsVisible -and $script:DetailCardBorder) {
        $inDetail = (Test-ElementHit $script:DetailCardBorder $screenPt) -or
            (Test-ElementHit $script:DetailArrowTop $screenPt) -or (Test-ElementHit $script:DetailArrowBottom $screenPt)
    }

    $isOpen = [bool]($script:DetailWindow -and $script:DetailWindow.IsVisible)
    if ($inTrigger -or ($isOpen -and $inDetail)) {
        $script:detailLeaveAt = [DateTime]::MinValue
        if ($script:detailHoverFading) {
            $script:detailHoverFading = $false
            Set-DetailCardOpacity 1.0
        }
        if (-not $isOpen) {
            if ($script:detailTriggerEnterAt -eq [DateTime]::MinValue) {
                $script:detailTriggerEnterAt = $now
            }
            if (($now - $script:detailTriggerEnterAt).TotalMilliseconds -ge 160) {
                Open-HoverDetailCard
            }
        }
    } else {
        $script:detailTriggerEnterAt = [DateTime]::MinValue
        if ($isOpen) {
            if ($script:detailLeaveAt -eq [DateTime]::MinValue) {
                $script:detailLeaveAt = $now
            }
            $graceMs = if ($inSources) { 120 } else { 220 }
            $remainingMs = $graceMs - ($now - $script:detailLeaveAt).TotalMilliseconds
            if ($remainingMs -le 0) {
                Close-HoverDetailCard
            } elseif (-not $script:detailHoverFading -and $remainingMs -le 110) {
                # Fade within the existing leave grace. Explicit closes still release focus immediately.
                $script:detailHoverFading = $true
                Set-DetailCardOpacity 0.15 $remainingMs
            }
        }
    }
}

function Sync-DetailHoverTimerState {
    if (([bool]$Config.HoverDetailsEnabled -or $script:detailPinned) -and $script:isBubbleOpen -and $script:currentBubblePanel -eq "work" -and (-not $script:trayWindowHidden)) {
        Ensure-DetailHoverTimer
        if (-not $script:DetailHoverTimer.IsEnabled) {
            $script:DetailHoverTimer.Start()
        }
    }
}

function Set-HoverDetailsEnabled([bool]$enabled) {
    $Config.HoverDetailsEnabled = $enabled
    Save-Config
    if ($script:TrayHoverDetailMenuItem) {
        $script:TrayHoverDetailMenuItem.Checked = $enabled
    }
    if ($script:WpfHoverDetailMenuItem) {
        $script:WpfHoverDetailMenuItem.IsChecked = $enabled
    }
    if ($script:lastWorkStatusObj -and $WorkTask) {
        $nextTaskText = Get-WorkBubbleDisplayTask $script:lastWorkStatusObj
        if ($WorkTask.Text -cne $nextTaskText) { $WorkTask.Text = $nextTaskText }
        if ($script:currentBubblePanel -eq "work") {
            Update-WorkTaskLineBudget
        }
    }
    if (-not $enabled) {
        Close-HoverDetailCard
    } else {
        if ($script:lastWorkStatusObj) {
            Update-DetailWindowContent $script:lastWorkStatusObj
        }
        Sync-DetailHoverTimerState
    }
}

if ($WorkHeaderBanner) {
    $WorkHeaderBanner.Add_MouseEnter({ Sync-DetailHoverTimerState })
}
if ($WorkHeaderRow) {
    $WorkHeaderRow.Add_MouseEnter({ Sync-DetailHoverTimerState })
}
if ($WorkTask) {
    $WorkTask.Add_MouseEnter({ Sync-DetailHoverTimerState })
}
if ($WorkDetailButton) {
    $WorkDetailButton.Add_Click({
        param($sender, $e)
        $e.Handled = $true
        if ($script:detailPinned) { Close-HoverDetailCard }
        else { Open-HoverDetailCard -Pin }
    })
}

function Get-CharacterVisibleGeometry {
    $sc = if ($Window.Width -gt 0) { [double]$Window.Width / 390.0 } elseif ($null -ne $Config.Scale) { [double]$Config.Scale } else { 1.0 }
    if ($sc -lt 0.6) { $sc = 0.6 }
    if ($sc -gt 1.8) { $sc = 1.8 }

    $char = [string]$Config.Character
    $idleKey = "$char-idle"
    $alphaInfo = if ($script:AlphaCache.ContainsKey($idleKey)) { $script:AlphaCache[$idleKey] } else { $null }

    $rawW = if ($alphaInfo -and $alphaInfo.Width -gt 0) { [double]$alphaInfo.Width } else { 384.0 }
    $rawH = if ($alphaInfo -and $alphaInfo.Height -gt 0) { [double]$alphaInfo.Height } else { 384.0 }
    $alphaMinX = if ($alphaInfo -and $null -ne $alphaInfo.AlphaMinX) { [double]$alphaInfo.AlphaMinX } else { 13.0 }
    $alphaMinY = if ($alphaInfo -and $null -ne $alphaInfo.AlphaMinY) { [double]$alphaInfo.AlphaMinY } else { 13.0 }
    $alphaW    = if ($alphaInfo -and $null -ne $alphaInfo.AlphaW) { [double]$alphaInfo.AlphaW } else { 357.0 }
    $alphaH    = if ($alphaInfo -and $null -ne $alphaInfo.AlphaH) { [double]$alphaInfo.AlphaH } else { 367.0 }

    $profile = if ($script:CharacterProfiles.ContainsKey($char)) { $script:CharacterProfiles[$char] } else { @{ Scale = 1.0; OffsetX = 0; OffsetY = 0 } }
    $pScale = if ($profile.Scale) { [double]$profile.Scale } else { 1.0 }
    $pOffX = if ($profile.OffsetX) { [double]$profile.OffsetX } else { 0.0 }
    $pOffY = if ($profile.OffsetY) { [double]$profile.OffsetY } else { 0.0 }

    $fitScale = (204.0 * $pScale) / [Math]::Max($rawW, $rawH)
    $fitOffX = $pOffX + ($alphaMinX * $fitScale)
    $fitOffY = $pOffY + ($alphaMinY * $fitScale)
    $visW390 = $alphaW * $fitScale
    $visH390 = $alphaH * $fitScale

    $stageBaseLeft = 8.0 + 154.0 + $fitOffX
    $stageBaseTop  = 8.0 + 170.0 + $fitOffY

    $isFlipped = ($FacingScale -and $FacingScale.ScaleX -lt 0)
    $stageLeft = if ($isFlipped) { 390.0 - ($stageBaseLeft + $visW390) } else { $stageBaseLeft }
    $stageTop  = $stageBaseTop

    return @{
        RelLeft   = $stageLeft * $sc
        RelTop    = $stageTop  * $sc
        VisWidth  = $visW390   * $sc
        VisHeight = $visH390   * $sc
    }
}

function Get-CurrentScreenBounds([double]$charCenterX, [double]$charCenterY) {
    try {
        $currDpiX = 1.0; $currDpiY = 1.0
        $source = [System.Windows.PresentationSource]::FromVisual($Window)
        if ($source -and $source.CompositionTarget) {
            $currDpiX = [double]$source.CompositionTarget.TransformToDevice.M11
            $currDpiY = [double]$source.CompositionTarget.TransformToDevice.M22
        }

        # Convert candidate WPF DIP center to physical screen coordinates
        $physX = [int][Math]::Round($charCenterX * $currDpiX)
        $physY = [int][Math]::Round($charCenterY * $currDpiY)

        # Call Win32 PerMonitor DPI & working area calculation
        $workAreaDip = [AgentPetNative]::GetMonitorWorkAreaDIP($physX, $physY)
        if ($workAreaDip -and $workAreaDip.Length -ge 6) {
            return @{
                Left   = $workAreaDip[0]
                Top    = $workAreaDip[1]
                Right  = $workAreaDip[2]
                Bottom = $workAreaDip[3]
                DpiX   = $workAreaDip[4]
                DpiY   = $workAreaDip[5]
            }
        }
    } catch {}

    $vl = [System.Windows.SystemParameters]::VirtualScreenLeft
    $vt = [System.Windows.SystemParameters]::VirtualScreenTop
    return @{
        Left   = $vl
        Top    = $vt
        Right  = $vl + [System.Windows.SystemParameters]::VirtualScreenWidth
        Bottom = $vt + [System.Windows.SystemParameters]::VirtualScreenHeight
        DpiX   = 1.0
        DpiY   = 1.0
    }
}

function Get-CharacterDragBounds([double]$candidateLeft, [double]$candidateTop) {
    $geom = Get-CharacterVisibleGeometry
    $charRelLeft = [double]$geom.RelLeft
    $charRelTop  = [double]$geom.RelTop
    $charVisW    = [double]$geom.VisWidth
    $charVisH    = [double]$geom.VisHeight

    $charCenterX = $candidateLeft + $charRelLeft + ($charVisW * 0.5)
    $charCenterY = $candidateTop  + $charRelTop  + ($charVisH * 0.5)

    $bounds = Get-CurrentScreenBounds $charCenterX $charCenterY

    # Rule: Character visible body allowed to move out by at most 50% in all 4 directions
    $minLeft = $bounds.Left   - (0.5 * $charVisW) - $charRelLeft
    $maxLeft = $bounds.Right  - (0.5 * $charVisW) - $charRelLeft
    $minTop  = $bounds.Top    - (0.5 * $charVisH) - $charRelTop
    $maxTop  = $bounds.Bottom - (0.5 * $charVisH) - $charRelTop

    # Robust fallback for tiny screen or inverted interval
    if ($minLeft -gt $maxLeft) { $maxLeft = $minLeft }
    if ($minTop  -gt $maxTop)  { $maxTop  = $minTop }

    return @{
        MinLeft = $minLeft
        MaxLeft = $maxLeft
        MinTop  = $minTop
        MaxTop  = $maxTop
        Bounds  = $bounds
        Geom    = $geom
    }
}

function Clamp-CharacterWindowPosition {
    $curLeft = if (-not [double]::IsNaN($Window.Left)) { [double]$Window.Left } elseif ($null -ne $Config.Left -and $Config.Left -ne -1) { [double]$Config.Left } else { 0.0 }
    $curTop  = if (-not [double]::IsNaN($Window.Top))  { [double]$Window.Top }  elseif ($null -ne $Config.Top -and $Config.Top -ne -1)   { [double]$Config.Top }  else { 0.0 }

    $b = Get-CharacterDragBounds $curLeft $curTop
    $Window.Left = [Math]::Max($b.MinLeft, [Math]::Min($b.MaxLeft, $curLeft))
    $Window.Top  = [Math]::Max($b.MinTop,  [Math]::Min($b.MaxTop,  $curTop))
}

function Update-Scale {
    $sc = [double]$Config.Scale
    if ($sc -lt 0.6) { $sc = 0.6 }
    if ($sc -gt 1.8) { $sc = 1.8 }

    $oldW = if ($Window.ActualWidth -gt 0) { $Window.ActualWidth } else { $Window.Width }
    $oldH = if ($Window.ActualHeight -gt 0) { $Window.ActualHeight } else { $Window.Height }
    $oldLeft = if (-not [double]::IsNaN($Window.Left)) { $Window.Left } elseif ($null -ne $Config.Left) { [double]$Config.Left } else { 0.0 }
    $oldTop  = if (-not [double]::IsNaN($Window.Top))  { $Window.Top }  elseif ($null -ne $Config.Top)  { [double]$Config.Top }  else { 0.0 }

    $right = $oldLeft + $oldW
    $bottom = $oldTop + $oldH

    $newW = [Math]::Round(390 * $sc)
    $newH = [Math]::Round(390 * $sc)
    $Window.Width  = $newW
    $Window.Height = $newH

    $newLeft = $right - $newW
    $newTop  = $bottom - $newH

    $b = Get-CharacterDragBounds $newLeft $newTop
    $Window.Left = [Math]::Max($b.MinLeft, [Math]::Min($b.MaxLeft, $newLeft))
    $Window.Top  = [Math]::Max($b.MinTop,  [Math]::Min($b.MaxTop,  $newTop))

    $Config.Left = [Math]::Round($Window.Left)
    $Config.Top  = [Math]::Round($Window.Top)
}

function Update-Facing {
    try {
        $geom = Get-CharacterVisibleGeometry
        $charCenterX = $Window.Left + $geom.RelLeft + ($geom.VisWidth * 0.5)
        $charCenterY = $Window.Top  + $geom.RelTop  + ($geom.VisHeight * 0.5)
        $bounds = Get-CurrentScreenBounds $charCenterX $charCenterY
        $threshold = $bounds.Left + (($bounds.Right - $bounds.Left) * 0.42)
        if ($charCenterX -lt $threshold) {
            $FacingScale.ScaleX = -1.0
            $TextFacingScale.ScaleX = -1.0
        } else {
            $FacingScale.ScaleX = 1.0
            $TextFacingScale.ScaleX = 1.0
        }
    } catch {}
}

# ============================================================================
# 8. Cloud Speech Bubble Pop-In / Pop-Out Animations & 5s Auto-Hide TTL
# ============================================================================
$script:isBubbleOpen = $false
$script:manualBubbleHidden = $false
$script:userInspectPanel = $null
$script:quoteInspectActive = $false
$script:userInspectHovering = $false
$script:waitingLastAlert = $null
$script:waitingAttentionActive = $false
$script:bubbleAnimVersion = 0
$script:bubbleCloseTime = [DateTime]::MaxValue

function Stop-UserBubbleInspection {
    $script:userInspectPanel = $null
    $script:quoteInspectActive = $false
    $script:userInspectHovering = $false
    $script:userInspectUntil = [DateTime]::MinValue
}

function Test-HasProtectedUserBubble([DateTime]$now = [DateTime]::UtcNow) {
    if ($script:userInspectPanel) { return $true }
    if ($script:quoteInspectActive -and $script:userInspectUntil -gt $now) { return $true }
    return $false
}

function Show-TemporaryQuoteBubble([string]$CharacterKey = $Config.Character, [double]$HoldSeconds = 5.5) {
    $script:manualBubbleHidden = $false
    $script:lastInteractTime = [DateTime]::UtcNow
    if ($script:agentBusy -and $script:lastAgentState -in @("waiting", "approval")) {
        Stop-UserBubbleInspection
        Set-ActiveBubblePanel "work"
        Show-Bubble 0
        return
    }
    Set-QuoteDisplayText (Get-RandomCharacterQuote $CharacterKey) -Animate
    Stop-UserBubbleInspection
    Set-ActiveBubblePanel "quote"
    $now = [DateTime]::UtcNow
    $script:quoteInspectActive = $true
    $script:userInspectHovering = [bool]($Bubble -and $Bubble.IsMouseOver)
    $script:userInspectUntil = $now.AddSeconds($HoldSeconds)
    Show-Bubble $HoldSeconds
}

function Update-TemporaryQuoteInspection([DateTime]$now, [bool]$hovered) {
    if (-not $script:quoteInspectActive) { return }
    if ($script:agentBusy -and $script:lastAgentState -in @("waiting", "approval")) {
        Stop-UserBubbleInspection
        Set-ActiveBubblePanel "work"
        Show-Bubble 0
        return
    }
    if ($hovered -or $script:userInspectHovering) {
        $hoverUntil = $now.AddSeconds(2.0)
        if ($script:userInspectUntil -lt $hoverUntil) {
            $script:userInspectUntil = $hoverUntil
        }
    }
    $script:userInspectHovering = $hovered
    if ($now -lt $script:userInspectUntil) {
        if ($script:bubbleCloseTime -lt $script:userInspectUntil) {
            $script:bubbleCloseTime = $script:userInspectUntil
        }
        return
    }

    Stop-UserBubbleInspection
    if ($script:agentBusy) {
        if (-not $script:manualBubbleHidden) {
            Set-ActiveBubblePanel "work"
            Show-Bubble 0
        } else {
            Hide-Bubble
        }
    } else {
        Hide-Bubble
    }
}

function Show-ScalePreviewBubble {
    $script:manualBubbleHidden = $false
    if ($script:agentBusy -and (-not $script:userInspectPanel) -and (-not $script:quoteInspectActive) -and $script:userInspectUntil -le [DateTime]::UtcNow -and $WorkStatusPanel.Visibility -ne [System.Windows.Visibility]::Visible) {
        Set-ActiveBubblePanel "work"
        Show-Bubble 0 -Force
        return
    }
    Show-Bubble -HoldSeconds 5.5 -Force
}

$script:soloCompletionUntil = $null
$script:workFocusFeedbackUntil = $null
$script:workFocusFeedbackKey = ""
$script:claudeRetryFeedbackUntil = $null

function Set-BubbleFeedbackText($overlay, $normalText, [string]$text) {
    if (-not $overlay -or -not $normalText -or $overlay.Text -ceq $text) { return }
    # The original text still participates in layout while the Canvas paints feedback.
    $overlay.Text = $text
    $normalText.Opacity = if ($text) { 0.0 } else { 1.0 }
}

function Get-WaitingBubbleFeedbackKey($status) {
    return (@($status.source, $status.rawId, $status.state, $status.questionId, $status.task) -join "`n")
}

function Get-ClaudeQuotaRetryText($obj, [DateTime]$utcNow) {
    if (-not $obj -or $obj.errorCode -notin @("HTTP_429", "HTTP_503")) { return "" }
    $until = 0L
    if (-not [long]::TryParse([string]$obj.retryAfterUntil, [ref]$until)) { return "" }
    $nowMs = ([DateTimeOffset]$utcNow).ToUnixTimeMilliseconds()
    if ($until -le $nowMs) { return "" }
    $seconds = ($until - $nowMs) / 1000.0
    if ($seconds -le 60) { return "$([Math]::Ceiling($seconds))秒后重试" }
    if ($seconds -le 3600) { return "$([Math]::Ceiling($seconds / 60))分后重试" }
    if ($seconds -le 86400) { return "$([Math]::Ceiling($seconds / 3600))小时后重试" }
    return "$([Math]::Ceiling($seconds / 86400))天后重试"
}

function Show-ClaudeQuotaRetryFeedback($obj, [DateTime]$utcNow) {
    if ($script:currentBubblePanel -ne "claude" -or -not $script:isBubbleOpen) { return $false }
    $text = Get-ClaudeQuotaRetryText $obj $utcNow
    if (-not $text) { return $false }
    $script:claudeLocalCooldown = $false
    $script:claudeRetryFeedbackUntil = $utcNow.AddSeconds(3)
    Set-BubbleFeedbackText $ClaudeRetryFeedbackText $ClaudeUpdatedText $text
    return $true
}

function Update-BubbleActionFeedback([DateTime]$utcNow) {
    if ($script:workFocusFeedbackUntil -and (
        $utcNow -ge $script:workFocusFeedbackUntil -or $script:currentBubblePanel -ne "work" -or -not $script:isBubbleOpen -or
        $script:workFocusFeedbackKey -cne (Get-WaitingBubbleFeedbackKey $script:lastWorkStatusObj)
    )) {
        $script:workFocusFeedbackUntil = $null
        Set-BubbleFeedbackText $WorkFocusFeedbackText $WorkTask ""
    }
    if ($script:claudeRetryFeedbackUntil) {
        $text = if ($utcNow -lt $script:claudeRetryFeedbackUntil -and $script:currentBubblePanel -eq "claude" -and $script:isBubbleOpen) {
            $retry = Get-ClaudeQuotaRetryText $script:lastClaudeQuotaObj $utcNow
            if ($retry) { $retry }
            elseif ($script:claudeLocalCooldown) {
                $seconds = [Math]::Ceiling(($script:claudeRetryFeedbackUntil - $utcNow).TotalSeconds)
                "冷却 ${seconds}s"
            }
        } else { "" }
        if (-not $text) { $script:claudeRetryFeedbackUntil = $null }
        Set-BubbleFeedbackText $ClaudeRetryFeedbackText $ClaudeUpdatedText $text
    }
}

function Start-UserBubbleInspection([ValidateSet('quota', 'claude', 'deepseek')][string]$mode) {
    $script:quoteInspectActive = $false
    $script:userInspectPanel = $mode
    $script:userInspectHovering = $false
    $script:userInspectUntil = [DateTime]::MaxValue
    $script:manualBubbleHidden = $false
    $script:lastInteractTime = [DateTime]::UtcNow
    Set-ActiveBubblePanel $mode
    Show-Bubble 0 -Force
    if ($mode -eq 'quota') {
        Request-QuotaRefresh
    } elseif ($mode -eq 'claude') {
        Request-ClaudeQuotaRefresh
    } else {
        Request-BalanceRefresh
    }
    Update-UserBubbleInspection ([DateTime]::UtcNow) ([bool]$Bubble.IsMouseOver)
}

function Update-UserBubbleInspection([DateTime]$now, [bool]$hovered) {
    if (-not $script:userInspectPanel) { return }
    if ($script:agentBusy -and $script:lastAgentState -in @("waiting", "approval")) {
        Stop-UserBubbleInspection
        Set-ActiveBubblePanel "work"
        Show-Bubble 0
        return
    }

    # Existing request deadlines cover success, failure, cooldown and timeout.
    $pending = if ($script:userInspectPanel -eq 'quota') {
        $script:refreshingUntil -gt $now
    } elseif ($script:userInspectPanel -eq 'claude') {
        $script:claudeQuotaRequestTimeout -and $script:claudeQuotaRequestTimeout -gt $now
    } else {
        $script:balanceRequestTimeout -and $script:balanceRequestTimeout -gt $now
    }
    if ($pending) {
        $script:userInspectUntil = [DateTime]::MaxValue
        $script:userInspectHovering = $hovered
        return
    }
    if ($script:userInspectUntil -eq [DateTime]::MaxValue) {
        $script:userInspectUntil = $now.AddSeconds(5.0)
        $script:userInspectHovering = $hovered
    }
    if ($hovered -or $script:userInspectHovering) {
        $script:userInspectUntil = $now.AddSeconds(2.0)
    }
    $script:userInspectHovering = $hovered
    if ($now -lt $script:userInspectUntil) { return }

    Stop-UserBubbleInspection
    if ($script:agentBusy) {
        Set-ActiveBubblePanel 'work'
        Show-Bubble 0
    } else {
        Hide-Bubble
    }
}

function New-AgentPetEaseAnimation([double]$from, [double]$to, [double]$milliseconds, [switch]$EaseIn) {
    $duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds($milliseconds))
    $animation = [System.Windows.Media.Animation.DoubleAnimation]::new($from, $to, $duration)
    $animation.FillBehavior = [System.Windows.Media.Animation.FillBehavior]::Stop
    $easing = [System.Windows.Media.Animation.CubicEase]::new()
    $easing.EasingMode = if ($EaseIn) { 'EaseIn' } else { 'EaseOut' }
    $animation.EasingFunction = $easing
    return $animation
}

function Show-Bubble([double]$holdSeconds = 5.2, [switch]$Force, [switch]$NoScale) {
    if ($holdSeconds -gt 0) {
        $script:bubbleCloseTime = [DateTime]::UtcNow.AddSeconds($holdSeconds)
    } else {
        $script:bubbleCloseTime = [DateTime]::MaxValue
    }

    $wasVisible = $Bubble.Visibility -eq [System.Windows.Visibility]::Visible
    $Bubble.Visibility = [System.Windows.Visibility]::Visible
    $isQuotePanel = ($script:currentBubblePanel -eq "quote")
    if ($QuoteCloudHost) {
        $QuoteCloudHost.Visibility = if ($isQuotePanel) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
    }
    Sync-QuoteCaretAnimation $isQuotePanel
    if ($Tail) {
        $Tail.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
        $Tail.Opacity    = 1.0
        $Tail.Visibility = if ($isQuotePanel) { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible }
    }
    if ($TailNear) {
        $TailNear.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
        $TailNear.Opacity    = 1.0
        $TailNear.Visibility = if ($isQuotePanel) { [System.Windows.Visibility]::Collapsed } else { [System.Windows.Visibility]::Visible }
    }

    if ($BubbleScale -and $NoScale) {
        $BubbleScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $null)
        $BubbleScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $null)
    }
    if ($script:isBubbleOpen) {
        Sync-DetailHoverTimerState
        return
    }
    $script:isBubbleOpen = $true
    $script:bubbleAnimVersion++

    $startOpacity = if ($wasVisible) { [double]$Bubble.Opacity } else { 0.0 }
    $milliseconds = 140.0
    $Bubble.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
    $Bubble.Opacity = 1.0
    $bFade = New-AgentPetEaseAnimation $startOpacity 1.0 $milliseconds
    $Bubble.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $bFade)
    if (-not $NoScale -and -not $wasVisible -and $BubbleScale) {
        $scaleTarget = [double]$BubbleScale.GetAnimationBaseValue([System.Windows.Media.ScaleTransform]::ScaleXProperty)
        # Small quota cards keep their full hit area during entry.
        if ($scaleTarget -ge 1.0 -or $script:currentBubblePanel -in @('quote', 'work')) {
            $popIn = New-AgentPetEaseAnimation ($scaleTarget * 0.97) $scaleTarget $milliseconds
            $BubbleScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $popIn)
            $BubbleScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $popIn)
        }
    }
    Sync-DetailHoverTimerState
}

function Clear-SoloCompletionHold {
    if ($script:soloCompletionUntil -and -not $script:agentBusy) {
        $script:lastWorkStatusObj = $null
        $script:lastAgentState = $null
    }
    $script:soloCompletionUntil = $null
}

function Hide-Bubble {
    Clear-SoloCompletionHold
    Stop-UserBubbleInspection
    Stop-QuoteTypewriter -RevealFull
    Sync-QuoteCaretAnimation $false
    Close-HoverDetailCard
    if (-not $script:isBubbleOpen) { return }
    $script:isBubbleOpen = $false
    $script:bubbleCloseTime = [DateTime]::MaxValue
    $ver = ++$script:bubbleAnimVersion
    $verVar = Get-Variable -Scope Script -Name bubbleAnimVersion -ErrorAction SilentlyContinue
    $openVar = Get-Variable -Scope Script -Name isBubbleOpen -ErrorAction SilentlyContinue

    $startOp = [double]$Bubble.Opacity
    $Bubble.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
    $Bubble.Opacity = 0.0
    $bFade = New-AgentPetEaseAnimation $startOp 0.0 130 -EaseIn
    $bFade.Add_Completed({
        $curVer = if ($null -ne $verVar) {
            $verVar.Value
        } elseif ($null -ne $script:bubbleAnimVersion) {
            $script:bubbleAnimVersion
        } else {
            Get-Variable -Name bubbleAnimVersion -ValueOnly -ErrorAction SilentlyContinue
        }
        $curOpen = if ($null -ne $openVar) {
            [bool]$openVar.Value
        } elseif ($null -ne $script:isBubbleOpen) {
            [bool]$script:isBubbleOpen
        } else {
            [bool](Get-Variable -Name isBubbleOpen -ValueOnly -ErrorAction SilentlyContinue)
        }
        if ($curVer -eq $ver -and (-not $curOpen)) {
            $Bubble.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $null)
            $Bubble.Opacity = 0.0
            $Bubble.Visibility = [System.Windows.Visibility]::Hidden
        }
    }.GetNewClosure())

    $Bubble.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $bFade)
}

function Set-ActiveBubblePanel([string]$mode) {
    if ($script:userInspectPanel -and $script:userInspectPanel -ne $mode) {
        Stop-UserBubbleInspection
    } elseif ($script:quoteInspectActive -and $mode -ne "quote") {
        $script:quoteInspectActive = $false
        $script:userInspectHovering = $false
        $script:userInspectUntil = [DateTime]::MinValue
    }
    $panelChanged = ($script:currentBubblePanel -ne $mode)
    $script:currentBubblePanel = $mode
    if ($panelChanged -and ($script:workFocusFeedbackUntil -or $script:claudeRetryFeedbackUntil)) {
        Update-BubbleActionFeedback ([DateTime]::UtcNow)
    }
    if ($mode -ne "work") {
        Clear-SoloCompletionHold
        Close-HoverDetailCard
    }
    if ($mode -eq "work") {
        $WorkStatusPanel.Visibility = [System.Windows.Visibility]::Visible
        $QuotaPanel.Visibility      = [System.Windows.Visibility]::Collapsed
        if ($DeepSeekPanel)    { $DeepSeekPanel.Visibility    = [System.Windows.Visibility]::Collapsed }
        if ($ClaudeQuotaPanel) { $ClaudeQuotaPanel.Visibility = [System.Windows.Visibility]::Collapsed }
        $QuotePanel.Visibility      = [System.Windows.Visibility]::Collapsed
    } elseif ($mode -eq "claude") {
        $WorkStatusPanel.Visibility = [System.Windows.Visibility]::Collapsed
        $QuotaPanel.Visibility      = [System.Windows.Visibility]::Collapsed
        if ($DeepSeekPanel)    { $DeepSeekPanel.Visibility    = [System.Windows.Visibility]::Collapsed }
        if ($ClaudeQuotaPanel) { $ClaudeQuotaPanel.Visibility = [System.Windows.Visibility]::Visible }
        $QuotePanel.Visibility      = [System.Windows.Visibility]::Collapsed
    } elseif ($mode -eq "deepseek") {
        $WorkStatusPanel.Visibility = [System.Windows.Visibility]::Collapsed
        $QuotaPanel.Visibility      = [System.Windows.Visibility]::Collapsed
        if ($DeepSeekPanel)    { $DeepSeekPanel.Visibility    = [System.Windows.Visibility]::Visible }
        if ($ClaudeQuotaPanel) { $ClaudeQuotaPanel.Visibility = [System.Windows.Visibility]::Collapsed }
        $QuotePanel.Visibility      = [System.Windows.Visibility]::Collapsed
    } elseif ($mode -eq "quote") {
        $WorkStatusPanel.Visibility = [System.Windows.Visibility]::Collapsed
        $QuotaPanel.Visibility      = [System.Windows.Visibility]::Collapsed
        if ($DeepSeekPanel)    { $DeepSeekPanel.Visibility    = [System.Windows.Visibility]::Collapsed }
        if ($ClaudeQuotaPanel) { $ClaudeQuotaPanel.Visibility = [System.Windows.Visibility]::Collapsed }
        $QuotePanel.Visibility      = [System.Windows.Visibility]::Visible
    } else {
        $WorkStatusPanel.Visibility = [System.Windows.Visibility]::Collapsed
        $QuotaPanel.Visibility      = [System.Windows.Visibility]::Visible
        if ($DeepSeekPanel)    { $DeepSeekPanel.Visibility    = [System.Windows.Visibility]::Collapsed }
        if ($ClaudeQuotaPanel) { $ClaudeQuotaPanel.Visibility = [System.Windows.Visibility]::Collapsed }
        $QuotePanel.Visibility      = [System.Windows.Visibility]::Collapsed
    }

    $t = Get-CurrentTheme
    if ($mode -eq "work") {
        Sync-QuoteBubbleChrome $t
        $activeState = if ($script:lastAgentState) { $script:lastAgentState } else { "working" }
        [void](Apply-WorkVisualStyle $activeState $t)
        Update-WorkTaskLineBudget
        Sync-DetailHoverTimerState
    } else {
        if ($BubbleBorder -and $BrushConv) {
            $BubbleBorder.BorderThickness = [System.Windows.Thickness]::new(2.2)
            try {
                $bgBrush = $BrushConv.ConvertFromString($t.BubbleBg)
                $bdBrush = $BrushConv.ConvertFromString($t.Border)
                $BubbleBorder.BorderBrush = $bdBrush
                if ($Tail) {
                    $Tail.Background      = $bgBrush
                    $Tail.BorderBrush     = $bdBrush
                    $Tail.BorderThickness = [System.Windows.Thickness]::new(1.8)
                }
                if ($TailNear) {
                    $TailNear.Background      = $bgBrush
                    $TailNear.BorderBrush     = $bdBrush
                    $TailNear.BorderThickness = [System.Windows.Thickness]::new(1.5)
                }
                $shColor = $ColorConv.ConvertFromString($t.ShadowColor)
                if ($BubbleShadow)   { $BubbleShadow.Color   = $shColor; $BubbleShadow.Opacity   = 0.26 }
                if ($TailShadow)     { $TailShadow.Color     = $shColor; $TailShadow.Opacity     = 0.25 }
                if ($TailNearShadow) { $TailNearShadow.Color = $shColor; $TailNearShadow.Opacity = 0.23 }
            } catch {}
        }
        if ($mode -eq "deepseek") {
            Sync-DeepSeekFontScale
        } elseif ($mode -eq "claude") {
            if (Get-Command Sync-ClaudeQuotaFontScale -ErrorAction SilentlyContinue) { Sync-ClaudeQuotaFontScale }
        }
        Sync-QuoteBubbleChrome $t
        Sync-BubbleGeometryAndAnchor
    }
}

# ============================================================================
# 8.5. Notification-area tray integration (single process, no companion daemon)
# ============================================================================
$script:NotifyIcon = $null
$script:TrayMenu = $null
$script:TrayIconAsset = $null
$script:TrayIconBitmap = $null
$script:TrayIconHandle = [IntPtr]::Zero
$script:lastTrayTooltipAt = [DateTime]::MinValue
$script:trayWindowHidden = $false

function Sync-AgentPetTopmost([switch]$Force) {
    try {
        if ($script:trayWindowHidden) { return }
        $wantTopmost = ([bool]$Config.Topmost -or [bool]$script:waitingAttentionActive)
        if ($Window.Topmost -ne $wantTopmost) {
            $Window.Topmost = $wantTopmost
        }
        $handle = (New-Object System.Windows.Interop.WindowInteropHelper($Window)).Handle
        if ($handle -ne [IntPtr]::Zero) {
            [AgentPetNative]::EnsureWindowTopmost($handle, $wantTopmost, [bool]$Force)
        }
        if ($script:DetailWindow -and $script:DetailWindow.IsVisible) {
            if ($script:DetailWindow.Topmost -ne $wantTopmost) {
                $script:DetailWindow.Topmost = $wantTopmost
            }
            $dHandle = (New-Object System.Windows.Interop.WindowInteropHelper($script:DetailWindow)).Handle
            if ($dHandle -ne [IntPtr]::Zero) {
                [AgentPetNative]::EnsureWindowTopmost($dHandle, $wantTopmost, [bool]$Force)
            }
        }
    } catch {}
}

function Set-AgentPetWindowVisible([bool]$Visible) {
    try {
        $helper = New-Object System.Windows.Interop.WindowInteropHelper($Window)
        $handle = $helper.Handle
        if ($Visible) {
            [void][AgentPetNative]::ShowWindow($handle, [AgentPetNative]::SW_SHOW)
            $script:trayWindowHidden = $false
            Update-Facing
            Update-Scale
            Sync-AgentPetTopmost -Force
            [void][AgentPetNative]::SetForegroundWindow($handle)
            $Window.Activate()
            Trigger-PetBounce
        } else {
            Close-HoverDetailCard
            Hide-Bubble
            [void][AgentPetNative]::ShowWindow($handle, [AgentPetNative]::SW_HIDE)
            $script:trayWindowHidden = $true
        }
    } catch { Log-Throttled "TrayWindow" "托盘切换窗口失败：$($_.Exception.Message)" 30 }
}

function Set-WaitingWindowAttention([bool]$Active) {
    if ($Active) {
        try {
            if ($script:trayWindowHidden) {
                $handle = (New-Object System.Windows.Interop.WindowInteropHelper($Window)).Handle
                [void][AgentPetNative]::ShowWindow($handle, [AgentPetNative]::SW_SHOWNOACTIVATE)
                $script:trayWindowHidden = $false
            }
            $script:waitingAttentionActive = $true
            Sync-AgentPetTopmost -Force
        } catch { Log-Throttled "WaitingWindow" "显示等待提醒失败：$($_.Exception.Message)" 30 }
    } elseif ($script:waitingAttentionActive) {
        $script:waitingAttentionActive = $false
        Sync-AgentPetTopmost -Force
    }
}

function Get-TrayTooltipText {
    $role = switch ([string]$Config.Character) {
        "dragon"   { "龙娘" }
        "gemini"   { "双子" }
        "deepseek" { "大肥鱼" }
        "zcode"    { "智谱娘" }
        default    { "小克" }
    }
    $summary = "AgentPet | $role"
    try {
        if (Test-Path -LiteralPath $RuntimeStatusPath) {
            $st = Get-Content -LiteralPath $RuntimeStatusPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($st -and $st.state) {
                $src = if ($st.source) { [string]$st.source } else { "Agent" }
                $task = if ($st.task) { [string]$st.task } else { [string]$st.state }
                $summary = "AgentPet | $role | $src $([string]$st.state)：$task"
            } elseif ($st -and $st.activeCount -gt 0) {
                $summary = "AgentPet | $role | $($st.activeCount) 个 Agent 工作中"
            } else {
                $summary = "AgentPet | $role | 空闲"
            }
        }
    } catch {}
    $summary = ($summary -replace "\s+", " ").Trim()
    if ($summary.Length -gt 63) { $summary = $summary.Substring(0, 60) + "..." }
    return $summary
}

function Update-TrayTooltip([switch]$Force) {
    if (-not $script:NotifyIcon) { return }
    $now = [DateTime]::UtcNow
    if (-not $Force -and ($now - $script:lastTrayTooltipAt).TotalSeconds -lt 3) { return }
    $script:lastTrayTooltipAt = $now
    try { $script:NotifyIcon.Text = Get-TrayTooltipText } catch {}
}

function Set-TrayIconForRole {
    if (-not $script:NotifyIcon) { return }
    $roleFile = switch ([string]$Config.Character) {
        "dragon"   { Join-Path $CharDir "dragon-happy.png" }
        "gemini"   { Join-Path $CharDir "gemini-happy.png" }
        "deepseek" { Join-Path $CharDir "deepseek-happy.png" }
        "zcode"    { Join-Path $CharDir "zcode-happy.png" }
        default    { Join-Path $CharDir "claude-happy.png" }
    }
    try {
        if (Test-Path -LiteralPath $roleFile) {
            $source = New-Object System.Drawing.Bitmap($roleFile)
            $minX = $source.Width; $minY = $source.Height; $maxX = -1; $maxY = -1
            for ($y = 0; $y -lt $source.Height; $y++) {
                for ($x = 0; $x -lt $source.Width; $x++) {
                    if ($source.GetPixel($x, $y).A -gt 12) {
                        if ($x -lt $minX) { $minX = $x }; if ($y -lt $minY) { $minY = $y }
                        if ($x -gt $maxX) { $maxX = $x }; if ($y -gt $maxY) { $maxY = $y }
                    }
                }
            }
            if ($maxX -ge $minX -and $maxY -ge $minY) {
                $cropRect = New-Object System.Drawing.Rectangle($minX, $minY, ($maxX - $minX + 1), ($maxY - $minY + 1))
                $crop = $source.Clone($cropRect, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
            } else { $crop = $source.Clone() }
            $thumb = New-Object System.Drawing.Bitmap(32, 32)
            $g = [System.Drawing.Graphics]::FromImage($thumb)
            $g.Clear([System.Drawing.Color]::Transparent)
            $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
            $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
            $pad = 2.0; $box = 32.0 - ($pad * 2.0)
            $scale = [Math]::Min($box / [double]$crop.Width, $box / [double]$crop.Height)
            $drawW = [Math]::Max(1, [int][Math]::Round($crop.Width * $scale))
            $drawH = [Math]::Max(1, [int][Math]::Round($crop.Height * $scale))
            $drawX = [int][Math]::Round((32 - $drawW) / 2.0); $drawY = [int][Math]::Round((32 - $drawH) / 2.0)
            $g.DrawImage($crop, $drawX, $drawY, $drawW, $drawH)
            $g.Dispose(); $crop.Dispose(); $source.Dispose()
            $hIcon = $thumb.GetHicon()
            $icon = [System.Drawing.Icon]::FromHandle($hIcon)
            if ($script:TrayIconAsset) { try { $script:TrayIconAsset.Dispose() } catch {} }
            if ($script:TrayIconBitmap) { try { $script:TrayIconBitmap.Dispose() } catch {} }
            if ($script:TrayIconHandle -ne [IntPtr]::Zero) { try { [AgentPetNative]::DestroyIcon($script:TrayIconHandle) } catch {} }
            $script:TrayIconAsset = $icon
            $script:TrayIconBitmap = $thumb
            $script:TrayIconHandle = $hIcon
            $script:NotifyIcon.Icon = $icon
            return
        }
    } catch { Log-Throttled "TrayIcon" "角色托盘图标加载失败：$($_.Exception.Message)" 60 }
    try {
        $fallback = Join-Path $AssetsDir "claude.ico"
        if (Test-Path -LiteralPath $fallback) { $script:NotifyIcon.Icon = New-Object System.Drawing.Icon($fallback) }
        else { $script:NotifyIcon.Icon = [System.Drawing.SystemIcons]::Application }
    } catch {}
}

# Theme-aware rounded tray menus share their renderer and regular font across all submenus.
if (-not ('AgentPetTrayMenuRenderer' -as [type])) {
    Add-Type -ReferencedAssemblies System.Windows.Forms, System.Drawing, System.Core -TypeDefinition @'
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Windows.Forms;

public sealed class AgentPetTrayMenuRenderer : ToolStripProfessionalRenderer {
    public Color Surface { get; private set; }
    public Color TextColor { get; private set; }
    public Color Accent { get; private set; }
    public Color CheckedFill { get; private set; }
    public Color HoverFill { get; private set; }
    public Color BorderColor { get; private set; }
    public Color DisabledColor { get; private set; }
    public Color DangerColor { get; private set; }
    private readonly Font menuFont = new Font("Microsoft YaHei UI", 10.0f, FontStyle.Regular, GraphicsUnit.Point);
    private readonly Font hintFont = new Font("Microsoft YaHei UI", 9.0f, FontStyle.Regular, GraphicsUnit.Point);
    private readonly HashSet<ToolStrip> attached = new HashSet<ToolStrip>();
    private bool fontDisposed;
    private ToolStrip rootMenu;

    public AgentPetTrayMenuRenderer() {
        RoundedEdges = false;
        DangerColor = Color.FromArgb(196, 62, 82);
    }
    public void SetPalette(Color surface, Color text, Color accent, Color check, Color hover, Color border, Color disabled) {
        Surface=surface; TextColor=text; Accent=accent; CheckedFill=check; HoverFill=hover; BorderColor=border; DisabledColor=disabled;
    }
    private static GraphicsPath Rounded(RectangleF r, float radius) {
        GraphicsPath p=new GraphicsPath(); float d=Math.Min(radius*2,Math.Min(r.Width,r.Height));
        if(d<=1) { p.AddRectangle(r); return p; }
        p.AddArc(r.Left,r.Top,d,d,180,90);p.AddArc(r.Right-d,r.Top,d,d,270,90);
        p.AddArc(r.Right-d,r.Bottom-d,d,d,0,90);p.AddArc(r.Left,r.Bottom-d,d,d,90,90);p.CloseFigure();return p;
    }
    private static void UpdateRegion(ToolStrip strip) {
        if(!(strip is ToolStripDropDown) || strip.Width<10 || strip.Height<10) return;
        using(GraphicsPath path=Rounded(new RectangleF(0,0,strip.Width,strip.Height),10)) {
            Region old=strip.Region; strip.Region=new Region(path); if(old!=null) old.Dispose();
        }
    }
    public void Apply(ToolStrip strip) {
        if(rootMenu==null) rootMenu=strip;
        strip.Renderer=this;strip.BackColor=Surface;strip.ForeColor=TextColor;strip.Font=menuFont;
        strip.Padding=new Padding(6,6,6,6);
        ToolStripDropDownMenu dropdown=strip as ToolStripDropDownMenu;
        if(dropdown!=null) { dropdown.ShowImageMargin=false;dropdown.ShowCheckMargin=false; }
        if(attached.Add(strip)) {
            strip.SizeChanged+=delegate(object sender,EventArgs e){ UpdateRegion((ToolStrip)sender); };
            strip.Disposed+=delegate(object sender,EventArgs e){
                attached.Remove((ToolStrip)sender);
                if(Object.ReferenceEquals(sender,rootMenu) && !fontDisposed) {
                    menuFont.Dispose();
                    hintFont.Dispose();
                    fontDisposed=true;
                }
            };
        }
        strip.MinimumSize = Size.Empty;
        ToolStripMenuItem widestLeaf = null;
        int widestLeafLen = -1;
        foreach(ToolStripItem item in strip.Items) {
            item.Font=menuFont;item.ForeColor=item.Enabled?TextColor:DisabledColor;
            if(!(item is ToolStripSeparator)) {
                // DropDownMenu sizes its viewport without horizontal item padding. Its native arrow lane also fits our check.
                item.Padding=new Padding(0,6,0,6);
                item.Margin=new Padding(0,1,0,1);
                ToolStripMenuItem leaf = item as ToolStripMenuItem;
                if(leaf != null && !leaf.HasDropDownItems && leaf.Available) {
                    if(leaf.ShortcutKeyDisplayString != null && leaf.ShortcutKeyDisplayString.Trim().Length == 0) {
                        leaf.ShortcutKeyDisplayString = "";
                    }
                    int lw = TextRenderer.MeasureText(leaf.Text ?? "", menuFont).Width;
                    if(lw > widestLeafLen) { widestLeafLen = lw; widestLeaf = leaf; }
                }
            }
            ToolStripMenuItem menu=item as ToolStripMenuItem;
            if(menu!=null && menu.HasDropDownItems) Apply(menu.DropDown);
        }
        // Give the root menu a comfortable horizontal breathing room using WinForms' native shortcut lane (suppressed in OnRenderItemText).
        if(Object.ReferenceEquals(strip, rootMenu) && widestLeaf != null && widestLeafLen < 170) {
            widestLeaf.ShortcutKeyDisplayString = new String(' ', Math.Max(4, (195 - widestLeafLen) / 4));
        }
        UpdateRegion(strip);strip.Invalidate();
    }
    protected override void OnRenderToolStripBackground(ToolStripRenderEventArgs e) {
        using(SolidBrush brush=new SolidBrush(Surface)) e.Graphics.FillRectangle(brush,e.AffectedBounds);
    }
    protected override void OnRenderImageMargin(ToolStripRenderEventArgs e) { }
    protected override void OnRenderToolStripBorder(ToolStripRenderEventArgs e) {
        GraphicsState state=e.Graphics.Save();
        try { e.Graphics.SmoothingMode=SmoothingMode.AntiAlias;
            using(GraphicsPath path=Rounded(new RectangleF(.5f,.5f,e.ToolStrip.Width-1,e.ToolStrip.Height-1),10))
            using(Pen pen=new Pen(BorderColor,1)) e.Graphics.DrawPath(pen,path);
        } finally { e.Graphics.Restore(state); }
    }
    protected override void OnRenderMenuItemBackground(ToolStripItemRenderEventArgs e) {
        ToolStripMenuItem menu=e.Item as ToolStripMenuItem;
        bool isChecked=menu!=null && menu.Checked;
        bool active=e.Item.Enabled && e.Item.Selected;
        GraphicsState state=e.Graphics.Save();
        try { e.Graphics.SmoothingMode=SmoothingMode.AntiAlias;
            RectangleF bounds=new RectangleF(1,0,e.Item.Width-2,e.Item.Height-1);
            if(active) {
                using(GraphicsPath path=Rounded(bounds,6))
                using(SolidBrush brush=new SolidBrush(isChecked?CheckedFill:HoverFill)) e.Graphics.FillPath(brush,path);
            }
            if(isChecked && (menu==null || !menu.HasDropDownItems)) {
                float cx=e.Item.Width-13.0f, cy=e.Item.Height/2.0f;
                using(Pen pen=new Pen(e.Item.Enabled?Accent:DisabledColor,1.8f)) {
                    pen.StartCap=LineCap.Round;pen.EndCap=LineCap.Round;pen.LineJoin=LineJoin.Round;
                    e.Graphics.DrawLines(pen,new PointF[]{new PointF(cx-4.2f,cy+0.2f),new PointF(cx-1.2f,cy+3.1f),new PointF(cx+4.3f,cy-3.2f)});
                }
            }
        } finally { e.Graphics.Restore(state); }
    }
    protected override void OnRenderItemCheck(ToolStripItemImageRenderEventArgs e) { }
    protected override void OnRenderItemText(ToolStripItemTextRenderEventArgs e) {
        ToolStripMenuItem item=e.Item as ToolStripMenuItem;
        if(item != null && !String.IsNullOrEmpty(item.ShortcutKeyDisplayString) && e.Text == item.ShortcutKeyDisplayString && item.ShortcutKeyDisplayString.Trim().Length == 0) {
            return;
        }
        bool isDanger = (item != null && String.Equals(Convert.ToString(item.Tag), "DangerItem", StringComparison.Ordinal));
        e.TextColor = !e.Item.Enabled ? DisabledColor : (isDanger ? DangerColor : (e.Item.Selected ? Accent : TextColor));
        string hint = item != null ? item.AccessibleDescription : null;
        int rightReserve = 26;
        if(!String.IsNullOrEmpty(hint)) {
            Size hintSz = TextRenderer.MeasureText(e.Graphics, hint, hintFont, Size.Empty, TextFormatFlags.NoPadding);
            int rightEdge = e.Item.Width - ((item != null && item.Checked && !item.HasDropDownItems) ? 26 : 24);
            int hx = Math.Max(e.TextRectangle.X + 8, rightEdge - hintSz.Width);
            int hy = Math.Max(0, (e.Item.Height - hintSz.Height) / 2);
            Color hintColor = !e.Item.Enabled ? DisabledColor : (e.Item.Selected ? Accent : DisabledColor);
            TextRenderer.DrawText(e.Graphics, hint, hintFont, new Rectangle(hx, hy, hintSz.Width + 2, hintSz.Height + 2), hintColor, TextFormatFlags.NoPadding | TextFormatFlags.SingleLine);
            rightReserve = Math.Max(rightReserve, e.Item.Width - hx + 10);
        }
        Rectangle r=e.TextRectangle;
        r.Y = Math.Max(0, (e.Item.Height - r.Height) / 2);
        r.Width=Math.Min(r.Width,Math.Max(1,e.Item.Width-r.X-rightReserve));
        e.TextRectangle=r;
        base.OnRenderItemText(e);
    }
    protected override void OnRenderArrow(ToolStripArrowRenderEventArgs e) {
        e.ArrowColor=!e.Item.Enabled?DisabledColor:(e.Item.Selected?Accent:DisabledColor);base.OnRenderArrow(e);
    }
    protected override void OnRenderSeparator(ToolStripSeparatorRenderEventArgs e) {
        int y=e.Item.Height/2;
        using(Pen pen=new Pen(BorderColor,1)) e.Graphics.DrawLine(pen,8,y,e.Item.Width-8,y);
    }
}
'@
}

function ConvertTo-AgentPetTrayColor([string]$Value) {
    $c = [System.Windows.Media.ColorConverter]::ConvertFromString($Value)
    return [System.Drawing.Color]::FromArgb(255, [int]$c.R, [int]$c.G, [int]$c.B)
}

function Update-TrayMenuTheme {
    if (-not $script:TrayMenu) { return }
    try {
        $t = Get-CurrentTheme
        $renderer = $script:TrayMenu.Renderer
        if (-not ($renderer -is [AgentPetTrayMenuRenderer])) { $renderer = New-Object AgentPetTrayMenuRenderer }
        $renderer.SetPalette(
            (ConvertTo-AgentPetTrayColor $t.BubbleBg),
            (ConvertTo-AgentPetTrayColor $t.BodyText),
            (ConvertTo-AgentPetTrayColor $t.Accent),
            (ConvertTo-AgentPetTrayColor $t.HoverBg),
            (ConvertTo-AgentPetTrayColor $t.BadgeBg),
            (ConvertTo-AgentPetTrayColor $t.HeaderDivider),
            (ConvertTo-AgentPetTrayColor $t.MutedText)
        )
        $renderer.Apply($script:TrayMenu)
    } catch { Log-Throttled 'TrayMenuTheme' "Tray menu styling failed: $($_.Exception.Message)" 30 }
}


function Initialize-TrayIcon {
    Write-PetLog "Tray initialization requested (enabled=$([bool]$Config.TrayEnabled))."
    if ($null -ne $script:NotifyIcon -or -not [bool]$Config.TrayEnabled) { return }
    try {
        $script:NotifyIcon = New-Object System.Windows.Forms.NotifyIcon
        Set-TrayIconForRole
        $script:NotifyIcon.Visible = $true
        $script:NotifyIcon.Text = Get-TrayTooltipText

        $menu = New-Object System.Windows.Forms.ContextMenuStrip

        # 1. Pet visibility (single smart toggle) & Bubble Board
        $toggleVis = New-Object System.Windows.Forms.ToolStripMenuItem("隐藏桌宠")
        $toggleVis.AccessibleDescription = "显示中"
        [void]$menu.Items.Add($toggleVis)

        $bubble = New-Object System.Windows.Forms.ToolStripMenuItem("气泡看板")
        $work = New-Object System.Windows.Forms.ToolStripMenuItem("Agent 工作状态")
        $quota = New-Object System.Windows.Forms.ToolStripMenuItem("Codex 额度")
        $claudeQuota = New-Object System.Windows.Forms.ToolStripMenuItem("Claude 额度")
        $deepseek = New-Object System.Windows.Forms.ToolStripMenuItem("DeepSeek 余额")
        $quote = New-Object System.Windows.Forms.ToolStripMenuItem("随机台词")
        $bubbleHide = New-Object System.Windows.Forms.ToolStripMenuItem("隐藏气泡")

        $bubbleDefault = New-Object System.Windows.Forms.ToolStripMenuItem("默认面板")
        $defQuota = New-Object System.Windows.Forms.ToolStripMenuItem("Codex 额度")
        $defClaude = New-Object System.Windows.Forms.ToolStripMenuItem("Claude 额度")
        $defDeepseek = New-Object System.Windows.Forms.ToolStripMenuItem("DeepSeek 余额")
        $defQuote = New-Object System.Windows.Forms.ToolStripMenuItem("随机台词")
        [void]$bubbleDefault.DropDownItems.Add($defQuota); [void]$bubbleDefault.DropDownItems.Add($defClaude); [void]$bubbleDefault.DropDownItems.Add($defDeepseek); [void]$bubbleDefault.DropDownItems.Add($defQuote)

        $stampStyleMenu = New-Object System.Windows.Forms.ToolStripMenuItem("印章风格")
        $stampEmbossedItem = New-Object System.Windows.Forms.ToolStripMenuItem("精致压纹")
        $stampEmbossedItem.Tag = "embossed"
        $stampLineartItem = New-Object System.Windows.Forms.ToolStripMenuItem("简笔画压纹")
        $stampLineartItem.Tag = "lineart"
        [void]$stampStyleMenu.DropDownItems.Add($stampEmbossedItem)
        [void]$stampStyleMenu.DropDownItems.Add($stampLineartItem)

        $openAgentItem = New-Object System.Windows.Forms.ToolStripMenuItem("点击气泡打开对应 Agent")
        $openAgentItem.ToolTipText = "等待回答、等待确认或任务完成时，点击工作气泡切到对应窗口"
        $openAgentItem.CheckOnClick = $true
        $openAgentItem.Checked = ($Config.ClickBubbleOpensAgent -ne $false)
        $openAgentItem.Add_Click({
            param($sender, $e)
            $Config.ClickBubbleOpensAgent = [bool]$sender.Checked
            Save-Config
        })

        [void]$bubble.DropDownItems.Add($work); [void]$bubble.DropDownItems.Add($quota); [void]$bubble.DropDownItems.Add($claudeQuota); [void]$bubble.DropDownItems.Add($deepseek); [void]$bubble.DropDownItems.Add($quote)
        [void]$bubble.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator)); [void]$bubble.DropDownItems.Add($bubbleHide)
        [void]$bubble.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
        [void]$bubble.DropDownItems.Add($bubbleDefault)
        [void]$bubble.DropDownItems.Add($stampStyleMenu)
        [void]$bubble.DropDownItems.Add($openAgentItem)
        [void]$menu.Items.Add($bubble)
        [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

        # 2. Broadcast & Alerts
        $broadcast = New-Object System.Windows.Forms.ToolStripMenuItem("状态播报")
        $broadcast.AccessibleDescription = "播报中"
        $pause10 = New-Object System.Windows.Forms.ToolStripMenuItem("暂停 10 分钟")
        $pause30 = New-Object System.Windows.Forms.ToolStripMenuItem("暂停 30 分钟")
        $resume = New-Object System.Windows.Forms.ToolStripMenuItem("立即恢复播报")
        [void]$broadcast.DropDownItems.Add($pause10); [void]$broadcast.DropDownItems.Add($pause30); [void]$broadcast.DropDownItems.Add($resume)
        [void]$menu.Items.Add($broadcast)

        $trayTaskCompleteMenu = New-Object System.Windows.Forms.ToolStripMenuItem("提醒设置")
        $trayTaskCompleteMenu.AccessibleDescription = "已开启"
        $trayTaskSoundItem = New-Object System.Windows.Forms.ToolStripMenuItem("任务完成声音提醒")
        $trayTaskSoundItem.CheckOnClick = $true
        $trayTaskSoundItem.Checked = ($Config.TaskCompleteSoundEnabled -ne $false)

        $trayTaskSourcesMenu = New-Object System.Windows.Forms.ToolStripMenuItem("提醒来源")
        $trayAgCompleteItem = New-Object System.Windows.Forms.ToolStripMenuItem("Antigravity")
        $trayAgCompleteItem.CheckOnClick = $true
        $trayAgCompleteItem.Checked = [bool]$Config.AntigravityTranscriptCompleteEnabled
        $trayCodexCompleteItem = New-Object System.Windows.Forms.ToolStripMenuItem("Codex")
        $trayCodexCompleteItem.CheckOnClick = $true
        $trayCodexCompleteItem.Checked = ($Config.CodexTaskCompleteEnabled -ne $false)
        $trayDshCompleteItem = New-Object System.Windows.Forms.ToolStripMenuItem("DSH")
        $trayDshCompleteItem.CheckOnClick = $true
        $trayDshCompleteItem.Checked = ($Config.DshTaskCompleteEnabled -ne $false)
        $trayClaudeCompleteItem = New-Object System.Windows.Forms.ToolStripMenuItem("Claude Code")
        $trayClaudeCompleteItem.CheckOnClick = $true
        $trayClaudeCompleteItem.Checked = ($Config.ClaudeTaskCompleteEnabled -ne $false)
        [void]$trayTaskSourcesMenu.DropDownItems.Add($trayAgCompleteItem)
        [void]$trayTaskSourcesMenu.DropDownItems.Add($trayCodexCompleteItem)
        [void]$trayTaskSourcesMenu.DropDownItems.Add($trayDshCompleteItem)
        [void]$trayTaskSourcesMenu.DropDownItems.Add($trayClaudeCompleteItem)

        $trayMuteHiddenItem = New-Object System.Windows.Forms.ToolStripMenuItem("隐藏气泡/桌宠时静音")
        $trayMuteHiddenItem.CheckOnClick = $true
        $trayMuteHiddenItem.Checked = ($Config.MuteTaskSoundWhenHidden -ne $false)
        $trayQuietEnableItem = New-Object System.Windows.Forms.ToolStripMenuItem("启用免打扰时段静音")
        $trayQuietEnableItem.CheckOnClick = $true
        $trayQuietEnableItem.Checked = [bool]$Config.QuietHoursEnabled
        $trayQuietPresetsMenu = New-Object System.Windows.Forms.ToolStripMenuItem("免打扰时段")
        $quietPresetDefs = @(
            @{ Label = "夜间 (23:00–08:00)"; Tag = "23:00-08:00" },
            @{ Label = "晚睡 (00:00–09:00)"; Tag = "00:00-09:00" },
            @{ Label = "早睡 (22:00–07:00)"; Tag = "22:00-07:00" },
            @{ Label = "午休 (12:30–14:00)"; Tag = "12:30-14:00" }
        )
        foreach ($qp in $quietPresetDefs) {
            $qpItem = New-Object System.Windows.Forms.ToolStripMenuItem($qp.Label)
            $qpItem.Tag = $qp.Tag
            $qpItem.Add_Click({
                param($sender, $e)
                Set-QuietHoursPreset ([string]$sender.Tag)
            })
            [void]$trayQuietPresetsMenu.DropDownItems.Add($qpItem)
        }
        $trayPreviewSoundItem = New-Object System.Windows.Forms.ToolStripMenuItem("试听完成提示音")
        $trayLowBalItem = New-Object System.Windows.Forms.ToolStripMenuItem("DeepSeek 余额过低提醒")
        $trayLowBalItem.CheckOnClick = $true
        $trayLowBalItem.Checked = ($Config.LowBalanceAlertEnabled -ne $false)

        [void]$trayTaskCompleteMenu.DropDownItems.Add($trayTaskSoundItem)
        [void]$trayTaskCompleteMenu.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
        [void]$trayTaskCompleteMenu.DropDownItems.Add($trayTaskSourcesMenu)
        [void]$trayTaskCompleteMenu.DropDownItems.Add($trayMuteHiddenItem)
        [void]$trayTaskCompleteMenu.DropDownItems.Add($trayQuietEnableItem)
        [void]$trayTaskCompleteMenu.DropDownItems.Add($trayQuietPresetsMenu)
        [void]$trayTaskCompleteMenu.DropDownItems.Add($trayPreviewSoundItem)
        [void]$trayTaskCompleteMenu.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
        [void]$trayTaskCompleteMenu.DropDownItems.Add($trayLowBalItem)
        [void]$menu.Items.Add($trayTaskCompleteMenu)
        [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

        # 3. Everyday toggles, Quotas & Character
        $trayHoverDetailItem = New-Object System.Windows.Forms.ToolStripMenuItem("悬停详情")
        $trayHoverDetailItem.CheckOnClick = $true
        $trayHoverDetailItem.Checked = [bool]$Config.HoverDetailsEnabled
        $script:TrayHoverDetailMenuItem = $trayHoverDetailItem
        [void]$menu.Items.Add($trayHoverDetailItem)
        $trayViewTaskDetail = New-Object System.Windows.Forms.ToolStripMenuItem("查看任务详情")
        $trayViewTaskDetail.Available = $false
        $trayViewTaskDetail.Add_Click({
            [void]$Window.Dispatcher.BeginInvoke([System.Windows.Threading.DispatcherPriority]::ContextIdle,
                [Action]{ Show-TaskDetailFromMenu -Keyboard })
        })
        [void]$menu.Items.Add($trayViewTaskDetail)

        $trayQuotaDisplayMenu = New-Object System.Windows.Forms.ToolStripMenuItem("额度显示")
        $trayCodexEnableItem = New-Object System.Windows.Forms.ToolStripMenuItem("Codex 额度")
        $trayCodexEnableItem.CheckOnClick = $true
        $trayCodexEnableItem.Checked = ($Config.CodexQuotaEnabled -ne $false)
        $trayClaudeEnableItem = New-Object System.Windows.Forms.ToolStripMenuItem("Claude 额度")
        $trayClaudeEnableItem.CheckOnClick = $true
        $trayClaudeEnableItem.Checked = ($Config.ClaudeQuotaEnabled -ne $false)
        $trayDshEnableItem = New-Object System.Windows.Forms.ToolStripMenuItem("DeepSeek 余额")
        $trayDshEnableItem.CheckOnClick = $true
        $trayDshEnableItem.Checked = ($Config.DeepSeekBalanceEnabled -ne $false)

        [void]$trayQuotaDisplayMenu.DropDownItems.Add($trayCodexEnableItem)
        [void]$trayQuotaDisplayMenu.DropDownItems.Add($trayClaudeEnableItem)
        [void]$trayQuotaDisplayMenu.DropDownItems.Add($trayDshEnableItem)
        [void]$menu.Items.Add($trayQuotaDisplayMenu)

        $roles = New-Object System.Windows.Forms.ToolStripMenuItem("切换角色")
        foreach ($role in $script:CharacterRoster) {
            $item = New-Object System.Windows.Forms.ToolStripMenuItem($role.Label)
            $item.Tag = $role.Key
            $item.Checked = ([string]$role.Key -eq [string]$Config.Character)
            $item.Add_Click({
                param($sender, $e)
                $Config.Character = [string]$sender.Tag
                Save-Config; Update-Theme
                $pose = if ($Config.Pose -and $Config.Pose -ne "auto") { [string]$Config.Pose } else { "happy" }
                Set-PetSprite $pose; Set-TrayIconForRole; Update-TrayTooltip -Force
                Sync-CharacterMenuChecks
            })
            [void]$roles.DropDownItems.Add($item)
        }
        [void]$menu.Items.Add($roles)
        [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))

        # 4. Position, Full Menu & Low-frequency System Settings
        $reset = New-Object System.Windows.Forms.ToolStripMenuItem("重置位置到右下角")
        $full = New-Object System.Windows.Forms.ToolStripMenuItem("打开完整菜单")
        $systemMenu = New-Object System.Windows.Forms.ToolStripMenuItem("系统设置")
        $autoStartItem = New-Object System.Windows.Forms.ToolStripMenuItem("开机自启")
        $autoStartItem.CheckOnClick = $true
        $autoStartItem.Checked = (Get-AutoStartEnabled)
        $startHiddenItem = New-Object System.Windows.Forms.ToolStripMenuItem("启动时隐藏桌宠")
        $startHiddenItem.CheckOnClick = $true
        $startHiddenItem.Checked = [bool]$Config.StartHidden
        $checkUpdateItem = New-Object System.Windows.Forms.ToolStripMenuItem("检查更新...")
        [void]$systemMenu.DropDownItems.Add($autoStartItem)
        [void]$systemMenu.DropDownItems.Add($startHiddenItem)
        [void]$systemMenu.DropDownItems.Add((New-Object System.Windows.Forms.ToolStripSeparator))
        [void]$systemMenu.DropDownItems.Add($checkUpdateItem)
        [void]$menu.Items.Add($reset); [void]$menu.Items.Add($full); [void]$menu.Items.Add($systemMenu)
        [void]$menu.Items.Add((New-Object System.Windows.Forms.ToolStripSeparator))
        $exit = New-Object System.Windows.Forms.ToolStripMenuItem("退出 AgentPet")
        $exit.Tag = "DangerItem"
        [void]$menu.Items.Add($exit)

        $toggleVis.Add_Click({ Set-AgentPetWindowVisible ([bool]$script:trayWindowHidden) })
        $work.Add_Click({ $script:manualBubbleHidden = $false; Set-AgentPetWindowVisible $true; if ($script:agentBusy -and $script:lastWorkStatusObj -and $script:MonitorProc -and -not $script:MonitorProc.HasExited -and [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - $script:lastStatusHeartbeatMs -lt 35000) { Set-ActiveBubblePanel "work"; Show-Bubble 0 -Force } else { Set-ActiveBubblePanel (Get-ValidDefaultBubbleMode); Show-Bubble 5.5 -Force } })
        $quota.Add_Click({ Set-AgentPetWindowVisible $true; Start-UserBubbleInspection "quota" })
        $claudeQuota.Add_Click({ Set-AgentPetWindowVisible $true; Start-UserBubbleInspection "claude" })
        $deepseek.Add_Click({ Set-AgentPetWindowVisible $true; Start-UserBubbleInspection "deepseek" })
        $quote.Add_Click({ Set-AgentPetWindowVisible $true; Show-TemporaryQuoteBubble $Config.Character 5.5 })
        $defQuota.Add_Click({ $Config.BubbleMode = "quota"; Save-Config; if (-not $script:agentBusy) { Set-ActiveBubblePanel "quota" } })
        $defClaude.Add_Click({ $Config.BubbleMode = "claude"; Save-Config; if (-not $script:agentBusy) { Set-ActiveBubblePanel "claude"; Request-ClaudeQuotaRefresh } })
        $defDeepseek.Add_Click({ $Config.BubbleMode = "deepseek"; Save-Config; if (-not $script:agentBusy) { Set-ActiveBubblePanel "deepseek"; Request-BalanceRefresh } })
        $defQuote.Add_Click({ $Config.BubbleMode = "quote"; Save-Config; if (-not $script:agentBusy) { Set-ActiveBubblePanel "quote" } })
        $stampEmbossedItem.Add_Click({ param($sender, $e); Set-QuotaStampStyle ([string]$sender.Tag) -Preview })
        $stampLineartItem.Add_Click({ param($sender, $e); Set-QuotaStampStyle ([string]$sender.Tag) -Preview })
        $bubbleHide.Add_Click({ $script:manualBubbleHidden = $true; Hide-Bubble })
        $pause10.Add_Click({ $Config.PauseMonitorUntil = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + 600000; Apply-AgentStatus @{ state = "idle" }; Save-Config; Update-TrayTooltip -Force })
        $pause30.Add_Click({ $Config.PauseMonitorUntil = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + 1800000; Apply-AgentStatus @{ state = "idle" }; Save-Config; Update-TrayTooltip -Force })
        $resume.Add_Click({ $Config.PauseMonitorUntil = 0; Save-Config; Update-TrayTooltip -Force })
        $trayTaskSoundItem.Add_Click({
            param($sender, $e)
            $Config.TaskCompleteSoundEnabled = [bool]$sender.Checked
            Save-Config
            Sync-WpfTaskCompleteMenu
        })
        $trayAgCompleteItem.Add_Click({
            param($sender, $e)
            $Config.AntigravityTranscriptCompleteEnabled = [bool]$sender.Checked
            Save-Config
            Sync-WpfTaskCompleteMenu
        })
        $trayCodexCompleteItem.Add_Click({
            param($sender, $e)
            $Config.CodexTaskCompleteEnabled = [bool]$sender.Checked
            Save-Config
            Sync-WpfTaskCompleteMenu
        })
        $trayDshCompleteItem.Add_Click({
            param($sender, $e)
            $Config.DshTaskCompleteEnabled = [bool]$sender.Checked
            Save-Config
            Sync-WpfTaskCompleteMenu
        })
        $trayClaudeCompleteItem.Add_Click({
            param($sender, $e)
            $Config.ClaudeTaskCompleteEnabled = [bool]$sender.Checked
            Save-Config
            Sync-WpfTaskCompleteMenu
        })
        $trayMuteHiddenItem.Add_Click({
            param($sender, $e)
            $Config.MuteTaskSoundWhenHidden = [bool]$sender.Checked
            Save-Config
            Sync-WpfTaskCompleteMenu
        })
        $trayQuietEnableItem.Add_Click({
            param($sender, $e)
            $Config.QuietHoursEnabled = [bool]$sender.Checked
            Save-Config
            Sync-WpfTaskCompleteMenu
        })
        $trayPreviewSoundItem.Add_Click({
            [void](Play-TaskCompleteSound -Preview)
        })
        $reset.Add_Click({
            $wa = [System.Windows.SystemParameters]::WorkArea
            $Window.Left = $wa.Right - $Window.Width - 28; $Window.Top = $wa.Bottom - $Window.Height - 16
            $Config.Left = $Window.Left; $Config.Top = $Window.Top; Save-Config; Update-Facing
        })
        $full.Add_Click({ Set-AgentPetWindowVisible $true; if ($Window.ContextMenu) { $Window.ContextMenu.PlacementTarget = $PetImage; $Window.ContextMenu.IsOpen = $true } })
        $trayHoverDetailItem.Add_Click({
            param($sender, $e)
            Set-HoverDetailsEnabled ([bool]$sender.Checked)
        })
        $trayLowBalItem.Add_Click({
            param($sender, $e)
            $Config.LowBalanceAlertEnabled = [bool]$sender.Checked
            Save-Config
            if ($Config.LowBalanceAlertEnabled) {
                $script:lowBalanceAlertArmed = $false          # 强制重新武装
                if ($script:lastBalanceObject -and $script:lastBalanceObject.status -eq "ok") {
                    # 用最近一次有效余额立即判定（$script:lastBalanceObject 在 Apply-BalanceObject:1607 保存）
                    Check-LowBalanceAlert $script:lastBalanceObject
                } else {
                    Request-BalanceRefresh                      # 没有有效数据 → 先刷新，等数据回来再判定
                }
            }
        })
        $trayCodexEnableItem.Add_Click({
            param($sender, $e)
            $Config.CodexQuotaEnabled = [bool]$sender.Checked
            if (-not $Config.CodexQuotaEnabled) {
                Apply-QuotaObject @{ok=$false}
                $script:lastQuotaMtime = [IO.File]::GetLastWriteTimeUtc($RuntimeQuotaPath)
            }
            Ensure-ValidDefaultBubbleMode
            Save-Config
            Sync-QuotaDisplayMenus
            if ($Config.CodexQuotaEnabled) { Request-QuotaRefresh }
        })
        $trayClaudeEnableItem.Add_Click({
            param($sender, $e)
            $Config.ClaudeQuotaEnabled = [bool]$sender.Checked
            Ensure-ValidDefaultBubbleMode
            Save-Config
            Sync-QuotaDisplayMenus
            Request-ClaudeQuotaRefresh
        })
        $trayDshEnableItem.Add_Click({
            param($sender, $e)
            $Config.DeepSeekBalanceEnabled = [bool]$sender.Checked
            if (-not $Config.DeepSeekBalanceEnabled) {
                $script:lastBalanceObject = $null
                $script:balanceRequestTimeout = $null
                $script:balanceRequestStartedMs = 0
                Read-InitialBalanceSnapshot
            }
            Ensure-ValidDefaultBubbleMode
            Save-Config
            Sync-QuotaDisplayMenus
            if ($Config.DeepSeekBalanceEnabled) { Request-BalanceRefresh }
        })
        $startHiddenItem.Add_Click({
            param($sender, $e)
            $Config.StartHidden = [bool]$sender.Checked
            Save-Config
        })
        $autoStartItem.Add_Click({
            param($sender, $e)
            [void](Set-AutoStartEnabled ([bool]$sender.Checked))
            $sender.Checked = (Get-AutoStartEnabled)
        })
        $checkUpdateItem.Add_Click({
            [void]$Window.Dispatcher.BeginInvoke([System.Windows.Threading.DispatcherPriority]::ContextIdle,
                [Action]{ Invoke-CheckForUpdates })
        })
        $exit.Add_Click({ Request-AgentPetExit })
        $script:NotifyIcon.Add_DoubleClick({ Set-AgentPetWindowVisible $true })
        $menu.Tag = @{
            ToggleVisible    = $toggleVis
            BubbleMenu       = $bubble
            BubbleDefault    = $bubbleDefault
            OpenAgent        = $openAgentItem
            QuotaItem        = $quota
            ClaudeItem       = $claudeQuota
            DeepSeekItem     = $deepseek
            DefQuota         = $defQuota
            DefClaude        = $defClaude
            DefDeepseek      = $defDeepseek
            DefQuote         = $defQuote
            StampStyleMenu   = $stampStyleMenu
            StampEmbossed    = $stampEmbossedItem
            StampLineart     = $stampLineartItem
            BubbleHide       = $bubbleHide
            HoverDetail      = $trayHoverDetailItem
            ViewTaskDetail   = $trayViewTaskDetail
            LowBal           = $trayLowBalItem
            QuotaDisplayMenu = $trayQuotaDisplayMenu
            CodexEnable      = $trayCodexEnableItem
            ClaudeEnable     = $trayClaudeEnableItem
            DshEnable        = $trayDshEnableItem
            SystemMenu       = $systemMenu
            ResetPos         = $reset
            FullMenu         = $full
            StartHidden      = $startHiddenItem
            AutoStart        = $autoStartItem
            CheckUpdate      = $checkUpdateItem
            ExitItem         = $exit
            Broadcast        = $broadcast
            TaskCompleteMenu = $trayTaskCompleteMenu
            TaskSound        = $trayTaskSoundItem
            TaskSourcesMenu  = $trayTaskSourcesMenu
            AgComplete       = $trayAgCompleteItem
            CodexComplete    = $trayCodexCompleteItem
            DshComplete      = $trayDshCompleteItem
            ClaudeComplete   = $trayClaudeCompleteItem
            MuteHidden       = $trayMuteHiddenItem
            QuietEnable      = $trayQuietEnableItem
            QuietPresets     = $trayQuietPresetsMenu
            Roles            = $roles
        }
        $menu.Add_Opening({
            param($sender, $e)
            $m = $sender.Tag
            Update-TrayTooltip -Force
            $m.DefQuota.Checked    = ($Config.BubbleMode -eq "quota")
            $m.DefClaude.Checked   = ($Config.BubbleMode -eq "claude")
            $m.DefDeepseek.Checked = ($Config.BubbleMode -eq "deepseek")
            $m.DefQuote.Checked    = ($Config.BubbleMode -eq "quote")
            if ($m.BubbleDefault) {
                $m.BubbleDefault.AccessibleDescription = switch ([string]$Config.BubbleMode) {
                    "claude"   { "Claude" }
                    "deepseek" { "DeepSeek" }
                    "quote"    { "台词" }
                    default    { "Codex" }
                }
            }
            Sync-QuotaStampStyleMenuChecks
            if ($m.StampStyleMenu) {
                $m.StampStyleMenu.AccessibleDescription = if ([string]$Config.QuotaStampStyle -eq "lineart") { "简笔画" } else { "精致" }
            }
            if ($m.OpenAgent) { $m.OpenAgent.Checked = ($Config.ClickBubbleOpensAgent -ne $false) }
            if ($m.ToggleVisible) {
                if ($script:trayWindowHidden) {
                    $m.ToggleVisible.Text = "显示桌宠"
                    $m.ToggleVisible.AccessibleDescription = "已隐藏"
                } else {
                    $m.ToggleVisible.Text = "隐藏桌宠"
                    $m.ToggleVisible.AccessibleDescription = "显示中"
                }
            }
            $m.BubbleHide.Checked  = [bool]$script:manualBubbleHidden
            $taskSoundOn = ($Config.TaskCompleteSoundEnabled -ne $false)
            $m.TaskSound.Checked   = $taskSoundOn
            $agOn = [bool]$Config.AntigravityTranscriptCompleteEnabled
            $cxOn = ($Config.CodexTaskCompleteEnabled -ne $false)
            $dsOn = ($Config.DshTaskCompleteEnabled -ne $false)
            $clOn = ($Config.ClaudeTaskCompleteEnabled -ne $false)
            $m.AgComplete.Checked  = $agOn
            if ($m.CodexComplete)  { $m.CodexComplete.Checked  = $cxOn }
            if ($m.DshComplete)    { $m.DshComplete.Checked    = $dsOn }
            if ($m.ClaudeComplete) { $m.ClaudeComplete.Checked = $clOn }
            $srcCount = ([int]$agOn) + ([int]$cxOn) + ([int]$dsOn) + ([int]$clOn)
            $m.MuteHidden.Checked  = ($Config.MuteTaskSoundWhenHidden -ne $false)
            $m.QuietEnable.Checked = [bool]$Config.QuietHoursEnabled
            if ($m.TaskSourcesMenu) {
                $m.TaskSourcesMenu.Enabled = $taskSoundOn
                $m.TaskSourcesMenu.AccessibleDescription = "$srcCount/4"
            }
            $m.MuteHidden.Enabled   = $taskSoundOn
            $m.QuietEnable.Enabled  = $taskSoundOn
            $m.QuietPresets.Enabled = $taskSoundOn
            $qStart = if ($Config.QuietHoursStart) { [string]$Config.QuietHoursStart } else { "23:00" }
            $qEnd = if ($Config.QuietHoursEnd) { [string]$Config.QuietHoursEnd } else { "08:00" }
            $inQuiet = ([bool]$Config.QuietHoursEnabled -and (Test-InQuietHours ([datetime]::Now) $qStart $qEnd))
            $m.QuietPresets.Text = "免打扰时段"
            $m.QuietPresets.AccessibleDescription = "$qStart–$qEnd"
            $m.TaskCompleteMenu.Text = "提醒设置"
            $m.TaskCompleteMenu.AccessibleDescription = if (-not $taskSoundOn) {
                "已关闭"
            } elseif ($inQuiet) {
                "免打扰"
            } else {
                "已开启"
            }
            $curPresetKey = "$qStart-$qEnd"
            foreach ($qpItem in $m.QuietPresets.DropDownItems) {
                if ($qpItem.Tag) { $qpItem.Checked = ([string]$qpItem.Tag -eq $curPresetKey) }
            }
            $m.HoverDetail.Checked = [bool]$Config.HoverDetailsEnabled
            $m.ViewTaskDetail.Available = (Test-TaskDetailAvailable)
            $m.LowBal.Checked      = ($Config.LowBalanceAlertEnabled -ne $false)
            $qCodex = ($Config.CodexQuotaEnabled -ne $false)
            $qClaude = ($Config.ClaudeQuotaEnabled -ne $false)
            $qDsh = ($Config.DeepSeekBalanceEnabled -ne $false)
            if ($m.CodexEnable)  { $m.CodexEnable.Checked  = $qCodex }
            if ($m.ClaudeEnable) { $m.ClaudeEnable.Checked = $qClaude }
            $m.DshEnable.Checked   = $qDsh
            if ($m.QuotaDisplayMenu) {
                $qCount = ([int]$qCodex) + ([int]$qClaude) + ([int]$qDsh)
                $m.QuotaDisplayMenu.AccessibleDescription = "$qCount/3"
            }
            Sync-QuotaDisplayMenus
            $m.StartHidden.Checked = [bool]$Config.StartHidden
            if ($m.AutoStart)    { $m.AutoStart.Checked = (Get-AutoStartEnabled) }
            $pauseUntil = if ($null -ne $Config.PauseMonitorUntil) { [long]$Config.PauseMonitorUntil } else { 0 }
            $remain = if ($pauseUntil -gt [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) { [int][Math]::Ceiling(($pauseUntil - [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) / 60000.0) } else { 0 }
            $m.Broadcast.Text = "状态播报"
            $m.Broadcast.AccessibleDescription = if ($remain -gt 0) { "暂停 ${remain}分" } else { "播报中" }
            $curRoleLabel = ""
            foreach ($roleItem in $m.Roles.DropDownItems) {
                if ($roleItem.Tag) {
                    $isCur = ([string]$roleItem.Tag -eq [string]$Config.Character)
                    $roleItem.Checked = $isCur
                    if ($isCur) { $curRoleLabel = ([string]$roleItem.Text -split '[\s(（]')[0] }
                }
            }
            $m.Roles.AccessibleDescription = $curRoleLabel
            Update-TrayMenuTheme
        })
        $script:TrayMenu = $menu
        Sync-QuotaStampStyleMenuChecks
        Sync-QuotaDisplayMenus
        Update-TrayMenuTheme
        $script:NotifyIcon.ContextMenuStrip = $menu
        Write-PetLog "Tray icon initialized successfully."
    } catch {
        Log-Throttled "TrayInit" "托盘初始化失败：$($_.Exception.Message)" 60
        try { if ($script:NotifyIcon) { $script:NotifyIcon.Dispose() } } catch {}
        $script:NotifyIcon = $null
    }
}

function Request-AgentPetExit {
    try {
        if ($script:NotifyIcon) { $script:NotifyIcon.Visible = $false; $script:NotifyIcon.Dispose(); $script:NotifyIcon = $null; Write-PetLog "Tray icon disposed by exit request." }
        if ($Window) { $Window.Close() }
    } catch { Log-Throttled "TrayExit" "托盘退出失败：$($_.Exception.Message)" 30 }
}

# ============================================================================
# 9. Codex Quota Formatting, Reset Countdown & Semantic Colors
# ============================================================================
$script:lastShortRemaining = $null
$script:lastWeekRemaining  = $null
$script:lastQuotaObject    = $null
$script:showProResetRow      = $false
$script:resetCardCount     = $null
$script:refreshingUntil    = [DateTime]::MinValue

function Format-ResetCountdown([long]$resetsAtEpoch) {
    if ($resetsAtEpoch -le 0) { return "实时同步中" }
    $nowEpoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $diffSec = $resetsAtEpoch - $nowEpoch
    if ($diffSec -le 0) {
        return "已重置"
    }
    $span = [TimeSpan]::FromSeconds($diffSec)
    if ($span.TotalMinutes -lt 1) {
        return "即将重置"
    } elseif ($span.TotalHours -lt 1) {
        return "$([int][Math]::Ceiling($span.TotalMinutes))分钟后重置"
    } elseif ($span.TotalHours -lt 24) {
        $h = [int][Math]::Floor($span.TotalHours)
        $m = $span.Minutes
        if ($m -gt 0) { return "${h}小时${m}分后重置" }
        return "${h}小时后重置"
    } else {
        $localReset = [DateTimeOffset]::FromUnixTimeSeconds($resetsAtEpoch).LocalDateTime
        $nowLocal = [DateTime]::Now
        if ($localReset.Date -eq $nowLocal.Date.AddDays(1)) {
            return "明天 $($localReset.ToString('HH:mm')) 重置"
        }
        return "$($localReset.ToString('MM-dd HH:mm')) 重置"
    }
}

function Update-QuotaColors {
    $t = Get-CurrentTheme
    $normalBar = $BrushConv.ConvertFromString($t.BarBrush)
    $normalPct = $BrushConv.ConvertFromString($t.PercentText)
    $lowBrush   = $BrushConv.ConvertFromString($t.QuotaLow)
    $criticalBrush = $BrushConv.ConvertFromString($t.QuotaCritical)
    foreach ($row in @(
        @{ remaining = $script:lastShortRemaining; label = $ShortLabel; percent = $ShortPercent; value = $ShortPercentValue; bar = $ShortBar; alert = $ShortQuotaAlert }
        @{ remaining = $script:lastWeekRemaining; label = $WeekLabel; percent = $WeekPercent; value = $WeekPercentValue; bar = $WeekBar; alert = $WeekQuotaAlert }
    )) {
        if ($script:showProResetRow -and $row.percent -eq $ShortPercent) {
            $count = $script:resetCardCount
            $ShortQuotaAlert.Visibility = "Collapsed"
            $ShortQuotaAlert.Text = ""
            $ShortPercentValue.Text = if ($null -ne $count) { [string]$count } else { "—" }
            $ShortPercentValue.NextInline.Text = if ($null -ne $count) { " 张" } else { "" }
            $ShortPercent.Foreground = if ($count -gt 0) { $normalPct } else { $ShortReset.Foreground }
            $accessibleName = if ($null -ne $count) { "可用重置卡 $count 张" } else { "重置卡张数未提供" }
            [System.Windows.Automation.AutomationProperties]::SetName($ShortPercent, $accessibleName)
            continue
        }
        $level = ""
        $barBrush = $normalBar
        $textBrush = $normalPct
        $known = $null -ne $row.remaining
        $remaining = [Math]::Max(0, [Math]::Min(100, [int]$row.remaining))
        $row.value.Text = if ($known) { [string]$remaining } else { "—" }
        $row.value.NextInline.Text = if ($known) { "%" } else { "" }
        # Star columns keep the bar proportional even if data arrives before the ticket is measured.
        $columns = $row.bar.Parent.ColumnDefinitions
        $columns[0].Width = [System.Windows.GridLength]::new($remaining, [System.Windows.GridUnitType]::Star)
        $columns[1].Width = [System.Windows.GridLength]::new((100 - $remaining), [System.Windows.GridUnitType]::Star)
        if ($known -and $remaining -le 0) {
            $level = "耗尽"
            $barBrush = $criticalBrush
            $textBrush = $criticalBrush
        } elseif ($known -and $remaining -le 10) {
            $level = "紧张"
            $barBrush = $criticalBrush
            $textBrush = $criticalBrush
        } elseif ($known -and $remaining -le 25) {
            $level = "偏低"
            $barBrush = $lowBrush
            $textBrush = $lowBrush
        }
        $row.bar.Background = $barBrush
        $row.percent.Foreground = $textBrush
        if ($row.alert) {
            $row.alert.Text = if ($level) { "⚠ $level" } else { "" }
            $row.alert.Foreground = $textBrush
            $row.alert.Visibility = if ($level) { [System.Windows.Visibility]::Visible } else { [System.Windows.Visibility]::Collapsed }
        }
        $accessibleName = "$($row.label.Text)剩余 $($row.percent.Text)"
        if ($level) { $accessibleName += "，额度$level" }
        [System.Windows.Automation.AutomationProperties]::SetName($row.percent, $accessibleName)
    }
}

function Apply-QuotaObject($qObj, [switch]$FromDisk) {
    if (-not $qObj) { return }
    $script:refreshingUntil = [DateTime]::MinValue
    Set-RefreshButtonBusy $RefreshQuotaBtn $false
    $invalidSnapshot = $qObj.ok -eq $false
    if ($FromDisk -or $null -ne $qObj.observedAt) {
        try {
            $observed = if ([string]$qObj.observedAt -match '^\d+(\.\d+)?$') {
                [DateTimeOffset]::FromUnixTimeMilliseconds([long][double]$qObj.observedAt)
            } else { [DateTimeOffset]::Parse([string]$qObj.observedAt) }
            $age = [DateTimeOffset]::UtcNow - $observed
            $invalidSnapshot = $invalidSnapshot -or $age.TotalDays -gt 7 -or $age.TotalSeconds -lt -2
        } catch { $invalidSnapshot = $true }
    }
    if ($invalidSnapshot) {
        $qObj = @{ windows = @() }
        $script:lastQuotaObject = $null
    } else { $script:lastQuotaObject = $qObj }
    try {
        $label = if ($qObj.planLabel) { [string]$qObj.planLabel } else { "" }
        if ($label -and $label -ne "离线快照") {
            $QuotaPlanText.Text = $label
            $QuotaPlanBadge.Visibility = [System.Windows.Visibility]::Visible
        } else {
            $QuotaPlanText.Text = ""
            $QuotaPlanBadge.Visibility = [System.Windows.Visibility]::Collapsed
        }
        $nowEpoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()

        $QuotaResetNotice.Text = ""
        if ($invalidSnapshot) { $QuotaResetNotice.Text = "等待更新" }
        elseif ($qObj.observedAt) {
            try {
                $obs = $observed
                $ageMin = ([DateTimeOffset]::UtcNow - $obs).TotalMinutes
                if ($ageMin -lt 1.5) {
                    $QuotaResetNotice.Text = "刚刚更新"
                } elseif ($ageMin -lt 60) {
                    $QuotaResetNotice.Text = "$([int][Math]::Round($ageMin)) 分钟前"
                } else {
                    $QuotaResetNotice.Text = $obs.LocalDateTime.ToString("HH:mm") + " 同步"
                }
            } catch {
                $QuotaResetNotice.Text = ""
            }
        }

        if ($qObj.source -eq "offline") { $QuotaResetNotice.Text = "离线快照" }

        # A successful snapshot replaces both windows, including one absent after an account switch.
        $script:lastShortRemaining = $null
        $script:lastWeekRemaining = $null
        $script:resetCardCount = $null
        $ShortReset.Text = "未提供"
        $WeekReset.Text = "未提供"
        $WeekLabel.Text = "每周"
        $isPro = $label -in @("Pro", "Pro Lite", "Pro Max", "Prolite", "Promax")
        $singlePro = $isPro -and @($qObj.windows).Count -eq 1
        $lowerResetEpoch = 0
        if ($qObj.windows) {
            foreach ($w in $qObj.windows) {
                $resetsAt = if ($null -ne $w.resetsAt) { [long]$w.resetsAt } else { 0 }
                $used = if ($null -ne $w.used) { [double]$w.used } elseif ($null -ne $w.usedPercent) { [double]$w.usedPercent } else { 0.0 }

                if ($resetsAt -gt 0 -and $nowEpoch -ge $resetsAt) {
                    $rem = $null
                    $resetText = "待刷新"
                } else {
                $remaining = if ($null -ne $w.remaining) { [double]$w.remaining } elseif ($null -ne $w.remainingPercent) { [double]$w.remainingPercent } else { 100.0 - $used }
                $rem = if ($remaining -gt 0) { [Math]::Max(1,[Math]::Min(100,[int]$remaining)) } else { 0 }
                    $resetText = Format-ResetCountdown $resetsAt
                }

                # Older monitors inferred fiveHour for a lone primary with no duration.
                $unknownCycle = $singlePro -and ($w.id -eq "unspecified" -or ($w.key -eq "primary" -and $null -eq $w.minutes -and $w.id -eq "fiveHour"))
                if (-not $unknownCycle -and ($w.id -eq "fiveHour" -or $w.label -eq "5h" -or $w.minutes -eq 300)) {
                    $script:lastShortRemaining = $rem
                    $ShortReset.Text = $resetText
                } elseif ($unknownCycle -or $w.id -eq "weekly" -or $w.label -eq "Weekly" -or $w.minutes -eq 10080) {
                    if ($unknownCycle) { $WeekLabel.Text = "当前额度" }
                    $lowerResetEpoch = $resetsAt
                    $script:lastWeekRemaining = $rem
                    $WeekReset.Text = $resetText
                } else {
                    # P2: Safely preserve unknown quota windows without crashing or overwriting 5h/weekly
                    Log-Throttled "ExtraQuotaWindow" "Observed additional quota window: ID=$($w.id), Label=$($w.label), Minutes=$($w.minutes)" 60
                }
            }
        }

        $script:showProResetRow = $singlePro -and
            $null -eq $script:lastShortRemaining -and $null -ne $script:lastWeekRemaining
        $showClock = $false
        if ($script:showProResetRow) {
            $script:resetCardCount = $qObj.resetCardCount
            $ShortLabel.Text = "重置卡"
            $QuotaShortCaption.Text = if ($null -eq $script:resetCardCount) { "张数未提供" } else { "可用张数" }
            $showClock = $null -eq $script:resetCardCount -and $lowerResetEpoch -gt $nowEpoch
            if ($showClock) {
                $localReset = [DateTimeOffset]::FromUnixTimeSeconds($lowerResetEpoch).LocalDateTime
                $ShortLabel.Text = "下次重置"
                $QuotaShortCaption.Text = Format-ResetCountdown $lowerResetEpoch
                $QuotaClockDay.Text = if ($localReset.Date -eq [DateTime]::Today) { "今天" } elseif ($localReset.Date -eq [DateTime]::Today.AddDays(1)) { "明天" } else { $localReset.ToString("MM-dd") }
                $QuotaClockTime.Text = $localReset.ToString("HH:mm")
                $WeekReset.Text = "已用 $(100 - $script:lastWeekRemaining)%"
            }
        } else {
            $ShortLabel.Text = "5 小时"
        }
        $ShortTrack.Visibility = if ($script:showProResetRow) { "Collapsed" } else { "Visible" }
        $ShortReset.Visibility = $ShortTrack.Visibility
        $QuotaShortCaption.Visibility = if ($script:showProResetRow) { "Visible" } else { "Collapsed" }
        $ShortPercent.Visibility = if ($showClock) { "Collapsed" } else { "Visible" }
        $QuotaResetClock.Visibility = if ($showClock) { "Visible" } else { "Collapsed" }
        # Reserve the same number column for both stubs only in the replacement layout.
        foreach ($column in @($ShortStubValueColumn, $WeekStubValueColumn)) {
            if ($script:showProResetRow) { $column.SharedSizeGroup = "ProStubNumber" }
            else { $column.ClearValue([System.Windows.Controls.ColumnDefinition]::SharedSizeGroupProperty) }
        }
        Update-QuotaColors
    } catch {
        # P1-3: Throttled diagnostic logging for quota apply errors without dumping full object
        Log-Throttled "QuotaApply" "Failed to apply quota object: $($_.Exception.GetType().Name) - $($_.Exception.Message)" 30
    }
}

function Read-InitialQuotaSnapshot {
    # The new monitor supplies an account-checked result after startup.
    $script:lastQuotaMtime = [IO.File]::GetLastWriteTimeUtc($RuntimeQuotaPath)
}

function Request-QuotaRefresh {
    if ($Config.CodexQuotaEnabled -eq $false) { return }
    $now = [DateTime]::UtcNow
    if ($script:refreshingUntil -gt $now) { return }
    try {
        [System.IO.File]::WriteAllText($RefreshFlagPath, [Guid]::NewGuid().ToString('N'), [System.Text.Encoding]::UTF8)
        $script:refreshingUntil = $now.AddSeconds(14.0)
        Set-RefreshButtonBusy $RefreshQuotaBtn $true
        if ($script:showProResetRow) {
            $QuotaResetNotice.Text = "刷新中..."
        } elseif ($ShortReset) {
            $ShortReset.Text = "刷新中..."
        }
    } catch {
        Log-Throttled "QuotaRefresh" "写入 Codex 额度刷新标记失败：$($_.Exception.Message)" 30
        $script:refreshingUntil = [DateTime]::MinValue
        Set-RefreshButtonBusy $RefreshQuotaBtn $false
        if ($script:showProResetRow) {
            $QuotaResetNotice.Text = "请求失败"
        } elseif ($ShortReset) {
            $ShortReset.Text = "请求失败"
        }
    }
}

function Update-QuotaRefreshTimeout([DateTime]$now) {
    if ($script:refreshingUntil -eq [DateTime]::MinValue -or $now -lt $script:refreshingUntil) { return }
    $script:refreshingUntil = [DateTime]::MinValue
    Set-RefreshButtonBusy $RefreshQuotaBtn $false
    if ($script:lastQuotaObject) {
        Apply-QuotaObject $script:lastQuotaObject
        $QuotaResetNotice.Text = "刷新超时"
    } elseif ($ShortReset) {
        $ShortReset.Text = "刷新超时"
    }
}

# ============================================================================
# 9.5. DeepSeek API Balance & Low Balance Alert Engine
# ============================================================================
$script:lastBalanceMtime   = [DateTime]::MinValue
$script:lastBalanceObject  = $null
$script:balanceStartupPending  = $false
$script:balanceStartupDeadline = $null
$script:isLowBalance       = $false
$script:lowBalanceHostSig  = ""
$script:lowBalanceAlertArmed = $false

$script:lastBalanceRefreshRequestTime = [DateTime]::MinValue
$script:balanceRequestTimeout = $null
# AP05: 本次手动刷新的发起时刻（Unix 毫秒），与监控侧 lastAttemptAt 同单位，用于判断结果归属
$script:balanceRequestStartedMs = [long]0

function Set-RefreshButtonBusy($button, [bool]$busy) {
    if (-not $button) { return }
    # Keep the button in the mouse route while busy so its hot area cannot cycle the bubble.
    $button.Tag = if ($busy) { 'Refreshing' } else { $null }
    $status = if ($busy) { '刷新中，请稍候' } else { '' }
    [System.Windows.Automation.AutomationProperties]::SetItemStatus($button, $status)
    $button.ToolTip = if ($busy) { $status } else { [System.Windows.Automation.AutomationProperties]::GetName($button) }
}

function Request-BalanceRefresh([switch]$Silent) {
    if ($Config.DeepSeekBalanceEnabled -eq $false) { return }
    $now = [DateTime]::UtcNow
    if ($script:balanceRequestTimeout -and $now -le $script:balanceRequestTimeout) { return }
    $span = ($now - $script:lastBalanceRefreshRequestTime).TotalSeconds
    if ($span -lt 10.0) {
        if (-not $Silent) {
            $rem = [int][Math]::Ceiling(10.0 - $span)
            if ($DeepSeekStatusNotice) { $DeepSeekStatusNotice.Text = "冷却中 (${rem}s)" }
        }
        return
    }

    try {
        $script:balanceRequestId = [Guid]::NewGuid().ToString('N')
        [System.IO.File]::WriteAllText($RefreshBalanceFlagPath, $script:balanceRequestId, [System.Text.Encoding]::UTF8)
        $script:lastBalanceRefreshRequestTime = $now
        if (-not $Silent) {
            $script:balanceRequestTimeout = $now.AddSeconds(15.0)
            $script:balanceRequestStartedMs = ([DateTimeOffset]::new($now)).ToUnixTimeMilliseconds()
            Set-RefreshButtonBusy $RefreshDeepSeekBtn $true
            if ($DeepSeekStatusNotice) {
                $DeepSeekStatusNotice.ToolTip = $null
                $DeepSeekStatusNotice.Text = "刷新中..."
            }
        }
    } catch {
        Log-Throttled "BalanceRefresh" "写入 DeepSeek 余额刷新标记失败：$($_.Exception.Message)" 30
        if (-not $Silent) {
            $script:balanceRequestTimeout = $null
            $script:balanceRequestStartedMs = [long]0
            Set-RefreshButtonBusy $RefreshDeepSeekBtn $false
            if ($DeepSeekStatusNotice) {
                $DeepSeekStatusNotice.ToolTip = $null
                $DeepSeekStatusNotice.Text = "请求失败"
            }
        }
    }
}

# AP05: 结果是否属于本次手动刷新：必须是终态（非 loading），且监控侧的尝试时间不早于本次请求发起时刻
function Test-BalanceResultOwnedByRequest($balObj) {
    if (-not $balObj -or $script:balanceRequestStartedMs -le 0) { return $false }
    $st = [string]$balObj.status
    if ([string]::IsNullOrEmpty($st) -or $st -eq "loading") { return $false }
    if ($script:balanceRequestId -and $balObj.PSObject.Properties['requestId']) { return $balObj.requestId -eq $script:balanceRequestId }
    if ($null -eq $balObj.lastAttemptAt) { return $false }
    $attemptMs = [double]0
    if (-not [double]::TryParse([string]$balObj.lastAttemptAt, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$attemptMs)) { return $false }
    return ($attemptMs -ge [double]$script:balanceRequestStartedMs)
}

function Get-BalanceSnapshotTimeText($snap) {
    $syncMs = $null
    if ($snap) {
        if ($snap.updatedAt) { $syncMs = $snap.updatedAt }
        elseif ($snap.balanceUpdatedAt) { $syncMs = $snap.balanceUpdatedAt }
        elseif ($snap.fetchedAt) { $syncMs = $snap.fetchedAt }
    }
    $syncStr = "时间未知"
    if ($syncMs) {
        try { $syncStr = ([DateTimeOffset]::FromUnixTimeMilliseconds([long]$syncMs).ToLocalTime()).ToString("HH:mm") } catch {}
    }
    return $syncStr
}

function Set-BalanceTimeoutNotice {
    if (-not $DeepSeekStatusNotice) { return }
    $script:deepSeekTimeoutLayout = $true
    $DeepSeekStatusNotice.Text = "刷新超时，点击 ↻ 重试"
    if ($DeepSeekHeader -is [System.Windows.Controls.TextBlock]) {
        $DeepSeekHeader.Text = "DeepSeek 余额"
    }
    if ($DeepSeekBadge) { $DeepSeekBadge.Visibility = [System.Windows.Visibility]::Collapsed }
    $hasAmount = ($DeepSeekOkPanel -and $DeepSeekOkPanel.Visibility -eq [System.Windows.Visibility]::Visible)
    $script:deepSeekSnapshotLabelActive = [bool]$hasAmount
    if ($hasAmount) {
        $syncStr = Get-BalanceSnapshotTimeText $script:lastBalanceObject
        $DeepSeekStatusNotice.ToolTip = "本次刷新 15 秒内未获得结果；当前金额为上次快照（同步于 $syncStr）"
        if ($DeepSeekCurrencyLabel) {
            $DeepSeekCurrencyLabel.Text = "人民币 CNY · 上次快照（$syncStr）"
        }
        if ($DeepSeekFooterLeft) { $DeepSeekFooterLeft.Text = "● 超时 · 当前为上次快照" }
    } else {
        $DeepSeekStatusNotice.ToolTip = "本次刷新 15 秒内未获得结果"
        if ($DeepSeekFooterLeft) { $DeepSeekFooterLeft.Text = "状态 · 本次刷新超时" }
    }
    if (Get-Command Sync-DeepSeekFontScale -ErrorAction SilentlyContinue) { Sync-DeepSeekFontScale }
}

# AP05 & AP05-R1: 统一处理新读到的余额快照（先判定请求状态与结果归属，再决定如何更新界面与请求状态）
function Receive-BalanceSnapshot($balObj) {
    if (-not $balObj) { return }
    $script:balanceStartupPending = $false
    $script:balanceStartupDeadline = $null

    $hasActiveRequest = ($script:balanceRequestStartedMs -gt 0)
    $isWaitingRequest = ($hasActiveRequest -and ($null -ne $script:balanceRequestTimeout))
    $isTimedOutRequest = ($hasActiveRequest -and ($null -eq $script:balanceRequestTimeout))
    $owned = Test-BalanceResultOwnedByRequest $balObj

    # 1. 尚无手动请求，或当前手动请求收到了属于本次请求的有效终态结果（无论超时前后）
    if ((-not $hasActiveRequest) -or $owned) {
        if ($owned) {
            $script:balanceRequestTimeout = $null
            $script:balanceRequestStartedMs = [long]0
            Set-RefreshButtonBusy $RefreshDeepSeekBtn $false
        }
        $script:lastBalanceObject = $balObj
        if ($DeepSeekStatusNotice) { $DeepSeekStatusNotice.ToolTip = $null }
        Apply-BalanceObject $balObj
        return
    }

    # 2. 存在未完成的手动请求（等待中 或 已超时），但到达的是旧请求结果或 loading 中间态（$owned -eq $false）
    $st = [string]$balObj.status
    $hadAmountVisible = ($DeepSeekOkPanel -and $DeepSeekOkPanel.Visibility -eq [System.Windows.Visibility]::Visible)
    $incomingHasCny = $false
    if (($st -eq "ok" -or $st -eq "stale") -and $balObj.balances) {
        foreach ($b in $balObj.balances) {
            if ([string]$b.currency -eq "CNY") { $incomingHasCny = $true; break }
        }
    }

    if ($incomingHasCny) {
        # 旧请求携带有效金额：仅在无现有快照或旧结果不早于现有快照时更新展示的旧金额，绝不显示为本次刷新成功
        $curSyncMs = [long]0
        if ($script:lastBalanceObject) {
            if ($script:lastBalanceObject.updatedAt) { $curSyncMs = [long]$script:lastBalanceObject.updatedAt }
            elseif ($script:lastBalanceObject.balanceUpdatedAt) { $curSyncMs = [long]$script:lastBalanceObject.balanceUpdatedAt }
            elseif ($script:lastBalanceObject.fetchedAt) { $curSyncMs = [long]$script:lastBalanceObject.fetchedAt }
        }
        $incSyncMs = [long]0
        if ($balObj.updatedAt) { $incSyncMs = [long]$balObj.updatedAt }
        elseif ($balObj.balanceUpdatedAt) { $incSyncMs = [long]$balObj.balanceUpdatedAt }
        elseif ($balObj.fetchedAt) { $incSyncMs = [long]$balObj.fetchedAt }

        if ((-not $hadAmountVisible) -or ($incSyncMs -ge $curSyncMs)) {
            $script:lastBalanceObject = $balObj
            Apply-BalanceObject $balObj -IsInitialStartup
        }
    } elseif ((-not $hadAmountVisible) -and $isWaitingRequest -and ($st -eq "loading")) {
        Apply-BalanceObject $balObj
    }

    # 保留并锁定当前手动刷新的真实状态语义（“刷新中...” 或 “刷新超时，点击 ↻ 重试”）与旧快照标记
    if ($isTimedOutRequest) {
        Set-BalanceTimeoutNotice
    } elseif ($isWaitingRequest) {
        $script:deepSeekTimeoutLayout = $false
        if ($DeepSeekStatusNotice) {
            $DeepSeekStatusNotice.Text = "刷新中..."
            $DeepSeekStatusNotice.ToolTip = $null
        }
        $hasSnapAmt = ($DeepSeekOkPanel -and $DeepSeekOkPanel.Visibility -eq [System.Windows.Visibility]::Visible -and $DeepSeekCurrencyLabel)
        $script:deepSeekSnapshotLabelActive = [bool]$hasSnapAmt
        if ($hasSnapAmt) {
            $syncStr = Get-BalanceSnapshotTimeText $script:lastBalanceObject
            $DeepSeekCurrencyLabel.Text = "人民币 CNY · 上次快照（$syncStr）"
        }
        if (Get-Command Sync-DeepSeekFontScale -ErrorAction SilentlyContinue) { Sync-DeepSeekFontScale }
    }
}

# AP05: 手动刷新 15 秒未得到本次结果时如实提示超时；旧金额标明为上次快照
function Update-BalanceRefreshTimeout([DateTime]$now) {
    if (-not $script:balanceRequestTimeout -or $now -le $script:balanceRequestTimeout) { return }
    $script:balanceRequestTimeout = $null
    Set-RefreshButtonBusy $RefreshDeepSeekBtn $false
    # 保留 balanceRequestStartedMs：超时后本次结果到达仍能被识别并正常更新
    Set-BalanceTimeoutNotice
}

function Check-LowBalanceAlert($balObj) {
    if (-not $balObj -or $balObj.status -ne "ok" -or -not $balObj.balances) { return }

    # 来源签名：provider + credentialSource 变化即视为"数据来源变了"
    # 注意：它只能识别【来源变化】，不是【账户归属签名】。
    #   同一个 provider 下换账户（例如都是 deepseek-official）无法区分；
    #   DSH /state 目前不提供 accountId，这一层限制必须在提交说明里写明。
    #   若宿主后续提供 accountId/accountContext，再替换本行取值来源。
    $sig = "$([string]$balObj.provider)|$([string]$balObj.credentialSource)"
    if ($script:lowBalanceHostSig -and $script:lowBalanceHostSig -ne $sig) {
        $script:isLowBalance = $false
    }
    $script:lowBalanceHostSig = $sig

    $cnyThresh = if ($null -ne $Config.LowBalanceCnyThreshold) { [decimal]$Config.LowBalanceCnyThreshold } else { [decimal]5.0 }
    $cnyTot = [decimal]0; $hasCny = $false
    foreach ($b in $balObj.balances) {
        if ([string]$b.currency -eq "CNY") {
            if ([decimal]::TryParse([string]$b.totalBalance,
                [System.Globalization.NumberStyles]::Any,
                [System.Globalization.CultureInfo]::InvariantCulture, [ref]$cnyTot)) { $hasCny = $true }
            break
        }
    }

    # 开关从"关"变"开"时重新武装：若此刻仍低额，立即提醒一次
    #   （用户刚主动打开提醒，属于"重新要求被提醒"，不算重复打扰）
    $alertOn = ($Config.LowBalanceAlertEnabled -ne $false)
    if ($alertOn -and -not $script:lowBalanceAlertArmed) { $script:isLowBalance = $false }
    $script:lowBalanceAlertArmed = $alertOn

    # 无论是否被抑制，都先更新状态位（这是修漏报的关键）
    $isLow = ($hasCny -and $cnyTot -lt $cnyThresh)
    $wasLow = [bool]$script:isLowBalance
    $script:isLowBalance = $isLow

    if (-not $isLow) { return }
    if ($wasLow) { return }                       # 已提醒过，不重复
    if (-not $alertOn) { return }
    if ($script:manualBubbleHidden) { return }
    if ($script:agentBusy) { return }             # 主动抑制：不补提醒（见工单说明）
    if ([DateTime]::UtcNow -lt $script:userInspectUntil) { return }

    Play-ReleaseSound
    Set-ActiveBubblePanel "deepseek"
    Show-Bubble 6.5
}

function Set-DeepSeekPillVisual($pill, $dot, $lbl, [string]$text, [string]$dotHex, [string]$bgHex, [string]$bdHex, [string]$fgHex) {
    if ($lbl) { $lbl.Text = $text }
    if ($BrushConv) {
        try {
            if ($dot) { $dot.Fill = $BrushConv.ConvertFromString($dotHex) }
            if ($pill) {
                $pill.Background  = $BrushConv.ConvertFromString($bgHex)
                $pill.BorderBrush = $BrushConv.ConvertFromString($bdHex)
            }
            if ($lbl) { $lbl.Foreground = $BrushConv.ConvertFromString($fgHex) }
        } catch {}
    }
}

function Get-DeepSeekThresholdFormat {
    $v = if ($null -ne $Config.LowBalanceCnyThreshold) { [double]$Config.LowBalanceCnyThreshold } else { 5.0 }
    return ("¥{0:F2}" -f $v)
}

function Set-DeepSeekMsgVisual([string]$chipText, [string]$dotHex, [string]$bgHex, [string]$bdHex, [string]$fgHex, [string]$subHint, [string]$rightHint, [string]$footerLeft) {
    Set-DeepSeekPillVisual $DeepSeekMsgStatusPill $DeepSeekMsgDot $DeepSeekMsgStatusText $chipText $dotHex $bgHex $bdHex $fgHex
    if ($DeepSeekMsgSubHint)   { $DeepSeekMsgSubHint.Text   = $subHint }
    if ($DeepSeekMsgRightHint) { $DeepSeekMsgRightHint.Text = $rightHint }
    if ($DeepSeekFooterLeft)   { $DeepSeekFooterLeft.Text   = $footerLeft }
}

function Update-DeepSeekBalanceRatioAndLegend($cnyInfo, [string]$statusKind, [bool]$isLowNow) {
    $themeObj = if (Get-Command Get-CurrentTheme -ErrorAction SilentlyContinue) { Get-CurrentTheme } else { $null }
    $threshFmt = Get-DeepSeekThresholdFormat

    if ($statusKind -eq "unavail") {
        Set-DeepSeekPillVisual $DeepSeekAvailPill $DeepSeekAvailDot $DeepSeekAvailPillText "不可用" "#FFEF4444" "#A8FEF2F2" "#7AFCA5A5" "#FFB91C1C"
        if ($DeepSeekSubMetaText) { $DeepSeekSubMetaText.Text = "预警线 $threshFmt" }
        if ($DeepSeekFooterLeft)  { $DeepSeekFooterLeft.Text  = "⚠ 账户当前不可用 · 请检查 DSH" }
    } elseif ($isLowNow) {
        Set-DeepSeekPillVisual $DeepSeekAvailPill $DeepSeekAvailDot $DeepSeekAvailPillText "低额预警" "#FFF59E0B" "#A8FFFBEB" "#80FCD34D" "#FFB45309"
        if ($DeepSeekSubMetaText) { $DeepSeekSubMetaText.Text = "已低于 $threshFmt" }
        if ($DeepSeekFooterLeft)  { $DeepSeekFooterLeft.Text  = "▲ 余额偏低 · 建议充值" }
    } else {
        Set-DeepSeekPillVisual $DeepSeekAvailPill $DeepSeekAvailDot $DeepSeekAvailPillText "可用" "#FF10B981" "#A8EAFBF3" "#7A86EFAC" "#FF047857"
        if ($DeepSeekSubMetaText) { $DeepSeekSubMetaText.Text = "预警线 $threshFmt" }
        if ($DeepSeekFooterLeft)  { $DeepSeekFooterLeft.Text  = "● 余额健康 · 已同步" }
    }

    if ($DeepSeekTotalText -and $BrushConv) {
        try {
            if ($isLowNow -and $statusKind -ne "unavail") {
                $DeepSeekTotalText.Foreground = $BrushConv.ConvertFromString("#FF85450C")
            } elseif ($themeObj -and $themeObj.PercentText) {
                $DeepSeekTotalText.Foreground = $BrushConv.ConvertFromString($themeObj.PercentText)
            }
        } catch {}
    }

    $topNum = 0.0; $grantNum = 0.0
    $hasTop = ($null -ne $cnyInfo.toppedUpBalance) -and [double]::TryParse([string]$cnyInfo.toppedUpBalance, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$topNum)
    $hasGrant = ($null -ne $cnyInfo.grantedBalance) -and [double]::TryParse([string]$cnyInfo.grantedBalance, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$grantNum)
    $topNum = [Math]::Max(0.0, $topNum)
    $grantNum = [Math]::Max(0.0, $grantNum)
    $sumVal = $topNum + $grantNum

    if ($hasTop -and $hasGrant) {
        $showPct = ($sumVal -gt 0.0001 -and $grantNum -gt 0.0001)
        if ($showPct) {
            $tPct = [int][Math]::Round(($topNum / $sumVal) * 100.0)
            $gPct = [Math]::Max(0, 100 - $tPct)
            $topShare = "${tPct}%"
            $grantShare = "${gPct}%"
            if ($topNum -gt 0 -and $topNum / $sumVal -lt 0.01) { $topShare = "<1%"; $grantShare = ">99%" }
            elseif ($grantNum / $sumVal -lt 0.01) { $grantShare = "<1%"; $topShare = ">99%" }
            $DeepSeekBreakdownText.Text = "充值 ¥$($cnyInfo.toppedUpBalance) ($topShare)"
            if ($DeepSeekGrantText) { $DeepSeekGrantText.Text = "赠金 ¥$($cnyInfo.grantedBalance) ($grantShare)" }
        } else {
            $DeepSeekBreakdownText.Text = "充值 ¥$($cnyInfo.toppedUpBalance)"
            if ($DeepSeekGrantText) { $DeepSeekGrantText.Text = "赠金 ¥$($cnyInfo.grantedBalance)" }
        }
        if ($DeepSeekGrantLegend) { $DeepSeekGrantLegend.Visibility = [System.Windows.Visibility]::Visible }
    } elseif ($hasTop) {
        $DeepSeekBreakdownText.Text = "充值 ¥$($cnyInfo.toppedUpBalance)"
        if ($DeepSeekGrantText)   { $DeepSeekGrantText.Text = "赠金 未提供" }
        if ($DeepSeekGrantLegend) { $DeepSeekGrantLegend.Visibility = [System.Windows.Visibility]::Visible }
    } elseif ($hasGrant) {
        $DeepSeekBreakdownText.Text = "充值 未提供"
        if ($DeepSeekGrantText)   { $DeepSeekGrantText.Text = "赠金 ¥$($cnyInfo.grantedBalance)" }
        if ($DeepSeekGrantLegend) { $DeepSeekGrantLegend.Visibility = [System.Windows.Visibility]::Visible }
    } else {
        $DeepSeekBreakdownText.Text = "充值/赠金明细暂不可用"
        if ($DeepSeekGrantLegend) { $DeepSeekGrantLegend.Visibility = [System.Windows.Visibility]::Collapsed }
    }

    if ($DeepSeekGrantDot) {
        $DeepSeekGrantDot.Opacity = if ($hasGrant -and $grantNum -gt 0.0001) { 1.0 } else { 0.45 }
    }

    if ($DeepSeekFillBar -and $DeepSeekGrantBar -and $DeepSeekToppedUpCol -and $DeepSeekGrantCol) {
        # One 5-DIP hatch tile plus the gap; the legend still reports the real share.
        $DeepSeekGrantCol.MinWidth = 0
        if ($sumVal -gt 0.0001 -and $hasTop -and $hasGrant) {
            $hasBothSegs = ($topNum -gt 0.0001 -and $grantNum -gt 0.0001)
            if ($hasBothSegs) { $DeepSeekGrantCol.MinWidth = 6.5 }
            $DeepSeekToppedUpCol.Width = [System.Windows.GridLength]::new([Math]::Max(0.0, $topNum / $sumVal), [System.Windows.GridUnitType]::Star)
            $DeepSeekGrantCol.Width    = [System.Windows.GridLength]::new([Math]::Max(0.0, $grantNum / $sumVal), [System.Windows.GridUnitType]::Star)
            if ($topNum -gt 0.0001) {
                $DeepSeekFillBar.Visibility = [System.Windows.Visibility]::Visible
                $DeepSeekFillBar.CornerRadius = if ($hasBothSegs) { [System.Windows.CornerRadius]::new(2.75, 0, 0, 2.75) } else { [System.Windows.CornerRadius]::new(2.75) }
            } else {
                $DeepSeekFillBar.Visibility = [System.Windows.Visibility]::Collapsed
            }
            if ($grantNum -gt 0.0001) {
                $DeepSeekGrantBar.Visibility = [System.Windows.Visibility]::Visible
                $DeepSeekGrantBar.Margin = if ($hasBothSegs) { [System.Windows.Thickness]::new(1.5, 0, 0, 0) } else { [System.Windows.Thickness]::new(0) }
                $DeepSeekGrantBar.CornerRadius = if ($hasBothSegs) { [System.Windows.CornerRadius]::new(0, 2.75, 2.75, 0) } else { [System.Windows.CornerRadius]::new(2.75) }
            } else {
                $DeepSeekGrantBar.Visibility = [System.Windows.Visibility]::Collapsed
            }
        } else {
            $DeepSeekFillBar.Visibility  = [System.Windows.Visibility]::Collapsed
            $DeepSeekGrantBar.Visibility = [System.Windows.Visibility]::Collapsed
        }
    }
}

function Apply-BalanceObject($balObj, [switch]$IsInitialStartup) {
    if (-not $balObj -or -not $DeepSeekPanel) { return }
    $script:lastBalanceObject = $balObj
    $script:deepSeekTimeoutLayout = $false
    $script:deepSeekSnapshotLabelActive = $false
    try {
    if ($DeepSeekHeader -is [System.Windows.Controls.TextBlock]) {
        $DeepSeekHeader.Text = "DeepSeek 余额"
    }
    if ($DeepSeekBadge -is [System.Windows.FrameworkElement]) {
        $DeepSeekBadge.Visibility = [System.Windows.Visibility]::Collapsed
    }
    if ($DeepSeekIcon -and $script:AgentIcons.ContainsKey("dsh")) {
        $DeepSeekIcon.Source = $script:AgentIcons["dsh"]
    }

    $threshFmt = Get-DeepSeekThresholdFormat
    $st = [string]$balObj.status
    if ($st -ne "ok" -and $st -ne "stale") {
        # loading / error / dsh_not_running / unconfigured / dsh_disabled：
        # 归属未确认，清空低额判定，避免跨账户残留
        $script:isLowBalance = $false
        $script:lowBalanceHostSig = ""
    }
    if ($st -eq "dsh_not_running") {
        $DeepSeekOkPanel.Visibility  = [System.Windows.Visibility]::Collapsed
        $DeepSeekMsgPanel.Visibility = [System.Windows.Visibility]::Visible
        $DeepSeekStatusNotice.Text   = "未连接"
        $DeepSeekMsgTitle.Text       = "DSH 未运行"
        $DeepSeekMsgDetail.Text      = "请启动 DeepSeek Harness 后查看余额"
        Set-DeepSeekMsgVisual "宿主离线" "#FFF59E0B" "#A8FFFBEB" "#80FCD34D" "#FFB45309" "待机中 · 低额预警 $threshFmt" "点右上 ↻ 重连" "状态 · 等待连接 DSH"
        return
    }

    if ($st -eq "unconfigured" -or $st -eq "dsh_disabled") {
        $DeepSeekOkPanel.Visibility  = [System.Windows.Visibility]::Collapsed
        $DeepSeekMsgPanel.Visibility = [System.Windows.Visibility]::Visible
        $DeepSeekStatusNotice.Text   = "已停用"
        $DeepSeekMsgTitle.Text       = "余额服务未启用"
        $DeepSeekMsgDetail.Text      = "可在托盘或右键菜单中开启 DeepSeek 余额服务"
        Set-DeepSeekMsgVisual "已停用" "#FF94A3B8" "#A8F1F5F9" "#80CBD5E1" "#FF475569" "已关闭 · 预警线 $threshFmt" "托盘或菜单可开启" "状态 · 余额服务已停用"
        return
    }

    if ($st -eq "loading") {
        $DeepSeekStatusNotice.Text = if ($IsInitialStartup) { "启动同步中..." } else { "查询中..." }
        if (-not $balObj.balances -or $balObj.balances.Count -eq 0) {
            $DeepSeekOkPanel.Visibility  = [System.Windows.Visibility]::Collapsed
            $DeepSeekMsgPanel.Visibility = [System.Windows.Visibility]::Visible
            $DeepSeekMsgTitle.Text       = if ($IsInitialStartup) { "启动同步中..." } else { "正在查询余额..." }
            $DeepSeekMsgDetail.Text      = if ($balObj.errorMessage) { [string]$balObj.errorMessage } else { "首次联网请求中，请稍候~" }
            Set-DeepSeekMsgVisual "同步中" "#FF6366F1" "#A8EEF2FF" "#80A5B4FC" "#FF4338CA" "连接中 · 低额预警 $threshFmt" "正在拉取..." "状态 · 正在同步余额"
            return
        }
    }

    if ($st -eq "unavailable") {
        $DeepSeekOkPanel.Visibility  = [System.Windows.Visibility]::Collapsed
        $DeepSeekMsgPanel.Visibility = [System.Windows.Visibility]::Visible
        $DeepSeekStatusNotice.Text   = "暂不可用"
        $DeepSeekMsgTitle.Text       = "暂不可用"
        $DeepSeekMsgDetail.Text      = if ($balObj.errorMessage) { "$($balObj.errorMessage)（点击 ↻ 重试）" } else { "启动后未获取到余额数据（点击 ↻ 重试）" }
        Set-DeepSeekMsgVisual "暂不可用" "#FFF59E0B" "#A8FFFBEB" "#80FCD34D" "#FFB45309" "暂无快照 · 预警线 $threshFmt" "点右上 ↻ 重试" "状态 · 暂未获取有效余额"
        return
    }

    if (($st -in @("error", "stale")) -and (-not $balObj.balances -or $balObj.balances.Count -eq 0) -and ($balObj.errorCode -in @("COOLDOWN", "RATE_LIMITED"))) {
        $DeepSeekOkPanel.Visibility  = [System.Windows.Visibility]::Collapsed
        $DeepSeekMsgPanel.Visibility = [System.Windows.Visibility]::Visible
        if ($balObj.errorCode -eq "COOLDOWN") {
            $DeepSeekStatusNotice.Text = "冷却中"
            $DeepSeekMsgTitle.Text     = "刷新冷却中"
            $DeepSeekMsgDetail.Text    = if ($balObj.errorMessage) { [string]$balObj.errorMessage } else { "刷新过于频繁，请稍后再试" }
            Set-DeepSeekMsgVisual "冷却保护" "#FFF59E0B" "#A8FFFBEB" "#80FCD34D" "#FFB45309" "10秒间隔 · 预警线 $threshFmt" "稍后再点 ↻" "状态 · 请求冷却中"
        } else {
            $DeepSeekStatusNotice.Text = "频率限制"
            $DeepSeekMsgTitle.Text     = "请求频率受限"
            $DeepSeekMsgDetail.Text    = if ($balObj.errorMessage) { [string]$balObj.errorMessage } else { "请求频率超限，请稍后再试" }
            Set-DeepSeekMsgVisual "频率受限" "#FFEF4444" "#A8FEF2F2" "#7AFCA5A5" "#FFB91C1C" "请求过频 · 预警线 $threshFmt" "请稍后再试" "状态 · 接口限流保护"
        }
        return
    }

    if ($st -eq "error") {
        if ($balObj.balances -and $balObj.balances.Count -gt 0) {
            $DeepSeekOkPanel.Visibility  = [System.Windows.Visibility]::Visible
            $DeepSeekMsgPanel.Visibility = [System.Windows.Visibility]::Collapsed
            $DeepSeekStatusNotice.Text   = "更新失败"
        } else {
            $DeepSeekOkPanel.Visibility  = [System.Windows.Visibility]::Collapsed
            $DeepSeekMsgPanel.Visibility = [System.Windows.Visibility]::Visible
            $DeepSeekStatusNotice.Text   = "查询失败"
            $title = "余额获取失败"
            $chip  = "查询异常"
            if ($balObj.errorCode -eq "DSH_CREDENTIAL_MISSING") { $title = "DSH 凭据未配置"; $chip = "缺少凭据" }
            elseif ($balObj.errorCode -eq "DSH_UNSUPPORTED") { $title = "服务商不支持"; $chip = "不适用" }
            elseif ($balObj.errorCode -eq "DSH_NOT_RUNNING") { $title = "DSH 未运行"; $chip = "宿主离线" }
            $DeepSeekMsgTitle.Text = $title
            $DeepSeekMsgDetail.Text      = if ($balObj.errorMessage) { "$($balObj.errorMessage)（点击 ↻ 重试）" } else { "请在 DSH 中检查服务商配置（点击 ↻ 重试）" }
            Set-DeepSeekMsgVisual $chip "#FFEF4444" "#A8FEF2F2" "#7AFCA5A5" "#FFB91C1C" "配置检查 · 预警线 $threshFmt" "点右上 ↻ 重试" "状态 · 余额查询失败"
            return
        }
    }

    if ($st -eq "ok" -or $st -eq "stale") {
        # Strict CNY finding: first version displays ONLY CNY (RMB)
        $cnyInfo = $null
        if ($balObj.balances) {
            foreach ($b in $balObj.balances) {
                if ([string]$b.currency -eq "CNY") {
                    $cnyInfo = $b
                    break
                }
            }
        }

        if ($null -eq $cnyInfo) {
            $DeepSeekOkPanel.Visibility  = [System.Windows.Visibility]::Collapsed
            $DeepSeekMsgPanel.Visibility = [System.Windows.Visibility]::Visible
            $DeepSeekStatusNotice.Text   = "无CNY余额"
            $DeepSeekMsgTitle.Text       = "未返回人民币余额"
            $DeepSeekMsgDetail.Text      = "DeepSeek 返回列表中未包含 CNY 余额明细"
            Set-DeepSeekMsgVisual "无CNY明细" "#FFF59E0B" "#A8FFFBEB" "#80FCD34D" "#FFB45309" "仅展示人民币 · 阈值 $threshFmt" "点右上 ↻ 刷新" "状态 · 未返回 CNY 余额"
            return
        }

        $DeepSeekOkPanel.Visibility  = [System.Windows.Visibility]::Visible
        $DeepSeekMsgPanel.Visibility = [System.Windows.Visibility]::Collapsed

        if ($balObj.errorCode -eq "COOLDOWN") {
            $DeepSeekStatusNotice.Text = "冷却中"
        } elseif ($balObj.errorCode -eq "RATE_LIMITED") {
            $DeepSeekStatusNotice.Text = "频率限制"
        } elseif ($st -eq "stale") {
            $DeepSeekStatusNotice.Text = if ($IsInitialStartup) { "启动同步中..." } else { "上次快照" }
        } else {
            $updateTs = if ($balObj.updatedAt) { $balObj.updatedAt } elseif ($balObj.balanceUpdatedAt) { $balObj.balanceUpdatedAt } else { $null }
            if ($updateTs) {
                $timeStr = ([DateTimeOffset]::FromUnixTimeMilliseconds([long]$updateTs).ToLocalTime()).ToString("HH:mm")
                $DeepSeekStatusNotice.Text = "$timeStr 更新"
                $DeepSeekStatusNotice.ToolTip = $null
            } elseif ($balObj.fetchedAt) {
                $timeStr = ([DateTimeOffset]::FromUnixTimeMilliseconds([long]$balObj.fetchedAt).ToLocalTime()).ToString("HH:mm")
                $DeepSeekStatusNotice.Text = "$timeStr 读取"
                if ($balObj.hostCounter) {
                    $DeepSeekStatusNotice.ToolTip = "数据版本 $($balObj.hostCounter)"
                } else {
                    $DeepSeekStatusNotice.ToolTip = $null
                }
            } else {
                $DeepSeekStatusNotice.Text = "更新时间未知"
                if ($balObj.hostCounter) {
                    $DeepSeekStatusNotice.ToolTip = "数据版本 $($balObj.hostCounter)"
                } else {
                    $DeepSeekStatusNotice.ToolTip = $null
                }
            }
        }

        $DeepSeekCurrencyLabel.Text = "人民币 CNY · DSH"
        $DeepSeekTotalText.Text = "¥ $($cnyInfo.totalBalance)"
        $DeepSeekAvailableNotice.Text = if ($balObj.isAvailable -eq $false) { "（账户不可用）" } else { "" }

        # 开关只管提醒，判定始终执行；启动快照仍不打扰
        if ($st -eq "ok" -and (-not $IsInitialStartup)) {
            Check-LowBalanceAlert $balObj
        }

        $totNum = 0.0
        $threshVal = if ($null -ne $Config.LowBalanceCnyThreshold) { [double]$Config.LowBalanceCnyThreshold } else { 5.0 }
        $hasTotNum = [double]::TryParse([string]$cnyInfo.totalBalance, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$totNum)
        $isLowNow = [bool]($script:isLowBalance -or ($hasTotNum -and $totNum -lt $threshVal))
        $vKind = if ($balObj.isAvailable -eq $false) { "unavail" } elseif ($isLowNow) { "low" } else { "ok" }
        Update-DeepSeekBalanceRatioAndLegend $cnyInfo $vKind $isLowNow
        if ($st -eq "stale" -and $vKind -eq "ok" -and $DeepSeekFooterLeft) {
            $DeepSeekFooterLeft.Text = "● 上次缓存快照 · 待同步"
        }
    }
    } finally {
        if (Get-Command Sync-DeepSeekFontScale -ErrorAction SilentlyContinue) { Sync-DeepSeekFontScale }
    }
}

function Read-InitialBalanceSnapshot {
    $script:lastBalanceMtime = [IO.File]::GetLastWriteTimeUtc($RuntimeBalancePath)
    if ($Config.DeepSeekBalanceEnabled -eq $false) {
        $script:balanceStartupPending  = $false
        $script:balanceStartupDeadline = $null
        Apply-BalanceObject @{
            type = "balance"
            provider = "unknown"
            providerFamily = "deepseek"
            status = "dsh_disabled"
            balances = @()
            isAvailable = $false
            errorCode = "BALANCE_DISABLED"
            errorMessage = "DeepSeek 余额服务未启用（可在菜单中开启）"
        } -IsInitialStartup
        return
    }


    $script:balanceStartupPending  = $true
    $script:balanceStartupDeadline = [DateTime]::UtcNow.AddSeconds(15)

    # P1-4 & WO-35: Confirm active DSH session context before accepting balance amount
    Apply-BalanceObject @{
        type = "balance"
        provider = "unknown"
        providerFamily = "deepseek"
        status = "loading"
        balances = @()
        isAvailable = $null
        errorCode = $null
        errorMessage = "启动同步中..."
    } -IsInitialStartup

}

# ============================================================================
# 9.5. Claude Subscription Quota Rendering & Refresh (Evo 1 + Scheme B Weekly)
# ============================================================================
$script:lastClaudeQuotaObj = $null
$script:lastClaudeQuotaMtime = [DateTime]::MinValue
# A previous monitor's quota file has no verified account in this process.
if ([string]::IsNullOrWhiteSpace($env:AGENTPET_CLAUDE_QUOTA_FILE)) {
    try { $script:lastClaudeQuotaMtime = [IO.File]::GetLastWriteTimeUtc($RuntimeClaudeQuotaPath) } catch {}
}
$script:lastClaudeQuotaRefreshAt = [DateTime]::MinValue
$script:claudeQuotaRequestTimeout = $null

function Get-ClaudeSecondaryBarHex([string]$charKey) {
    switch ($charKey) {
        "claude"   { return "#FFF39B52" }
        "dragon"   { return "#FF9C94D6" }
        "gemini"   { return "#FFA496FA" }
        "deepseek" { return "#FF6CA8EB" }
        "zcode"    { return "#FF7C94D8" }
        default    { return "#FFF39B52" }
    }
}

function Build-ClaudeQuotaArcGeometry([double]$cx, [double]$cy, [double]$r, [double]$pct) {
    if ($pct -le 0.5) { return $null }
    $clamped = [Math]::Max(1.0, [Math]::Min(99.85, $pct))
    $sweepDeg = $clamped * 3.6
    $inv = [System.Globalization.CultureInfo]::InvariantCulture
    $sRad = (-90.0) * [Math]::PI / 180.0
    $eRad = ($sweepDeg - 90.0) * [Math]::PI / 180.0
    $sx = $cx + $r * [Math]::Cos($sRad)
    $sy = $cy + $r * [Math]::Sin($sRad)
    $ex = $cx + $r * [Math]::Cos($eRad)
    $ey = $cy + $r * [Math]::Sin($eRad)
    $large = if ($sweepDeg -gt 180.0) { 1 } else { 0 }
    $pathStr = "M {0},{1} A {2},{2} 0 {3} 1 {4},{5}" -f `
        $sx.ToString("0.##", $inv),
        $sy.ToString("0.##", $inv),
        $r.ToString("0.##", $inv),
        $large,
        $ex.ToString("0.##", $inv),
        $ey.ToString("0.##", $inv)
    return [System.Windows.Media.Geometry]::Parse($pathStr)
}

function Format-ClaudeQuotaResetInfo($win, [string]$kind) {
    if (-not $win) { return @{ Label = "—"; Countdown = "" } }
    $ms = 0L
    if ($null -ne $win.resetsAtMs -and [long]$win.resetsAtMs -gt 0) {
        $ms = [long]$win.resetsAtMs
    } elseif ($win.resetsAt) {
        try { $ms = ([DateTimeOffset]::Parse([string]$win.resetsAt)).ToUnixTimeMilliseconds() } catch { $ms = 0L }
    }
    if ($ms -le 0) { return @{ Label = "—"; Countdown = "" } }

    $dtLocal = [DateTimeOffset]::FromUnixTimeMilliseconds($ms).ToLocalTime()
    $nowLocal = [DateTimeOffset]::Now
    $diff = $dtLocal - $nowLocal
    if ($diff.TotalSeconds -le 0) { return @{ Label = "待刷新"; Countdown = ""; Expired = $true } }
    if ($diff.TotalMinutes -le 1) {
        if ($kind -eq "5h") { return @{ Label = "即将重置"; Countdown = "即将重置" } }
        return @{ Label = "即将重置"; Countdown = "即将重置" }
    }

    if ($kind -eq "5h") {
        $totalMin = [int][Math]::Floor($diff.TotalMinutes)
        $h = [int][Math]::Floor($totalMin / 60)
        $m = $totalMin % 60
        $lbl = if ($h -gt 0) { "${h}h${m}m 后重置" } else { "${m}m 后重置" }
        return @{ Label = $lbl; Countdown = $lbl }
    }

    $dowNames = @("周日","周一","周二","周三","周四","周五","周六")
    $dow = $dowNames[[int]$dtLocal.DayOfWeek]
    $timeStr = $dtLocal.ToString("HH:mm")
    $days = [int][Math]::Floor($diff.TotalDays)
    $remH = [int][Math]::Floor($diff.TotalHours) % 24
    $remM = [int][Math]::Floor($diff.TotalMinutes) % 60
    $cd = if ($days -gt 0) { "剩 ${days}天 ${remH}h" } elseif ($remH -gt 0) { "剩 ${remH}h${remM}m" } else { "剩 ${remM}m" }
    return @{ Label = "$dow $timeStr"; Countdown = $cd }
}

function Format-ClaudeQuotaUpdatedLabel($obj) {
    if (-not $obj) { return "" }
    $st = [string]$obj.status
    if ($st -eq "stale") { return "缓存" }
    $ts = 0L
    if ($null -ne $obj.fetchedAt -and [long]$obj.fetchedAt -gt 0) { $ts = [long]$obj.fetchedAt }
    elseif ($null -ne $obj.observedAt -and [long]$obj.observedAt -gt 0) { $ts = [long]$obj.observedAt }
    if ($ts -le 0) { return "" }
    $ageSec = ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - $ts) / 1000.0
    if ($ageSec -lt 60) { return "刚刚" }
    $mins = [int][Math]::Floor($ageSec / 60.0)
    if ($mins -lt 60) { return "${mins}分钟前" }
    $hrs = [int][Math]::Floor($mins / 60.0)
    return "${hrs}小时前"
}

function Set-ClaudeQuotaThemeColors($t, $accentBrush, $subBrush, $mutedBrush, $bodyBrush, $badgeBg, $badgeFg) {
    if (-not $ClaudeQuotaPanel -or -not $t) { return }
    $charKey = if ($Themes.ContainsKey([string]$Config.Character)) { [string]$Config.Character } else { "claude" }
    $barBrush   = $BrushConv.ConvertFromString($t.BarBrush)
    $bar2Brush  = $BrushConv.ConvertFromString((Get-ClaudeSecondaryBarHex $charKey))
    $trackBrush = $BrushConv.ConvertFromString($t.TrackBg)
    $divBrush   = $BrushConv.ConvertFromString($t.HeaderDivider)
    $ringFill   = New-Object System.Windows.Media.SolidColorBrush (New-AlphaColor 0x66 $t.HeaderGrad0)

    if ($ClaudeQuotaHeaderBanner) { $ClaudeQuotaHeaderBanner.BorderBrush = $divBrush }
    if ($ClaudeHeaderGradStop0)   { $ClaudeHeaderGradStop0.Color = $ColorConv.ConvertFromString($t.HeaderGrad0) }
    if ($ClaudeHeaderGradStop1)   { $ClaudeHeaderGradStop1.Color = $ColorConv.ConvertFromString($t.BubbleBg) }
    if ($ClaudeQuotaHeader)       { $ClaudeQuotaHeader.Foreground = $accentBrush }
    if ($ClaudePlanBadge)         { $ClaudePlanBadge.Background = $badgeBg }
    if ($ClaudePlanText)          { $ClaudePlanText.Foreground = $badgeFg }
    if ($ClaudeUpdatedText)       { $ClaudeUpdatedText.Foreground = $mutedBrush }
    if ($RefreshClaudeQuotaBtn)   { $RefreshClaudeQuotaBtn.Foreground = $accentBrush; $RefreshClaudeQuotaBtn.BorderBrush = $divBrush }
    if ($ClaudeDualOuterTrack)    { $ClaudeDualOuterTrack.Stroke = $trackBrush }
    if ($ClaudeDualInnerTrack)    { $ClaudeDualInnerTrack.Stroke = $trackBrush }
    if ($ClaudeDualDivider)       { $ClaudeDualDivider.Fill = $divBrush }
    if ($Claude5hLabel)           { $Claude5hLabel.Foreground = $bodyBrush }
    if ($Claude5hReset)           { $Claude5hReset.Foreground = $mutedBrush }
    if ($Claude7dLabel)           { $Claude7dLabel.Foreground = $bodyBrush }
    if ($Claude7dReset)           { $Claude7dReset.Foreground = $mutedBrush }
    if ($ClaudeWeeklyFill)        { $ClaudeWeeklyFill.Fill = $ringFill }
    if ($ClaudeWeeklyTrack)       { $ClaudeWeeklyTrack.Stroke = $trackBrush }
    if ($ClaudeWeeklyLabel)       { $ClaudeWeeklyLabel.Foreground = $bodyBrush }
    if ($ClaudeWeeklyBarTrack)    { $ClaudeWeeklyBarTrack.Background = $trackBrush }
    if ($ClaudeWeeklyReset)       { $ClaudeWeeklyReset.Foreground = $mutedBrush }
    if ($ClaudeWeeklyCountdown)   { $ClaudeWeeklyCountdown.Foreground = $subBrush }
    if ($ClaudeEmptyRing)         { $ClaudeEmptyRing.Fill = $ringFill; $ClaudeEmptyRing.Stroke = $trackBrush }
    if ($ClaudeEmptyTitle)        { $ClaudeEmptyTitle.Foreground = $bodyBrush }
    if ($ClaudeEmptySub)          { $ClaudeEmptySub.Foreground = $mutedBrush }
    if ($ClaudeQuotaFooter)       { $ClaudeQuotaFooter.BorderBrush = $divBrush }

    if ($script:lastClaudeQuotaObj) {
        Apply-ClaudeQuotaObject $script:lastClaudeQuotaObj
    } else {
        if ($ClaudeQuotaRibbon)    { $ClaudeQuotaRibbon.Background = $barBrush }
        if ($ClaudeDualOuterArc)   { $ClaudeDualOuterArc.Stroke = $bar2Brush }
        if ($ClaudeDualInnerArc)   { $ClaudeDualInnerArc.Stroke = $barBrush }
        if ($ClaudeWeeklyArc)      { $ClaudeWeeklyArc.Stroke = $barBrush }
        if ($ClaudeFooterText)     { $ClaudeFooterText.Foreground = $subBrush }
    }
}

function Sync-ClaudeQuotaFontScale {
    if (-not $ClaudeQuotaPanel) { return }
    $fs = if ($Config.FontScale) { [double]$Config.FontScale } else { 1.0 }
    if ($fs -lt 0.80) { $fs = 0.80 }
    if ($fs -gt 1.40) { $fs = 1.40 }
    $hdrFs  = [Math]::Min(1.12, $fs)
    $rowFs  = [Math]::Min(1.10, $fs)
    $subFs  = [Math]::Min(1.08, $fs)
    $pctFs  = [Math]::Min(1.08, $fs)
    $bigPct = [Math]::Min(1.06, $fs)

    if ($ClaudeQuotaHeader)     { $ClaudeQuotaHeader.FontSize     = [Math]::Round(12.0 * $hdrFs, 2) }
    if ($ClaudePlanText)        { $ClaudePlanText.FontSize        = [Math]::Round(9.0 * $subFs, 2) }
    if ($ClaudeStatusChipText)  { $ClaudeStatusChipText.FontSize  = [Math]::Round(8.8 * $subFs, 2) }
    if ($ClaudeUpdatedText)     { $ClaudeUpdatedText.FontSize     = [Math]::Round(9.0 * $subFs, 2) }
    if ($Claude5hLabel)         { $Claude5hLabel.FontSize         = [Math]::Round(10.8 * $rowFs, 2) }
    if ($Claude5hReset)         { $Claude5hReset.FontSize         = [Math]::Round(8.8 * $subFs, 2) }
    if ($Claude5hPct)           { $Claude5hPct.FontSize           = [Math]::Round(16.2 * $pctFs, 2) }
    if ($Claude7dLabel)         { $Claude7dLabel.FontSize         = [Math]::Round(10.8 * $rowFs, 2) }
    if ($Claude7dReset)         { $Claude7dReset.FontSize         = [Math]::Round(8.8 * $subFs, 2) }
    if ($Claude7dPct)           { $Claude7dPct.FontSize           = [Math]::Round(16.2 * $pctFs, 2) }
    if ($ClaudeWeeklyLabel)     { $ClaudeWeeklyLabel.FontSize     = [Math]::Round(11.2 * $rowFs, 2) }
    if ($ClaudeWeeklyPct)       { $ClaudeWeeklyPct.FontSize       = [Math]::Round(22.0 * $bigPct, 2) }
    if ($ClaudeWeeklyReset)     { $ClaudeWeeklyReset.FontSize     = [Math]::Round(9.2 * $subFs, 2) }
    if ($ClaudeWeeklyCountdown) { $ClaudeWeeklyCountdown.FontSize = [Math]::Round(9.2 * $subFs, 2) }
    if ($ClaudeEmptyTitle)      { $ClaudeEmptyTitle.FontSize      = [Math]::Round(11.4 * $rowFs, 2) }
    if ($ClaudeEmptySub)        { $ClaudeEmptySub.FontSize        = [Math]::Round(9.4 * $subFs, 2) }
    if ($ClaudeFooterText)      { $ClaudeFooterText.FontSize      = [Math]::Round(9.3 * $subFs, 2) }
}

function Request-ClaudeQuotaRefresh([switch]$Silent) {
    $now = [DateTime]::UtcNow
    if ($Config.ClaudeQuotaEnabled -eq $false) {
        Apply-ClaudeQuotaObject @{ ok = $false; status = "disabled"; layoutMode = "empty" }
        return
    }
    if (-not $Silent -and $script:lastClaudeQuotaObj.errorCode -in @("HTTP_429", "HTTP_503") -and (Show-ClaudeQuotaRetryFeedback $script:lastClaudeQuotaObj $now)) { return }
    if ($script:claudeQuotaRequestTimeout -and $now -le $script:claudeQuotaRequestTimeout) { return }
    $span = ($now - $script:lastClaudeQuotaRefreshAt).TotalSeconds
    if ($span -lt 5.0) {
        if (-not $Silent -and $ClaudeUpdatedText) {
            $script:claudeLocalCooldown = $true
            $script:claudeRetryFeedbackUntil = $script:lastClaudeQuotaRefreshAt.AddSeconds(5)
            Update-BubbleActionFeedback $now
        }
        return
    }
    try {
        [System.IO.File]::WriteAllText($RefreshClaudeQuotaFlagPath, [Guid]::NewGuid().ToString('N'), [System.Text.Encoding]::UTF8)
        $script:lastClaudeQuotaRefreshAt = $now
        if (-not $Silent) {
            $script:claudeQuotaRequestTimeout = $now.AddSeconds(15.0)
            Set-RefreshButtonBusy $RefreshClaudeQuotaBtn $true
            if ($ClaudeUpdatedText) { $ClaudeUpdatedText.Text = "刷新中..." }
        }
    } catch {
        Log-Throttled "ClaudeQuotaRefresh" "写入 Claude 额度刷新标记失败：$($_.Exception.Message)" 30
        if (-not $Silent) {
            $script:claudeQuotaRequestTimeout = $null
            Set-RefreshButtonBusy $RefreshClaudeQuotaBtn $false
            if ($ClaudeUpdatedText) { $ClaudeUpdatedText.Text = "请求失败" }
        }
    }
}

function Build-ClaudeQuotaFooterText($obj) {
    $parts = @()
    $fiveExhausted = ($obj.fiveHour -and $null -ne $obj.fiveHour.remainingPercent -and [int]$obj.fiveHour.remainingPercent -le 0)
    $weekExhausted = ($obj.sevenDay -and $null -ne $obj.sevenDay.remainingPercent -and [int]$obj.sevenDay.remainingPercent -le 0)
    if ($fiveExhausted -and $weekExhausted) {
        $parts += "5h 与每周额度耗尽"
    } elseif ($fiveExhausted) {
        $parts += "5h 额度耗尽"
    } elseif ($weekExhausted) {
        $parts += "每周额度耗尽"
    } elseif ($obj.isLow) {
        if ($obj.isFiveHourLow) { $parts += "5h 额度紧张" }
        elseif ($obj.isSevenDayLow) { $parts += "每周额度紧张" }
    }
    if ($obj.extraUsage) {
        if ([bool]$obj.extraUsage.isEnabled) {
            if ($null -ne $obj.extraUsage.usedUsd) {
                $usdStr = ([double]$obj.extraUsage.usedUsd).ToString("0.00", [System.Globalization.CultureInfo]::InvariantCulture)
                $parts += "超额已开 `$$usdStr"
            } else {
                $parts += "超额按量已开启"
            }
        } elseif (-not $obj.isLow) {
            $parts += "超额按量未开启"
        }
    }
    if ($obj.sonnet -and $null -ne $obj.sonnet.remainingPercent) {
        $parts += "Sonnet $([int]$obj.sonnet.remainingPercent)%"
    }
    if ($parts.Count -eq 0) {
        return "数据来自本机 Claude Code 凭证"
    }
    return ($parts -join " · ")
}

function Apply-ClaudeQuotaObject($obj) {
    if (-not $ClaudeQuotaPanel) { return }
    $script:lastClaudeQuotaObj = $obj
    if ($script:claudeQuotaRequestTimeout -and $obj.errorCode -in @("HTTP_429", "HTTP_503")) {
        [void](Show-ClaudeQuotaRetryFeedback $obj ([DateTime]::UtcNow))
    }
    if (-not $obj.refreshing -and $obj.status -ne "refreshing" -and $obj.errorCode -ne "CACHE_EXPIRED") {
    $script:claudeQuotaRequestTimeout = $null
    Set-RefreshButtonBusy $RefreshClaudeQuotaBtn $false
    }

    $t = Get-CurrentTheme
    $charKey = if ($Themes.ContainsKey([string]$Config.Character)) { [string]$Config.Character } else { "claude" }
    $accentBrush = $BrushConv.ConvertFromString($t.Accent)
    $subBrush    = $BrushConv.ConvertFromString($t.SubText)
    $mutedBrush  = $BrushConv.ConvertFromString($t.MutedText)
    $barBrush    = $BrushConv.ConvertFromString($t.BarBrush)
    $bar2Hex     = Get-ClaudeSecondaryBarHex $charKey
    $bar2Brush   = $BrushConv.ConvertFromString($bar2Hex)
    $critHex     = if ($t.QuotaCritical) { $t.QuotaCritical } else { "#FFCF3628" }
    $critBrush   = $BrushConv.ConvertFromString($critHex)
    $warnAmber   = $BrushConv.ConvertFromString("#FFF59E0B")
    $warnAmberFg = $BrushConv.ConvertFromString("#FFB45309")
    $warnAmberBg = $BrushConv.ConvertFromString("#22F59E0B")
    $warnAmberBd = $BrushConv.ConvertFromString("#66F59E0B")

    $isDisabled = ($Config.ClaudeQuotaEnabled -eq $false) -or ($obj -and [string]$obj.status -eq "disabled")
    if ($isDisabled -or -not $obj -or (-not [bool]$obj.ok)) {
        if ($ClaudeDualView)   { $ClaudeDualView.Visibility   = [System.Windows.Visibility]::Collapsed }
        if ($ClaudeWeeklyView) { $ClaudeWeeklyView.Visibility = [System.Windows.Visibility]::Collapsed }
        if ($ClaudeEmptyView)  { $ClaudeEmptyView.Visibility  = [System.Windows.Visibility]::Visible }
        if ($ClaudePlanBadge)  { $ClaudePlanBadge.Visibility  = [System.Windows.Visibility]::Collapsed }
        if ($ClaudeUpdatedText){ $ClaudeUpdatedText.Text      = "" }

        $st = if ($isDisabled) { "disabled" } elseif ($obj -and $obj.status) { [string]$obj.status } else { "unauthenticated" }
        $chipText = "未登录"
        $titleText = "未检测到 Claude 登录"
        $subText = "完成后点击右上 ↻ 刷新额度"
        $footText = "不展示无法确认归属的旧额度缓存"
        $ribbonBrush = $warnAmber

        switch ($st) {
            "disabled" {
                $chipText = "已停用"
                $titleText = "Claude 额度已停用"
                $subText = "可在托盘的「额度显示」重新启用"
                $footText = "已暂停本地凭证检测与额度轮询"
                $ribbonBrush = $mutedBrush
            }
            "expired" {
                $chipText = "凭证过期"
                $titleText = "Claude 登录凭证已过期"
                $subText = "请在 Claude Code 重新登录后点 ↻"
                $footText = "已清除旧额度，避免展示失效或他号数据"
                $ribbonBrush = $critBrush
            }
            "refreshing" {
                $chipText = "刷新中"
                $titleText = "正在读取 Claude 额度"
                $subText = "请稍候，正在更新当前账号"
                $footText = "已隐藏上次会话的额度"
                $ribbonBrush = $mutedBrush
            }
            "rate_limited" {
                $chipText = "限流退避"
                $titleText = "请求过于频繁"
                $retry = Get-ClaudeQuotaRetryText $obj ([DateTime]::UtcNow)
                $subText = if ($retry) { "预计$retry" } else { "已自动进入冷却，稍后将自动重试" }
                $footText = "为保护账号频率限制，暂不连续重试"
                if ($obj.errorCode -eq "HTTP_503") {
                    $chipText = "稍后重试"
                    $titleText = "Claude 服务暂时不可用"
                    $footText = "服务恢复后自动更新额度"
                }
                $ribbonBrush = $warnAmber
            }
            "error" {
                $chipText = "异常"
                $titleText = "Claude 额度拉取失败"
                $subText = if ($obj.message) { [string]$obj.message } else { "请检查网络后点击右上 ↻ 重试" }
                $footText = "本次查询失败，未展示过时或未知缓存"
                $ribbonBrush = $critBrush
            }
        }

        if ($ClaudeStatusChip) {
            $ClaudeStatusChip.Visibility = [System.Windows.Visibility]::Visible
            $ClaudeStatusChip.Background = $warnAmberBg
            $ClaudeStatusChip.BorderBrush = $warnAmberBd
        }
        if ($ClaudeStatusChipText) { $ClaudeStatusChipText.Text = $chipText; $ClaudeStatusChipText.Foreground = $warnAmberFg }
        if ($ClaudeEmptyTitle)     { $ClaudeEmptyTitle.Text = $titleText }
        if ($ClaudeEmptySub)       { $ClaudeEmptySub.Text = $subText }
        if ($ClaudeFooterText)     { $ClaudeFooterText.Text = $footText; $ClaudeFooterText.Foreground = $mutedBrush }
        if ($ClaudeQuotaRibbon)    { $ClaudeQuotaRibbon.Background = $ribbonBrush }
        Sync-ClaudeQuotaFontScale
        return
    }

    # Authenticated OK / Stale state
    if ($ClaudeStatusChip) { $ClaudeStatusChip.Visibility = [System.Windows.Visibility]::Collapsed }
    $planLabel = if ($obj.planLabel) { [string]$obj.planLabel } else { "" }
    if ($ClaudePlanBadge -and $ClaudePlanText) {
        if (-not [string]::IsNullOrWhiteSpace($planLabel)) {
            $ClaudePlanText.Text = $planLabel
            $ClaudePlanBadge.Visibility = [System.Windows.Visibility]::Visible
        } else {
            $ClaudePlanBadge.Visibility = [System.Windows.Visibility]::Collapsed
        }
    }
    if ($ClaudeUpdatedText) { $ClaudeUpdatedText.Text = Format-ClaudeQuotaUpdatedLabel $obj }

    $r5 = Format-ClaudeQuotaResetInfo $obj.fiveHour "5h"
    $r7 = Format-ClaudeQuotaResetInfo $obj.sevenDay "7d"
    $is5hLow = $obj.isFiveHourLow -and -not $r5.Expired
    $is7dLow = $obj.isSevenDayLow -and -not $r7.Expired
    $isLow = $is5hLow -or $is7dLow
    if ($ClaudeQuotaRibbon) { $ClaudeQuotaRibbon.Background = if ($isLow) { $critBrush } else { $barBrush } }
    if ($ClaudeFooterText) {
        $ClaudeFooterText.Text = if ($r5.Expired -or $r7.Expired) { "额度窗口已重置，待刷新" } else { Build-ClaudeQuotaFooterText $obj }
        $ClaudeFooterText.Foreground = if ($isLow) { $critBrush } else { $subBrush }
    }

    $layout = if ($obj.layoutMode) { [string]$obj.layoutMode } else { "dual" }
    if ($layout -eq "dual" -and $obj.fiveHour -and $obj.sevenDay) {
        if ($ClaudeDualView)   { $ClaudeDualView.Visibility   = [System.Windows.Visibility]::Visible }
        if ($ClaudeWeeklyView) { $ClaudeWeeklyView.Visibility = [System.Windows.Visibility]::Collapsed }
        if ($ClaudeEmptyView)  { $ClaudeEmptyView.Visibility  = [System.Windows.Visibility]::Collapsed }

        $p5 = [int]$obj.fiveHour.remainingPercent
        $p7 = [int]$obj.sevenDay.remainingPercent
        if ($r5.Expired) { $p5 = 0 }
        if ($r7.Expired) { $p7 = 0 }
        $c5Brush = if ($is5hLow) { $critBrush } else { $barBrush }
        $c7Brush = if ($is7dLow) { $critBrush } else { $bar2Brush }
        $c7TextBrush = if ($is7dLow) { $critBrush } else { $accentBrush }

        if ($ClaudeDualOuterArc) {
            $ClaudeDualOuterArc.Stroke = $c7Brush
            $ClaudeDualOuterArc.Data = Build-ClaudeQuotaArcGeometry 34 34 28.0 $p7
        }
        if ($ClaudeDualInnerArc) {
            $ClaudeDualInnerArc.Stroke = $c5Brush
            $ClaudeDualInnerArc.Data = Build-ClaudeQuotaArcGeometry 34 34 19.5 $p5
        }

        if ($Claude5hDot)   { $Claude5hDot.Fill = $c5Brush }
        if ($Claude5hReset) { $Claude5hReset.Text = $r5.Label }
        if ($Claude5hPct)   { $Claude5hPct.Text = if ($r5.Expired) { "—" } else { "$p5%" }; $Claude5hPct.Foreground = $c5Brush }
        if ($Claude7dDot)   { $Claude7dDot.Fill = $c7Brush }
        if ($Claude7dReset) { $Claude7dReset.Text = $r7.Label }
        if ($Claude7dPct)   { $Claude7dPct.Text = if ($r7.Expired) { "—" } else { "$p7%" }; $Claude7dPct.Foreground = $c7TextBrush }
    } else {
        # Scheme B: Single thick outer ring + 30px role stamp + gradient mini progress bar & countdown (no extra badge)
        if ($ClaudeDualView)   { $ClaudeDualView.Visibility   = [System.Windows.Visibility]::Collapsed }
        if ($ClaudeWeeklyView) { $ClaudeWeeklyView.Visibility = [System.Windows.Visibility]::Visible }
        if ($ClaudeEmptyView)  { $ClaudeEmptyView.Visibility  = [System.Windows.Visibility]::Collapsed }

        $useFiveHour = ($layout -eq "five_hour_only" -and $obj.fiveHour -and (-not $obj.sevenDay))
        $win = if ($useFiveHour) { $obj.fiveHour } else { $obj.sevenDay }
        $ri = if ($useFiveHour) { $r5 } else { $r7 }
        $pct = if ($win -and -not $ri.Expired) { [int]$win.remainingPercent } else { 0 }
        $singleLow = if ($useFiveHour) { $is5hLow } else { $is7dLow }
        $ringBrush = if ($singleLow) { $critBrush } else { $barBrush }
        $pctBrush  = if ($singleLow) { $critBrush } else { $accentBrush }

        if ($ClaudeWeeklyLabel) { $ClaudeWeeklyLabel.Text = if ($useFiveHour) { "5 小时剩余" } else { "每周剩余" } }
        if ($ClaudeWeeklyArc) {
            $ClaudeWeeklyArc.Stroke = $ringBrush
            $ClaudeWeeklyArc.Data = Build-ClaudeQuotaArcGeometry 34 34 26.5 $pct
        }
        if ($ClaudeWeeklyPct) {
            $ClaudeWeeklyPct.Text = if ($ri.Expired) { "—" } else { "$pct%" }
            $ClaudeWeeklyPct.Foreground = $pctBrush
        }
        if ($ClaudeWeeklyBarFillCol -and $ClaudeWeeklyBarRemCol) {
            $fillW = [Math]::Max(0.0, [Math]::Min(100.0, [double]$pct))
            $ClaudeWeeklyBarFillCol.Width = [System.Windows.GridLength]::new($fillW, [System.Windows.GridUnitType]::Star)
            $ClaudeWeeklyBarRemCol.Width  = [System.Windows.GridLength]::new([Math]::Max(0.0, 100.0 - $fillW), [System.Windows.GridUnitType]::Star)
        }
        if ($ClaudeWeeklyBarStop0 -and $ClaudeWeeklyBarStop1) {
            if ($singleLow) {
                $ClaudeWeeklyBarStop0.Color = $ColorConv.ConvertFromString($critHex)
                $ClaudeWeeklyBarStop1.Color = $ColorConv.ConvertFromString($critHex)
            } else {
                $ClaudeWeeklyBarStop0.Color = $ColorConv.ConvertFromString($bar2Hex)
                $ClaudeWeeklyBarStop1.Color = $ColorConv.ConvertFromString($t.BarBrush)
            }
        }

        if ($ClaudeWeeklyReset)     { $ClaudeWeeklyReset.Text = if ($useFiveHour -or -not $ri.Countdown -or $ri.Label -eq $ri.Countdown) { $ri.Label } else { "$($ri.Label) 重置" } }
        if ($ClaudeWeeklyCountdown) { $ClaudeWeeklyCountdown.Text = if ($useFiveHour -or $ri.Label -eq $ri.Countdown) { "" } else { $ri.Countdown } }
    }
    Sync-ClaudeQuotaFontScale
}

function Get-NextBubbleCycleMode([string]$cur) {
    $order = [System.Collections.Generic.List[string]]::new()
    if ($Config.CodexQuotaEnabled -ne $false) { $order.Add("quota") }
    if ($Config.ClaudeQuotaEnabled -ne $false) { $order.Add("claude") }
    if ($Config.DeepSeekBalanceEnabled -ne $false) { $order.Add("deepseek") }
    $order.Add("quote")
    $idx = $order.IndexOf($cur)
    if ($idx -lt 0) { return $order[0] }
    return $order[($idx + 1) % $order.Count]
}

function Ensure-ValidDefaultBubbleMode {
    $Config.BubbleMode = Get-ValidDefaultBubbleMode
    if ($script:currentBubblePanel -notin @("quota", "claude", "deepseek") -or (Test-BubbleModeEnabled $script:currentBubblePanel)) { return }

    Stop-UserBubbleInspection
    if ($script:agentBusy) {
        Set-ActiveBubblePanel "work"
        if ($script:isBubbleOpen -and (-not $script:manualBubbleHidden)) { Show-Bubble 0 }
    } else {
        Set-ActiveBubblePanel $Config.BubbleMode
        if ($script:isBubbleOpen) {
            if ($Config.BubbleMode -eq "quote") {
                Set-QuoteDisplayText (Get-RandomCharacterQuote $Config.Character) -Animate
            }
            Show-Bubble 5.5
        }
    }
}

function Sync-QuotaDisplayMenus {
    $showCodex  = ($Config.CodexQuotaEnabled -ne $false)
    $showClaude = ($Config.ClaudeQuotaEnabled -ne $false)
    $showDsh    = ($Config.DeepSeekBalanceEnabled -ne $false)

    if ($script:TrayMenu -and $script:TrayMenu.Tag) {
        $tm = $script:TrayMenu.Tag
        if ($tm.CodexEnable)  { $tm.CodexEnable.Checked  = $showCodex }
        if ($tm.ClaudeEnable) { $tm.ClaudeEnable.Checked = $showClaude }
        if ($tm.DshEnable)    { $tm.DshEnable.Checked    = $showDsh }
        if ($tm.QuotaItem)    { $tm.QuotaItem.Available    = $showCodex }
        if ($tm.ClaudeItem)   { $tm.ClaudeItem.Available   = $showClaude }
        if ($tm.DeepSeekItem) { $tm.DeepSeekItem.Available = $showDsh }
        if ($tm.DefQuota)     { $tm.DefQuota.Available     = $showCodex }
        if ($tm.DefClaude)    { $tm.DefClaude.Available    = $showClaude }
        if ($tm.DefDeepseek)  { $tm.DefDeepseek.Available  = $showDsh }
    }
    if ($script:WpfShowQuotaItem)       { $script:WpfShowQuotaItem.Visibility       = if ($showCodex)  { 'Visible' } else { 'Collapsed' } }
    if ($script:WpfShowClaudeQuotaItem) { $script:WpfShowClaudeQuotaItem.Visibility = if ($showClaude) { 'Visible' } else { 'Collapsed' } }
    if ($script:WpfShowDeepSeekItem)    { $script:WpfShowDeepSeekItem.Visibility    = if ($showDsh)    { 'Visible' } else { 'Collapsed' } }
    if ($Window -and $Window.ContextMenu) {
        foreach ($item in $Window.ContextMenu.Items) {
            if ($item.Tag -eq "BubbleDefaultMenu") {
                foreach ($choice in $item.Items) {
                    $k = [string]$choice.Tag
                    if ($k -eq "quota")       { $choice.Visibility = if ($showCodex)  { 'Visible' } else { 'Collapsed' } }
                    elseif ($k -eq "claude")  { $choice.Visibility = if ($showClaude) { 'Visible' } else { 'Collapsed' } }
                    elseif ($k -eq "deepseek"){ $choice.Visibility = if ($showDsh)    { 'Visible' } else { 'Collapsed' } }
                }
            }
        }
    }
}

# ============================================================================
# 9.6. Auto-Start, Manual Update Check & Focus Waiting Agent Window
# ============================================================================
$script:AutoStartRegPath = "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run"
$script:AutoStartRegName = "AgentPet"
$script:GitHubRepoSlug   = "uoweme325/AgentPet"
$script:GitHubLatestApi  = "https://api.github.com/repos/uoweme325/AgentPet/releases/latest"
$script:GitHubReleasesUrl = "https://github.com/uoweme325/AgentPet/releases"
$script:updateCheckInFlight = $false

function Get-AutoStartCommand {
    $vbs = Join-Path $BaseDir "launch.vbs"
    return "wscript.exe `"$vbs`""
}

function Get-AutoStartEnabled(
    [string]$RegistryPath = $script:AutoStartRegPath,
    [string]$ValueName = $script:AutoStartRegName
) {
    try {
        if (-not (Test-Path -LiteralPath $RegistryPath -ErrorAction Stop)) { return $false }
        $props = Get-ItemProperty -LiteralPath $RegistryPath -ErrorAction Stop
        $command = [string]$props.$ValueName
        return [string]::Equals($command.Trim(), (Get-AutoStartCommand), [StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

function Set-AutoStartEnabled(
    [bool]$Enable,
    [string]$RegistryPath = $script:AutoStartRegPath,
    [string]$ValueName = $script:AutoStartRegName
) {
    try {
        if ($Enable) {
            if (-not (Test-Path -LiteralPath $RegistryPath -ErrorAction Stop)) {
                [void](New-Item -Path $RegistryPath -Force -ErrorAction Stop)
            }
            $command = Get-AutoStartCommand
            Set-ItemProperty -LiteralPath $RegistryPath -Name $ValueName -Value $command -Type String -Force -ErrorAction Stop
        } elseif (Test-Path -LiteralPath $RegistryPath -ErrorAction Stop) {
            $props = Get-ItemProperty -LiteralPath $RegistryPath -ErrorAction Stop
            if ($null -ne $props.PSObject.Properties[$ValueName]) {
                Remove-ItemProperty -LiteralPath $RegistryPath -Name $ValueName -Force -ErrorAction Stop
            }
        }
        return $true
    } catch {
        Log-Throttled "AutoStart" "修改开机自启失败：$($_.Exception.Message)" 10
        return $false
    }
}

function Compare-SemVer([string]$Current, [string]$Latest) {
    $number = '(?:0|[1-9][0-9]*)'
    $parts = '[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*'
    $pattern = "\A[vV]?(?<core>$number\.$number\.$number)(?:-(?<pre>$parts))?(?:\+$parts)?\z"
    $left = [regex]::Match($Current.Trim(), $pattern)
    $right = [regex]::Match($Latest.Trim(), $pattern)
    if (-not $left.Success -or -not $right.Success) { return $null }

    $leftPre = $left.Groups['pre'].Value
    $rightPre = $right.Groups['pre'].Value
    if ($leftPre -match '(?:^|\.)0[0-9]+(?:\.|$)' -or $rightPre -match '(?:^|\.)0[0-9]+(?:\.|$)') { return $null }

    # Valid numeric identifiers have no leading zeroes, so length then ordinal comparison works without overflow.
    $leftCore = $left.Groups['core'].Value.Split('.')
    $rightCore = $right.Groups['core'].Value.Split('.')
    for ($i = 0; $i -lt $leftCore.Count; $i++) {
        $comparison = $leftCore[$i].Length.CompareTo($rightCore[$i].Length)
        if ($comparison -eq 0) { $comparison = [Math]::Sign([string]::CompareOrdinal($leftCore[$i], $rightCore[$i])) }
        if ($comparison -ne 0) { return $comparison }
    }

    if (-not $leftPre -or -not $rightPre) {
        return ([int][bool]$rightPre).CompareTo([int][bool]$leftPre)
    }
    $leftIdentifiers = $leftPre.Split('.')
    $rightIdentifiers = $rightPre.Split('.')
    for ($i = 0; $i -lt [Math]::Min($leftIdentifiers.Count, $rightIdentifiers.Count); $i++) {
        $a = $leftIdentifiers[$i]
        $b = $rightIdentifiers[$i]
        $aIsNumber = $a -match '\A[0-9]+\z'
        $bIsNumber = $b -match '\A[0-9]+\z'
        if ($aIsNumber -ne $bIsNumber) { return ([int]$bIsNumber).CompareTo([int]$aIsNumber) }
        if ($aIsNumber) {
            $comparison = $a.Length.CompareTo($b.Length)
            if ($comparison -ne 0) { return $comparison }
        }
        $comparison = [Math]::Sign([string]::CompareOrdinal($a, $b))
        if ($comparison -ne 0) { return $comparison }
    }
    return $leftIdentifiers.Count.CompareTo($rightIdentifiers.Count)
}

function Test-SafeGitHubReleaseUrl([string]$Url) {
    $uri = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri)) { return $false }
    if ($uri.Scheme -ne "https" -or $uri.Host -ne "github.com" -or (-not $uri.IsDefaultPort) -or $uri.UserInfo -or $uri.Query -or $uri.Fragment) {
        return $false
    }
    $releasePath = [regex]::Escape("/$script:GitHubRepoSlug/releases")
    return $uri.AbsolutePath -match "\A$releasePath(?:/latest|/tag/(?:[0-9A-Za-z.+_-]|%2B)+)?/?\z"
}

function Format-ReleaseNotesPreview([string]$Body, [int]$MaxLines = 6) {
    if ([string]::IsNullOrWhiteSpace($Body)) { return "" }
    $lines = ($Body -split "`r?`n") | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" -and $_ -notmatch '^#{1,3}\s*$' }
    $picked = @($lines | Select-Object -First $MaxLines)
    if ($picked.Count -eq 0) { return "" }
    $preview = $picked -join "`n"
    if ($preview.Length -gt 320) { $preview = $preview.Substring(0, 317) + "..." }
    return $preview
}

function Show-AgentPetUpdateDialog {
    param(
        [string]$Kind = "info",          # "latest" | "update" | "error" | "info"
        [string]$Heading = "检查更新",
        [string]$Message = "",
        [string]$CurrentVersion = "",
        [string]$LatestVersion = "",
        [string]$Notes = "",
        [string]$PrimaryText = "知道了",
        [string]$SecondaryText = ""
    )
    try {
        $t = Get-CurrentTheme
        $bgHex      = if ($t.BubbleBg)      { [string]$t.BubbleBg }      else { "#FFFBF5" }
        $borderHex  = if ($t.BubbleBorder)  { [string]$t.BubbleBorder }  else { "#F0DCC8" }
        $accentHex  = if ($t.Accent)        { [string]$t.Accent }        else { "#D97736" }
        $badgeBgHex = if ($t.BadgeBg)       { [string]$t.BadgeBg }       else { "#FFF0E2" }
        $hoverHex   = if ($t.HoverBg)       { [string]$t.HoverBg }       else { "#FCE6D4" }
        $bodyHex    = if ($t.BodyText)      { [string]$t.BodyText }      else { "#33261E" }
        $mutedHex   = if ($t.MutedText)     { [string]$t.MutedText }     else { "#8A7668" }
        $dividerHex = if ($t.HeaderDivider) { [string]$t.HeaderDivider } else { "#EFE2D4" }

        $statusStyle = switch ($Kind) {
            "latest" { @{ Glyph = "M 6,13 L 10.5,17.5 L 18.5,8.5"; IconBg = "#E8F7EE"; IconFg = "#1E8E5A"; PillText = "已是最新" } }
            "update" { @{ Glyph = "M 12,18 V 7 M 7.5,11.5 L 12,7 L 16.5,11.5"; IconBg = $badgeBgHex; IconFg = $accentHex; PillText = "有新版本" } }
            "error"  { @{ Glyph = "M 12,7.5 V 13.5 M 12,17 V 17.2"; IconBg = "#FDECEC"; IconFg = "#C94452"; PillText = "检查失败" } }
            default  { @{ Glyph = "M 12,11 V 17 M 12,7.5 V 7.7"; IconBg = $badgeBgHex; IconFg = $accentHex; PillText = "提示" } }
        }

        $xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="AgentPet 检查更新"
        Width="424" SizeToContent="Height"
        WindowStyle="None" ResizeMode="NoResize"
        AllowsTransparency="True" Background="Transparent"
        WindowStartupLocation="CenterScreen"
        ShowInTaskbar="False" Topmost="True"
        FontFamily="Microsoft YaHei UI, Segoe UI" UseLayoutRounding="True">
  <Window.Resources>
    <Style x:Key="PrimaryBtn" TargetType="Button">
      <Setter Property="Background" Value="$accentHex"/>
      <Setter Property="Foreground" Value="#FFFFFF"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Padding" Value="18,8"/>
      <Setter Property="MinWidth" Value="88"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Bd" Background="{TemplateBinding Background}" CornerRadius="9" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Bd" Property="Opacity" Value="0.88"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="Bd" Property="Opacity" Value="0.76"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="SecondaryBtn" TargetType="Button">
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="$bodyHex"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="Padding" Value="15,8"/>
      <Setter Property="MinWidth" Value="78"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="BorderBrush" Value="$dividerHex"/>
      <Setter Property="BorderThickness" Value="1"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Bd" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}"
                    BorderThickness="{TemplateBinding BorderThickness}" CornerRadius="9" Padding="{TemplateBinding Padding}">
              <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Bd" Property="Background" Value="$hoverHex"/>
                <Setter Property="Foreground" Value="$accentHex"/>
              </Trigger>
              <Trigger Property="IsPressed" Value="True">
                <Setter TargetName="Bd" Property="Opacity" Value="0.78"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="CloseIconBtn" TargetType="Button">
      <Setter Property="Width" Value="28"/>
      <Setter Property="Height" Value="28"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="$mutedHex"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="Bd" Background="{TemplateBinding Background}" CornerRadius="8">
              <Path Data="M 9,9 L 17,17 M 17,9 L 9,17" Width="26" Height="26"
                    Stroke="{TemplateBinding Foreground}" StrokeThickness="1.6"
                    StrokeStartLineCap="Round" StrokeEndLineCap="Round"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="Bd" Property="Background" Value="$hoverHex"/>
                <Setter Property="Foreground" Value="$accentHex"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>
  <Grid Margin="18">
    <Border Background="$bgHex" BorderBrush="$borderHex" BorderThickness="1.2" CornerRadius="16">
      <Border.Effect>
        <DropShadowEffect BlurRadius="22" ShadowDepth="4" Direction="270" Opacity="0.16" Color="#201830"/>
      </Border.Effect>
      <StackPanel>
        <!-- Top Brand / Drag Header -->
        <Grid x:Name="DragBar" Background="Transparent" Margin="20,14,12,8">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
            <Ellipse Width="7" Height="7" Fill="$accentHex" Margin="0,0,7,0" VerticalAlignment="Center"/>
            <TextBlock Text="AgentPet · 检查更新" FontSize="12" FontWeight="SemiBold" Foreground="$mutedHex" VerticalAlignment="Center"/>
          </StackPanel>
          <Button x:Name="CloseBtn" Grid.Column="1" Style="{StaticResource CloseIconBtn}" ToolTip="关闭"/>
        </Grid>

        <!-- Main Status Row -->
        <Grid Margin="20,4,20,12">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*"/>
          </Grid.ColumnDefinitions>
          <Border Width="42" Height="42" CornerRadius="21" Background="$($statusStyle.IconBg)" VerticalAlignment="Top" Margin="0,2,14,0">
            <Path Data="$($statusStyle.Glyph)" Width="24" Height="24" Stretch="None"
                  Stroke="$($statusStyle.IconFg)" StrokeThickness="2.2"
                  StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round"
                  HorizontalAlignment="Center" VerticalAlignment="Center"/>
          </Border>
          <StackPanel Grid.Column="1" VerticalAlignment="Center">
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center" Margin="0,0,0,4">
              <TextBlock x:Name="HeadingText" FontSize="16" FontWeight="Bold" Foreground="$bodyHex" VerticalAlignment="Center"/>
              <Border Background="$($statusStyle.IconBg)" CornerRadius="9" Padding="8,2" Margin="8,0,0,0" VerticalAlignment="Center">
                <TextBlock Text="$($statusStyle.PillText)" FontSize="10.5" FontWeight="SemiBold" Foreground="$($statusStyle.IconFg)"/>
              </Border>
            </StackPanel>
            <TextBlock x:Name="MessageText" FontSize="13" Foreground="$mutedHex" TextWrapping="Wrap" LineHeight="20"/>
          </StackPanel>
        </Grid>

        <!-- Version Comparison Strip -->
        <Border x:Name="VersionStrip" Visibility="Collapsed" Margin="20,0,20,12" Padding="12,10"
                Background="$badgeBgHex" CornerRadius="10">
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="*"/>
              <ColumnDefinition Width="Auto"/>
              <ColumnDefinition Width="*"/>
            </Grid.ColumnDefinitions>
            <StackPanel HorizontalAlignment="Center">
              <TextBlock Text="当前版本" FontSize="11" Foreground="$mutedHex" HorizontalAlignment="Center"/>
              <TextBlock x:Name="CurVerText" FontSize="14.5" FontWeight="Bold" Foreground="$bodyHex" HorizontalAlignment="Center" Margin="0,2,0,0"/>
            </StackPanel>
            <Border Grid.Column="1" Width="1" Background="$dividerHex" Margin="8,4"/>
            <StackPanel Grid.Column="2" HorizontalAlignment="Center">
              <TextBlock Text="发布页最新" FontSize="11" Foreground="$mutedHex" HorizontalAlignment="Center"/>
              <TextBlock x:Name="LatestVerText" FontSize="14.5" FontWeight="Bold" Foreground="$accentHex" HorizontalAlignment="Center" Margin="0,2,0,0"/>
            </StackPanel>
          </Grid>
        </Border>

        <!-- Release Notes Card -->
        <Border x:Name="NotesCard" Visibility="Collapsed" Margin="20,0,20,12" Padding="12,10"
                Background="#70FFFFFF" BorderBrush="$dividerHex" BorderThickness="1" CornerRadius="10">
          <StackPanel>
            <TextBlock x:Name="NotesTitle" Text="更新要点" FontSize="11.5" FontWeight="SemiBold" Foreground="$mutedHex" Margin="0,0,0,5"/>
            <ScrollViewer MaxHeight="120" VerticalScrollBarVisibility="Auto">
              <TextBlock x:Name="NotesText" FontSize="12.5" Foreground="$bodyHex" TextWrapping="Wrap" LineHeight="19"/>
            </ScrollViewer>
          </StackPanel>
        </Border>

        <!-- Footer Buttons -->
        <Border BorderBrush="$dividerHex" BorderThickness="0,1,0,0" Margin="20,2,20,0" Padding="0,12,0,16">
          <StackPanel Orientation="Horizontal" HorizontalAlignment="Right">
            <Button x:Name="SecondaryBtn" Style="{StaticResource SecondaryBtn}" Visibility="Collapsed" Margin="0,0,8,0"/>
            <Button x:Name="PrimaryBtn" Style="{StaticResource PrimaryBtn}"/>
          </StackPanel>
        </Border>
      </StackPanel>
    </Border>
  </Grid>
</Window>
"@
        $dlg = [System.Windows.Markup.XamlReader]::Parse($xaml)
        $dlg.FindName("HeadingText").Text = $Heading
        $msgEl = $dlg.FindName("MessageText")
        if ([string]::IsNullOrWhiteSpace($Message)) {
            $msgEl.Visibility = [System.Windows.Visibility]::Collapsed
        } else {
            $msgEl.Text = $Message
        }
        if ($CurrentVersion -or $LatestVersion) {
            $dlg.FindName("VersionStrip").Visibility = [System.Windows.Visibility]::Visible
            $dlg.FindName("CurVerText").Text = if ($CurrentVersion) { $CurrentVersion } else { "--" }
            $dlg.FindName("LatestVerText").Text = if ($LatestVersion) { $LatestVersion } else { "--" }
        }
        if (-not [string]::IsNullOrWhiteSpace($Notes)) {
            $dlg.FindName("NotesCard").Visibility = [System.Windows.Visibility]::Visible
            $dlg.FindName("NotesTitle").Text = if ($Kind -eq "error") { "错误详情" } else { "更新要点" }
            $dlg.FindName("NotesText").Text = $Notes
        }
        $priBtn = $dlg.FindName("PrimaryBtn")
        $secBtn = $dlg.FindName("SecondaryBtn")
        $closeBtn = $dlg.FindName("CloseBtn")
        $dragBar = $dlg.FindName("DragBar")

        $priBtn.Content = $PrimaryText
        if (-not [string]::IsNullOrWhiteSpace($SecondaryText)) {
            $secBtn.Content = $SecondaryText
            $secBtn.Visibility = [System.Windows.Visibility]::Visible
        }

        $state = @{ Action = "close" }
        $priBtn.Add_Click({ $state.Action = "primary"; $dlg.Close() })
        $secBtn.Add_Click({ $state.Action = "secondary"; $dlg.Close() })
        $closeBtn.Add_Click({ $state.Action = "close"; $dlg.Close() })
        $dragBar.Add_MouseLeftButtonDown({
            param($s, $e)
            if ($e.LeftButton -eq [System.Windows.Input.MouseButtonState]::Pressed) {
                try { $dlg.DragMove() } catch {}
            }
        })
        $dlg.Add_KeyDown({
            param($s, $e)
            if ($e.Key -eq [System.Windows.Input.Key]::Escape) {
                $state.Action = "close"
                $dlg.Close()
            } elseif ($e.Key -eq [System.Windows.Input.Key]::Enter) {
                $state.Action = "primary"
                $dlg.Close()
            }
        })
        [void]$dlg.ShowDialog()
        return [string]$state.Action
    } catch {
        $btn = if ($SecondaryText) { [System.Windows.MessageBoxButton]::YesNo } else { [System.Windows.MessageBoxButton]::OK }
        $img = if ($Kind -eq "error") { [System.Windows.MessageBoxImage]::Warning } else { [System.Windows.MessageBoxImage]::Information }
        $fallbackBody = @($Heading, $Message, $Notes) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }
        $res = [System.Windows.MessageBox]::Show(($fallbackBody -join "`n`n"), "AgentPet 检查更新", $btn, $img)
        if ($res -eq [System.Windows.MessageBoxResult]::Yes -or $res -eq [System.Windows.MessageBoxResult]::OK) { return "primary" }
        return "close"
    }
}

function Invoke-CheckForUpdates([string]$ApiUrl = $script:GitHubLatestApi) {
    if ($script:updateCheckInFlight) {
        [void](Show-AgentPetUpdateDialog -Kind "info" -Heading "正在检查更新" -Message "正在向 GitHub Release 查询最新版本，请稍候片刻…" -PrimaryText "好的")
        return
    }
    $script:updateCheckInFlight = $true
    $curVer = [string]$script:AppVersion
    $fallbackUrl = [string]$script:GitHubReleasesUrl

    $ps = [PowerShell]::Create()
    $rs = [RunspaceFactory]::CreateRunspace()
    $rs.Open()
    $ps.Runspace = $rs

    [void]$ps.AddScript({
        param($url, $ver)
        try {
            [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.SecurityProtocolType]::Tls12
        } catch {}
        try {
            $headers = @{
                "User-Agent" = "AgentPet/$ver"
                "Accept"     = "application/vnd.github+json"
            }
            $resp = Invoke-RestMethod -Uri $url -Headers $headers -TimeoutSec 8 -ErrorAction Stop
            return @{
                Ok      = $true
                TagName = [string]$resp.tag_name
                HtmlUrl = [string]$resp.html_url
                Body    = [string]$resp.body
                Error   = ""
            }
        } catch {
            return @{
                Ok      = $false
                TagName = ""
                HtmlUrl = ""
                Body    = ""
                Error   = [string]$_.Exception.Message
            }
        }
    }).AddArgument($ApiUrl).AddArgument($curVer)

    $asyncResult = $ps.BeginInvoke()
    $pollTimer = New-Object System.Windows.Threading.DispatcherTimer
    $pollTimer.Interval = [TimeSpan]::FromMilliseconds(120)
    $pollTimer.Tag = @{ Ps = $ps; Rs = $rs; Async = $asyncResult; CurVer = $curVer; FallbackUrl = $fallbackUrl }
    $pollTimer.Add_Tick({
        param($sender, $e)
        $ctx = $sender.Tag
        if (-not $ctx.Async.IsCompleted) { return }
        $sender.Stop()
        $res = $null
        try {
            $out = $ctx.Ps.EndInvoke($ctx.Async)
            if ($out -and $out.Count -gt 0) { $res = $out[0] }
        } catch {
            $res = @{ Ok = $false; Error = [string]$_.Exception.Message }
        } finally {
            try { $ctx.Ps.Dispose() } catch {}
            try { $ctx.Rs.Close(); $ctx.Rs.Dispose() } catch {}
            $script:updateCheckInFlight = $false
        }

        if (-not $res -or (-not $res.Ok)) {
            $errMsg = if ($res -and $res.Error) { $res.Error } else { "无法连接到 GitHub Release 服务" }
            $act = Show-AgentPetUpdateDialog `
                -Kind "error" `
                -Heading "检查更新失败" `
                -Message "暂时无法获取发布信息，你可以直接在浏览器打开发布页手动查看。" `
                -Notes $errMsg `
                -PrimaryText "打开发布页" `
                -SecondaryText "关闭"
            if ($act -eq "primary") {
                try { Start-Process $ctx.FallbackUrl } catch {}
            }
            return
        }

        $latestTag = [string]$res.TagName
        $cmp = Compare-SemVer $ctx.CurVer $latestTag
        if ($null -eq $cmp) {
            [void](Show-AgentPetUpdateDialog `
                -Kind "info" `
                -Heading "未能识别版本号" `
                -Message "发布页返回的版本号格式无法解析，请稍后再试。" `
                -CurrentVersion "v$($ctx.CurVer)" `
                -LatestVersion $(if ($latestTag) { $latestTag } else { "未知" }) `
                -PrimaryText "知道了")
            return
        }

        if ($cmp -lt 0) {
            $preview = Format-ReleaseNotesPreview $res.Body 6
            $targetUrl = if (Test-SafeGitHubReleaseUrl $res.HtmlUrl) { $res.HtmlUrl } else { $ctx.FallbackUrl }
            $act = Show-AgentPetUpdateDialog `
                -Kind "update" `
                -Heading "发现新版本" `
                -Message "已有更新的 AgentPet 发布版本，可前往 GitHub 下载更新。" `
                -CurrentVersion "v$($ctx.CurVer)" `
                -LatestVersion $latestTag `
                -Notes $preview `
                -PrimaryText "前往下载" `
                -SecondaryText "稍后再说"
            if ($act -eq "primary") {
                try { Start-Process $targetUrl } catch {}
            }
        } else {
            $act = Show-AgentPetUpdateDialog `
                -Kind "latest" `
                -Heading "当前已是最新版本" `
                -Message "你正在使用最新版本的 AgentPet，无需更新。" `
                -CurrentVersion "v$($ctx.CurVer)" `
                -LatestVersion $latestTag `
                -PrimaryText "知道了" `
                -SecondaryText "查看发布页"
            if ($act -eq "secondary") {
                try { Start-Process $ctx.FallbackUrl } catch {}
            }
        }
    })
    $pollTimer.Start()
}

function Normalize-AgentSourceKey([string]$src) {
    $s = ([string]$src).Trim().ToLowerInvariant()
    if ($s -match 'antigravity|agy') { return "antigravity" }
    if ($s -match 'codex') { return "codex" }
    if ($s -match 'dsh|deepseek') { return "dsh" }
    if ($s -match 'claude') { return "claude" }
    return $s
}

function Get-AgentSourceDisplayName([string]$key, [string]$rawSource = "") {
    switch ($key) {
        "antigravity" { return "Antigravity" }
        "codex"       { return "Codex" }
        "dsh"         { return "DSH" }
        "claude"      { return "Claude Code" }
        default       { if ($rawSource) { return $rawSource } else { return "对应 Agent" } }
    }
}

function Resolve-WaitingAgentTarget($statusObj) {
    if (-not $statusObj -or $statusObj.state -notin @("approval", "waiting", "success", "done") -or
        $statusObj.completion.outcome -in @("aborted", "failed")) { return $null }
    # The monitor already selected the source this bubble represents.
    $source = [string]$statusObj.source
    $key = Normalize-AgentSourceKey $source
    if ($key -notin @("antigravity", "codex", "dsh", "claude")) { return $null }
    return @{
        Key         = $key
        DisplayName = Get-AgentSourceDisplayName $key $source
        Hint        = if ($statusObj.state -in @('waiting','approval') -and $statusObj.task -match '等待主人|请求批准|自动审查|需要主人|等待确认|等待回答|权限确认') { '' } else { [string]$statusObj.task }
    }
}

function Get-AgentWindowMatchScore([string]$sourceKey, [string]$processName, [string]$windowTitle, [string]$hintText = "", [string]$processPath = "") {
    $p = ([string]$processName).Trim().ToLowerInvariant()
    $t = ([string]$windowTitle).Trim().ToLowerInvariant()
    $exePath = ([string]$processPath).Trim().ToLowerInvariant().Replace('/', '\')
    if ([string]::IsNullOrWhiteSpace($p) -and [string]::IsNullOrWhiteSpace($t)) { return 0 }
    if ($t -eq 'agentpet' -and $p -in @('powershell', 'pwsh', 'wscript')) { return 0 }

    $score = 0
    $isTerminal = $p -in @("windowsterminal", "pwsh", "powershell", "cmd", "wezterm-gui", "alacritty", "conhost", "mintty", "warp", "tabby")
    $isBrowser = $p -in @("msedge", "chrome", "firefox", "brave", "opera", "vivaldi")
    switch ($sourceKey) {
        "antigravity" {
            if ($p -eq "antigravity") { $score += 120 }
            elseif ($p -match '^antigravity[-_ ]') { $score += 95 }
            if (($score -gt 0 -or $isTerminal) -and $t -match '^(?:.*\s[-—|]\s)?antigravity(?:$|\s+[-—|]|\s*[:：])') { $score += 80 }
        }
        "codex" {
            if ($p -eq "codex") { $score += 120 }
            elseif ($p -match '^codex[-_ ]') { $score += 95 }
            elseif ($p -eq "chatgpt" -and ($exePath -match '(?:^|\\)openai\.codex(?:[_.\-\\]|$)|\\openai\\codex\\')) { $score += 120 }
            if (($score -gt 0 -or $isTerminal) -and $t -match '^(?:.*\s[-—|]\s)?codex(?:$|\s+[-—|]|\s*[:：])') { $score += 85 }
        }
        "dsh" {
            if ($p -in @("dsh", "deepseekhub", "deepseek-hub", "deepseek", "deepseek-harness", "deepseek harness")) { $score += 120 }
            elseif ($p -match '^(dsh|deepseek)[-_ ]') { $score += 95 }
            if (($score -gt 0 -or $isTerminal -or $isBrowser) -and $t -match '^(?:.*\s[-—|]\s)?(?:dsh|deepseek\s*(?:hub|harness))(?:\s+[-—|]\s+(?:google chrome|microsoft edge|mozilla firefox|brave|opera|vivaldi))?$') { $score += 90 }
            if ($score -eq 0 -and $isBrowser -and $Config.DshPort -gt 0 -and $t -match "(?<![a-z0-9.-])(?:127\.0\.0\.1|localhost|\[::1\]):$([int]$Config.DshPort)(?!\d)") {
                $score += 75
            }
        }
        "claude" {
            if ($p -match '^claude[-_ ]code$') { $score += 120 }
            if (($p -eq 'claude' -or $isTerminal) -and $t -match '^(?:[✳✻✽✶·*]\s*|.*\s[-—|]\s)?claude code(?:$|\s+[-—|]|\s*[:：])') { $score += 100 }
        }
    }

    if ($score -gt 0 -and -not [string]::IsNullOrWhiteSpace($hintText)) {
        $hintTokens = ([string]$hintText -split '[\s/\\:：|·,，()（）\[\]]+') | Where-Object { $_.Length -ge 3 } | Select-Object -First 4
        foreach ($tok in $hintTokens) {
            if ($tok -notmatch '^(Codex|Claude|Code|DSH|DeepSeek|Harness|Antigravity|正在执行步骤|任务已完成|等待确认|等待回答|工作中|思考中|请求批准|完成|terminal|windows|powershell|command|running|working|completed|approval|report|project|workspace|desktop|users|default|shell|update|test|build|file|tool|open|read|write|task|agent|main|src)$' -and
                ($t -split '\s+[-—|]\s+|[:：/\\]|\s+[·]\s+' | Where-Object { $_.Trim() -eq $tok })) {
                $score = 300
                break
            }
        }
    }
    return $score
}

function Find-WaitingAgentWindow($target, $windows, [int]$MinScore = 1) {
    $bestWin = $null
    $bestScore = 0
    $matchCount = 0
    foreach ($w in $windows) {
        $wPath = if ($w -is [System.Collections.IDictionary]) { [string]$w['ProcessPath'] } elseif ($w.PSObject.Properties['ProcessPath']) { [string]$w.ProcessPath } else { '' }
        $score = Get-AgentWindowMatchScore $target.Key $w.ProcessName $w.Title $target.Hint $wPath
        if ($score -lt $MinScore) { continue }
        $matchCount++
        if ($score -gt $bestScore) {
            $bestScore = $score
            $bestWin = $w
        } elseif ($score -eq $bestScore) {
            # Equally strong candidates cannot be resolved to a specific window.
            $bestWin = $null
        }
    }
    if ($matchCount -gt 1 -and $bestScore -le 210) { $bestWin = $null }
    return @{ Window = $bestWin; Ambiguous = ($bestScore -gt 0 -and -not $bestWin) }
}

function Invoke-FocusWaitingAgentWindow($statusObj) {
    $target = Resolve-WaitingAgentTarget $statusObj
    if (-not $target) { return "未找到对应窗口" }

    $windows = [AgentPetNative]::EnumerateVisibleTopWindows($PID)
    # Compare all eligible windows together so a generic visible title cannot hide a project match.
    $hiddenWindows = [AgentPetNative]::EnumerateHiddenAppTopWindows($PID)
    $eligible = @($hiddenWindows | Where-Object {
        $_.IsVisible -or (Get-AgentWindowMatchScore $target.Key $_.ProcessName $_.Title '' $_.ProcessPath) -ge 95
    })
    $choice = Find-WaitingAgentWindow $target (@($windows) + $eligible)
    $fromHidden = $choice.Window -and ($eligible.Hwnd -contains $choice.Window.Hwnd)
    if ($choice.Ambiguous) {
        Write-PetLog "Focus agent window ambiguous: [$($target.DisplayName)]"
        return "多个窗口，请手动切换"
    }
    $bestWin = $choice.Window
    if (-not $bestWin) {
        $visCount = if ($windows) { $windows.Count } else { 0 }
        $hidCount = if ($hiddenWindows) { $hiddenWindows.Count } else { 0 }
        Write-PetLog "Focus agent window not found: [$($target.DisplayName)] (visible=$visCount, hiddenOrCloaked=$hidCount)"
        return "未找到对应窗口"
    }

    if (-not [AgentPetNative]::FocusWindow($bestWin.Hwnd)) {
        Write-PetLog "Focus agent window failed foreground check: [$($target.DisplayName)] $($bestWin.ProcessName)"
        return "无法切到前台，请手动选择窗口"
    }
    $tag = if ($fromHidden) { "Focused tray-hidden agent window" } else { "Focused agent window" }
    Write-PetLog "${tag}: [$($target.DisplayName)] $($bestWin.ProcessName)"
    return ""
}

function Test-VisualElementInside($sourceObj, $ancestorObj) {
    if (-not $sourceObj -or -not $ancestorObj) { return $false }
    $cur = $sourceObj
    $guard = 0
    while ($null -ne $cur -and $guard -lt 24) {
        if ([Object]::ReferenceEquals($cur, $ancestorObj)) { return $true }
        try {
            if ($cur -is [System.Windows.Media.Visual] -or $cur -is [System.Windows.Media.Media3D.Visual3D]) {
                $cur = [System.Windows.Media.VisualTreeHelper]::GetParent($cur)
            } elseif ($cur -is [System.Windows.FrameworkContentElement]) {
                $cur = $cur.Parent
            } else {
                break
            }
        } catch {
            break
        }
        $guard++
    }
    return $false
}

# ============================================================================
# 10. Q-Bounce Squash & Stretch Animation + Low-Latency Audio
# ============================================================================
function Start-PetPressSquash {
    if (-not $PetScale) { return }
    try {
        $xProperty = [System.Windows.Media.ScaleTransform]::ScaleXProperty
        $yProperty = [System.Windows.Media.ScaleTransform]::ScaleYProperty
        $dur = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds(75))
        $ease = [System.Windows.Media.Animation.CubicEase]::new()
        $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
        $ease.Freeze()
        $ax = [System.Windows.Media.Animation.DoubleAnimation]::new([double]$PetScale.ScaleX, 1.11, $dur)
        $ay = [System.Windows.Media.Animation.DoubleAnimation]::new([double]$PetScale.ScaleY, 0.86, $dur)
        $ax.EasingFunction = $ease
        $ay.EasingFunction = $ease
        $ax.FillBehavior = [System.Windows.Media.Animation.FillBehavior]::HoldEnd
        $ay.FillBehavior = [System.Windows.Media.Animation.FillBehavior]::HoldEnd
        $PetScale.BeginAnimation($xProperty, $ax)
        $PetScale.BeginAnimation($yProperty, $ay)
    } catch {}
}

function Trigger-PetBounce {
    if (-not $PetScale) { return }
    $xProperty = [System.Windows.Media.ScaleTransform]::ScaleXProperty
    $yProperty = [System.Windows.Media.ScaleTransform]::ScaleYProperty
    $curX = [double]$PetScale.ScaleX
    $curY = [double]$PetScale.ScaleY
    if ($curY -lt 0.96 -or $curX -gt 1.04) {
        $times = @(0, 85, 170, 245, 310)
        $scaleX = @($curX, 0.92, 1.04, 0.99, 1.0)
        $scaleY = @($curY, 1.10, 0.97, 1.01, 1.0)
    } else {
        $times = @(0, 65, 155, 245, 320, 390)
        $scaleX = @($curX, 1.16, 0.91, 1.05, 0.98, 1.0)
        $scaleY = @($curY, 0.84, 1.11, 0.96, 1.02, 1.0)
    }
    $spline = [System.Windows.Media.Animation.KeySpline]::new(0.45, 0.0, 0.4, 1.0)
    $spline.Freeze()
    $stretchX = [System.Windows.Media.Animation.DoubleAnimationUsingKeyFrames]::new()
    $stretchY = [System.Windows.Media.Animation.DoubleAnimationUsingKeyFrames]::new()
    $stretchX.FillBehavior = [System.Windows.Media.Animation.FillBehavior]::Stop
    $stretchY.FillBehavior = [System.Windows.Media.Animation.FillBehavior]::Stop
    for ($i = 0; $i -lt $times.Count; $i++) {
        $keyTime = [System.Windows.Media.Animation.KeyTime]::FromTimeSpan([TimeSpan]::FromMilliseconds($times[$i]))
        [void]$stretchX.KeyFrames.Add([System.Windows.Media.Animation.SplineDoubleKeyFrame]::new($scaleX[$i], $keyTime, $spline))
        [void]$stretchY.KeyFrames.Add([System.Windows.Media.Animation.SplineDoubleKeyFrame]::new($scaleY[$i], $keyTime, $spline))
    }
    $PetScale.BeginAnimation($xProperty, $stretchX)
    $PetScale.BeginAnimation($yProperty, $stretchY)
}

$pressPath        = Join-Path $AssetsDir "press.wav"
$releasePath      = Join-Path $AssetsDir "release.wav"
$taskCompletePath = Join-Path $AssetsDir "task_complete.wav"

$script:PressPlayer = New-Object System.Windows.Media.MediaPlayer
$script:ReleasePlayer = New-Object System.Windows.Media.MediaPlayer
$script:TaskCompletePlayer = New-Object System.Windows.Media.MediaPlayer
try {
    if (Test-Path -LiteralPath $pressPath) { $script:PressPlayer.Open([System.Uri]$pressPath) }
    if (Test-Path -LiteralPath $releasePath) { $script:ReleasePlayer.Open([System.Uri]$releasePath) }
    if (Test-Path -LiteralPath $taskCompletePath) { $script:TaskCompletePlayer.Open([System.Uri]$taskCompletePath) }
} catch {}

function Play-PressSound {
    if (-not $Config.SoundEnabled) { return }
    try {
        if ($script:ReleasePlayer) { try { $script:ReleasePlayer.Stop() } catch {} }
        if (-not $script:PressPlayer) { return }
        $vol = [double]([Math]::Max(0, [Math]::Min(1000, $Config.SoundVolume)) / 1000.0)
        $script:PressPlayer.Stop()
        $script:PressPlayer.Volume = $vol
        $script:PressPlayer.Position = [TimeSpan]::Zero
        $script:PressPlayer.Play()
    } catch {}
}

function Play-ReleaseSound {
    if (-not $Config.SoundEnabled) { return }
    try {
        if ($script:PressPlayer) { try { $script:PressPlayer.Stop() } catch {} }
        if (-not $script:ReleasePlayer) { return }
        $vol = [double]([Math]::Max(0, [Math]::Min(1000, $Config.SoundVolume)) / 1000.0)
        $script:ReleasePlayer.Stop()
        $script:ReleasePlayer.Volume = $vol
        $script:ReleasePlayer.Position = [TimeSpan]::Zero
        $script:ReleasePlayer.Play()
    } catch {}
}

function Play-ApproveSound {
    if (-not $Config.SoundEnabled) { return }
    try {
        Play-ReleaseSound
        $t = New-Object System.Windows.Threading.DispatcherTimer
        $t.Interval = [TimeSpan]::FromMilliseconds(260)
        $t.Add_Tick({ param($sender, $e) $sender.Stop(); Play-ReleaseSound })
        $t.Start()
    } catch { try { [System.Media.SystemSounds]::Exclamation.Play() } catch {} }
}

# --- BEGIN TASK COMPLETE SOUND HELPERS ---
function ConvertFrom-HHmmToMinutes([string]$hhmm) {
    if ([string]::IsNullOrWhiteSpace($hhmm)) { return $null }
    $trimmed = $hhmm.Trim()
    if ($trimmed -notmatch '^([01]\d|2[0-3]):([0-5]\d)$') { return $null }
    $hh = [int]$Matches[1]
    $mm = [int]$Matches[2]
    return ($hh * 60) + $mm
}

function Test-InQuietHours([datetime]$localNow, [string]$startStr, [string]$endStr) {
    $startMin = ConvertFrom-HHmmToMinutes $startStr
    $endMin = ConvertFrom-HHmmToMinutes $endStr
    if ($null -eq $startMin -or $null -eq $endMin) {
        Log-Throttled "QuietHoursInvalid" "Invalid QuietHours HH:mm config ('$startStr' - '$endStr'); quiet hours disabled." 300
        return $false
    }
    if ($startMin -eq $endMin) {
        Log-Throttled "QuietHoursEmptyRange" "QuietHours start and end are identical ('$startStr'); treating as empty window." 300
        return $false
    }
    $nowMin = ($localNow.Hour * 60) + $localNow.Minute
    if ($startMin -lt $endMin) {
        return (($nowMin -ge $startMin) -and ($nowMin -lt $endMin))
    }
    return (($nowMin -ge $startMin) -or ($nowMin -lt $endMin))
}

function Test-IsPetOrBubbleHidden {
    return ([bool]$script:manualBubbleHidden -or [bool]$script:trayWindowHidden)
}

function Test-ShouldMuteTaskCompleteSound([datetime]$localNow = [datetime]::Now) {
    if ($Config.TaskCompleteSoundEnabled -eq $false) { return $true }
    if (($Config.MuteTaskSoundWhenHidden -ne $false) -and (Test-IsPetOrBubbleHidden)) { return $true }
    if ([bool]$Config.QuietHoursEnabled -and (Test-InQuietHours $localNow ([string]$Config.QuietHoursStart) ([string]$Config.QuietHoursEnd))) {
        return $true
    }
    return $false
}

function Set-QuietHoursPreset([string]$presetText) {
    if ([string]::IsNullOrWhiteSpace($presetText)) { return }
    $parts = $presetText.Split('-')
    if ($parts.Count -ne 2) { return }
    if ($null -eq (ConvertFrom-HHmmToMinutes $parts[0]) -or $null -eq (ConvertFrom-HHmmToMinutes $parts[1])) { return }
    $Config.QuietHoursStart = $parts[0].Trim()
    $Config.QuietHoursEnd = $parts[1].Trim()
    $Config.QuietHoursEnabled = $true
    Save-Config
    if ($script:WpfTaskCompleteMenu) { Sync-WpfTaskCompleteMenu }
}

function Play-TaskCompleteSound {
    param(
        [switch]$Preview,
        [datetime]$LocalNow = [datetime]::Now
    )
    if (-not $Preview -and (Test-ShouldMuteTaskCompleteSound $LocalNow)) { return $false }
    try {
        if (-not $script:TaskCompletePlayer) { return $false }
        $vol = [double]([Math]::Max(0, [Math]::Min(1000, $Config.SoundVolume)) / 1000.0)
        $script:TaskCompletePlayer.Volume = $vol
        $script:TaskCompletePlayer.Position = [TimeSpan]::Zero
        $script:TaskCompletePlayer.Play()
        return $true
    } catch { return $false }
}
# --- END TASK COMPLETE SOUND HELPERS ---

# ============================================================================
# 12. Custom Rounded WPF ContextMenu (Modeled after T7moris/GPT-Niang)
# ============================================================================
$script:sliderConfigDirty = $false

function Save-PendingSliderConfig {
    if (-not $script:sliderConfigDirty) { return }
    Save-Config
}

$MenuXaml = @"
<ContextMenu xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
             xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
             HasDropShadow="True" Background="Transparent" BorderThickness="0" Padding="0">
  <ContextMenu.Resources>
    <SolidColorBrush x:Key="MenuSurfaceBrush" Color="#FFF5F1FF"/>
    <SolidColorBrush x:Key="MenuTextBrush" Color="#FF2F2859"/>
    <SolidColorBrush x:Key="MenuMutedBrush" Color="#FF8A84B0"/>
    <SolidColorBrush x:Key="MenuAccentBrush" Color="#FF5340C9"/>
    <SolidColorBrush x:Key="MenuBorderBrush" Color="#FFE2D8FC"/>
    <SolidColorBrush x:Key="MenuHoverBrush" Color="#FFEDE9FE"/>
    <SolidColorBrush x:Key="MenuQuickBrush" Color="#0F5340C9"/>
    <SolidColorBrush x:Key="MenuSelectedBrush" Color="#FFEAE2FF"/>
    <Color x:Key="MenuShadowColor">#FF37297A</Color>
    <Style TargetType="MenuItem">
      <Setter Property="FontFamily" Value="Microsoft YaHei UI, Segoe UI"/>
      <Setter Property="FontSize" Value="13"/>
      <Setter Property="FontWeight" Value="Normal"/>
      <Setter Property="Foreground" Value="{DynamicResource MenuTextBrush}"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Padding" Value="11,6"/>
      <Setter Property="MinHeight" Value="34"/>
      <Setter Property="HorizontalContentAlignment" Value="Stretch"/>
      <Setter Property="VerticalContentAlignment" Value="Center"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="MenuItem">
            <Grid SnapsToDevicePixels="True">
              <Border x:Name="ItemChrome" Background="{TemplateBinding Background}"
                      CornerRadius="7" Padding="{TemplateBinding Padding}" MinHeight="{TemplateBinding MinHeight}">
                <Grid>
                  <Grid.ColumnDefinitions>
                    <ColumnDefinition Width="Auto"/>
                    <ColumnDefinition Width="*"/>
                    <ColumnDefinition Width="18"/>
                  </Grid.ColumnDefinitions>
                  <ContentPresenter x:Name="RowIcon" ContentSource="Icon" Margin="0,0,9,0"
                                    VerticalAlignment="Center" IsHitTestVisible="False"/>
                  <ContentPresenter x:Name="HeaderPresenter" Grid.Column="1" ContentSource="Header" RecognizesAccessKey="True"
                                    VerticalAlignment="Center" HorizontalAlignment="{TemplateBinding HorizontalContentAlignment}"
                                    Margin="0,0,10,0"/>
                  <Path x:Name="SelectionCheck" Grid.Column="2" Data="M 1,5 L 4,8 L 10,1"
                        Stroke="{DynamicResource MenuAccentBrush}" StrokeThickness="1.8" StrokeStartLineCap="Round"
                        StrokeEndLineCap="Round" StrokeLineJoin="Round" Width="12" Height="10"
                        VerticalAlignment="Center" HorizontalAlignment="Center" Visibility="Collapsed"/>
                  <Path x:Name="SubmenuChevron" Grid.Column="2" Data="M 1,1 L 5,5 L 1,9"
                        Stroke="{TemplateBinding Foreground}" StrokeThickness="1.5" StrokeStartLineCap="Round"
                        StrokeEndLineCap="Round" StrokeLineJoin="Round" Width="7" Height="10"
                        VerticalAlignment="Center" HorizontalAlignment="Center" Visibility="Collapsed"/>
                </Grid>
              </Border>
              <Popup x:Name="PART_Popup" Placement="Right" HorizontalOffset="-2" VerticalOffset="-8"
                     PlacementTarget="{Binding RelativeSource={RelativeSource TemplatedParent}}"
                     IsOpen="{Binding IsSubmenuOpen, RelativeSource={RelativeSource TemplatedParent}}"
                     AllowsTransparency="True" Focusable="False" PopupAnimation="Fade">
                <Border x:Name="SubmenuChrome" Background="{DynamicResource MenuSurfaceBrush}"
                        BorderBrush="{DynamicResource MenuBorderBrush}" BorderThickness="1" CornerRadius="12"
                        Padding="6" Margin="6,5,10,10" MinWidth="176" SnapsToDevicePixels="True">
                  <Border.Effect>
                    <DropShadowEffect BlurRadius="16" ShadowDepth="3" Direction="270" Opacity="0.15"
                                      Color="{DynamicResource MenuShadowColor}"/>
                  </Border.Effect>
                  <ScrollViewer CanContentScroll="True" HorizontalScrollBarVisibility="Disabled" VerticalScrollBarVisibility="Auto">
                    <ItemsPresenter KeyboardNavigation.DirectionalNavigation="Cycle" KeyboardNavigation.TabNavigation="Cycle"/>
                  </ScrollViewer>
                </Border>
              </Popup>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="Icon" Value="{x:Null}">
                <Setter TargetName="RowIcon" Property="Visibility" Value="Collapsed"/>
              </Trigger>
              <Trigger Property="IsHighlighted" Value="True">
                <Setter TargetName="ItemChrome" Property="Background" Value="{DynamicResource MenuHoverBrush}"/>
              </Trigger>
              <Trigger Property="IsSubmenuOpen" Value="True">
                <Setter TargetName="ItemChrome" Property="Background" Value="{DynamicResource MenuHoverBrush}"/>
              </Trigger>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="ItemChrome" Property="Background" Value="{DynamicResource MenuSelectedBrush}"/>
                <Setter Property="Foreground" Value="{DynamicResource MenuAccentBrush}"/>
                <Setter TargetName="SelectionCheck" Property="Visibility" Value="Visible"/>
              </Trigger>
              <Trigger Property="HasItems" Value="True">
                <Setter TargetName="SubmenuChevron" Property="Visibility" Value="Visible"/>
                <Setter TargetName="SelectionCheck" Property="Visibility" Value="Collapsed"/>
              </Trigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="ItemChrome" Property="Opacity" Value="0.45"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="ExitMenuItemStyle" TargetType="MenuItem" BasedOn="{StaticResource {x:Type MenuItem}}">
      <Setter Property="MinHeight" Value="32"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Foreground" Value="#FFD9383A"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="MenuItem">
            <Grid SnapsToDevicePixels="True" MinHeight="{TemplateBinding MinHeight}">
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="Auto"/>
                <ColumnDefinition Width="*"/>
              </Grid.ColumnDefinitions>
              <Border x:Name="ExitRowChrome" Grid.ColumnSpan="2"
                      Background="{TemplateBinding Background}" CornerRadius="7"/>
              <Border x:Name="ExitHitArea" Background="Transparent" Cursor="Hand"
                      Padding="{TemplateBinding Padding}" CornerRadius="7">
                 <ContentPresenter x:Name="ExitHeaderPresenter" ContentSource="Header" RecognizesAccessKey="True"
                                   VerticalAlignment="Center" Margin="24,0,0,0"/>
              </Border>
              <TextBlock x:Name="VersionLabel" Grid.Column="1" Text="{TemplateBinding Tag}"
                         Foreground="{DynamicResource MenuMutedBrush}" FontSize="12" Margin="14,0,11,0"
                         HorizontalAlignment="Right" VerticalAlignment="Center" IsHitTestVisible="False"/>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsHighlighted" Value="True">
                <Setter TargetName="ExitRowChrome" Property="Background" Value="{DynamicResource MenuHoverBrush}"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style TargetType="Separator">
      <Setter Property="Margin" Value="8,4"/>
      <Setter Property="Template">
        <Setter.Value><ControlTemplate TargetType="Separator"><Border Height="1" Background="{DynamicResource MenuBorderBrush}"/></ControlTemplate></Setter.Value>
      </Setter>
    </Style>
  </ContextMenu.Resources>
  <ContextMenu.Template>
    <ControlTemplate TargetType="ContextMenu">
      <Border x:Name="RootMenuChrome" Background="{DynamicResource MenuSurfaceBrush}"
              BorderBrush="{DynamicResource MenuBorderBrush}" BorderThickness="1" CornerRadius="12"
              Padding="6" Margin="6" MinWidth="266" SnapsToDevicePixels="True">
        <Border.Effect><DropShadowEffect BlurRadius="16" ShadowDepth="3" Direction="270" Opacity="0.15" Color="{DynamicResource MenuShadowColor}"/></Border.Effect>
        <ScrollViewer CanContentScroll="True" HorizontalScrollBarVisibility="Disabled" VerticalScrollBarVisibility="Auto">
          <ItemsPresenter KeyboardNavigation.DirectionalNavigation="Cycle" KeyboardNavigation.TabNavigation="Cycle"/>
        </ScrollViewer>
      </Border>
    </ControlTemplate>
  </ContextMenu.Template>
</ContextMenu>
"@

function Sync-CharacterMenuChecks {
    $curChar = [string]$Config.Character
    if ($Window -and $Window.ContextMenu -and $Window.ContextMenu.Items.Count -gt 0) {
        $charMenu = $Window.ContextMenu.Items | Where-Object { $_ -is [System.Windows.Controls.MenuItem] -and [string]$_.Tag -eq "CharacterSubMenu" } | Select-Object -First 1
        if (-not $charMenu) { $charMenu = $Window.ContextMenu.Items[0] }
        if ($charMenu -and $charMenu.Items) {
            foreach ($sub in $charMenu.Items) {
                if ($sub -is [System.Windows.Controls.MenuItem] -and $sub.Tag) {
                    $sub.IsChecked = ([string]$sub.Tag -eq $curChar)
                }
            }
        }
    }
    if ($script:TrayMenu -and $script:TrayMenu.Tag -and $script:TrayMenu.Tag.Roles) {
        foreach ($roleItem in $script:TrayMenu.Tag.Roles.DropDownItems) {
            if ($roleItem.Tag) {
                $roleItem.Checked = ([string]$roleItem.Tag -eq $curChar)
            }
        }
    }
}

function Sync-QuotaStampStyleMenuChecks {
    $style = if ([string]$Config.QuotaStampStyle -eq "lineart") { "lineart" } else { "embossed" }
    if ($script:TrayMenu -and $script:TrayMenu.Tag) {
        if ($script:TrayMenu.Tag.StampEmbossed) { $script:TrayMenu.Tag.StampEmbossed.Checked = ($style -eq "embossed") }
        if ($script:TrayMenu.Tag.StampLineart)  { $script:TrayMenu.Tag.StampLineart.Checked  = ($style -eq "lineart") }
    }
    if ($script:WpfStampStyleMenu -and $script:WpfStampStyleMenu.Items) {
        foreach ($sub in $script:WpfStampStyleMenu.Items) {
            if ($sub -is [System.Windows.Controls.MenuItem] -and $sub.Tag) {
                $sub.IsChecked = ([string]$sub.Tag -eq $style)
            }
        }
    }
}

function Set-QuotaStampStyle([string]$Style, [switch]$Preview) {
    $norm = if ([string]$Style -eq "lineart") { "lineart" } else { "embossed" }
    $Config.QuotaStampStyle = $norm
    Save-Config
    Update-Theme
    Sync-QuotaStampStyleMenuChecks
    if ($Preview -and $Config.CodexQuotaEnabled -ne $false -and -not $script:agentBusy) {
        Set-AgentPetWindowVisible $true
        $script:manualBubbleHidden = $false
        Set-ActiveBubblePanel "quota"
        Show-Bubble 5.5
    }
}

function Set-AgentPetContextMenuTheme($contextMenu) {
    if (-not $contextMenu) { return }
    $theme = Get-CurrentTheme
    $colors = @{
        MenuSurfaceBrush  = $theme.BubbleBg
        MenuTextBrush     = $theme.BodyText
        MenuMutedBrush    = $theme.MutedText
        MenuAccentBrush   = $theme.Accent
        MenuBorderBrush   = $theme.HeaderDivider
        MenuHoverBrush    = $theme.BadgeBg
        MenuSelectedBrush = $theme.HoverBg
    }
    foreach ($entry in $colors.GetEnumerator()) {
        if ($entry.Value) { $contextMenu.Resources[$entry.Key] = $BrushConv.ConvertFromString([string]$entry.Value) }
    }
    $quickColor = $ColorConv.ConvertFromString([string]$theme.Accent)
    $quickColor.A = 15
    $contextMenu.Resources['MenuQuickBrush'] = [System.Windows.Media.SolidColorBrush]::new($quickColor)
    if ($theme.ShadowColor) {
        $shadowColor = $ColorConv.ConvertFromString([string]$theme.ShadowColor)
        $shadowColor.A = 255
        $contextMenu.Resources['MenuShadowColor'] = $shadowColor
    }
}

function Select-WpfMenuChoice($item) {
    if (-not $item.Parent) { return }
    foreach ($choice in $item.Parent.Items) {
        if ($choice -is [System.Windows.Controls.MenuItem] -and $choice.IsCheckable) {
            $choice.IsChecked = [object]::ReferenceEquals($choice, $item)
        }
    }
}

function Sync-WpfTaskCompleteMenu {
    $enabled = ($Config.TaskCompleteSoundEnabled -ne $false)
    $quiet = [bool]$Config.QuietHoursEnabled
    $start = if ($Config.QuietHoursStart) { [string]$Config.QuietHoursStart } else { "23:00" }
    $end = if ($Config.QuietHoursEnd) { [string]$Config.QuietHoursEnd } else { "08:00" }
    if ($script:TrayMenu -and $script:TrayMenu.Tag) {
        $tm = $script:TrayMenu.Tag
        if ($tm.TaskSound)       { $tm.TaskSound.Checked       = $enabled }
        if ($tm.AgComplete)      { $tm.AgComplete.Checked      = [bool]$Config.AntigravityTranscriptCompleteEnabled }
        if ($tm.CodexComplete)   { $tm.CodexComplete.Checked   = ($Config.CodexTaskCompleteEnabled -ne $false) }
        if ($tm.DshComplete)     { $tm.DshComplete.Checked     = ($Config.DshTaskCompleteEnabled -ne $false) }
        if ($tm.ClaudeComplete)  { $tm.ClaudeComplete.Checked  = ($Config.ClaudeTaskCompleteEnabled -ne $false) }
        if ($tm.TaskSourcesMenu) { $tm.TaskSourcesMenu.Enabled = $enabled }
        if ($tm.MuteHidden)      { $tm.MuteHidden.Enabled      = $enabled }
        if ($tm.QuietEnable)     { $tm.QuietEnable.Enabled     = $enabled }
        if ($tm.QuietPresets)    { $tm.QuietPresets.Enabled    = $enabled }
    }
    if (-not $script:WpfTaskCompleteMenu) { return }
    $script:WpfTaskSoundMenuItem.IsChecked = $enabled
    if ($script:WpfTaskSourcesMenu)        { $script:WpfTaskSourcesMenu.IsEnabled        = $enabled }
    if ($script:WpfAgCompleteMenuItem)     { $script:WpfAgCompleteMenuItem.IsChecked     = [bool]$Config.AntigravityTranscriptCompleteEnabled }
    if ($script:WpfCodexCompleteMenuItem)  { $script:WpfCodexCompleteMenuItem.IsChecked  = ($Config.CodexTaskCompleteEnabled -ne $false) }
    if ($script:WpfDshCompleteMenuItem)    { $script:WpfDshCompleteMenuItem.IsChecked    = ($Config.DshTaskCompleteEnabled -ne $false) }
    if ($script:WpfClaudeCompleteMenuItem) { $script:WpfClaudeCompleteMenuItem.IsChecked = ($Config.ClaudeTaskCompleteEnabled -ne $false) }
    $script:WpfMuteHiddenMenuItem.IsChecked = ($Config.MuteTaskSoundWhenHidden -ne $false)
    $script:WpfMuteHiddenMenuItem.IsEnabled = $enabled
    $script:WpfQuietToggleMenuItem.IsChecked = $quiet
    $script:WpfQuietToggleMenuItem.IsEnabled = $enabled
    if ($script:WpfQuietPresetsMenu) { $script:WpfQuietPresetsMenu.IsEnabled = $enabled }
    $script:WpfTaskCompleteMenu.Header = if (-not $enabled) {
        "任务完成提醒（已关闭）"
    } elseif ($quiet -and (Test-InQuietHours ([datetime]::Now) $start $end)) {
        "任务完成提醒（免打扰生效中）"
    } else {
        "任务完成提醒（已开启）"
    }
    $script:WpfQuietPresetsMenu.Header = "免打扰时段设置 ($start–$end)"
    foreach ($choice in $script:WpfQuietPresetsMenu.Items) {
        $choice.IsChecked = ($choice.Tag -eq "$start-$end")
    }
}

function Sync-WpfBroadcastMenu($item) {
    if (-not $item) { return }
    $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
    $left = [long]$Config.PauseMonitorUntil - $nowMs
    $item.Header = if ($left -gt 0) {
        "状态播报（暂停中，剩余 $([int][Math]::Ceiling($left / 60000.0)) 分钟）"
    } else {
        "状态播报（播报中）"
    }
}

function Build-ContextMenu {
    $cm = [System.Windows.Markup.XamlReader]::Parse($MenuXaml)
    Set-AgentPetContextMenuTheme $cm

    # 1. Character Switcher
    $miCharHeader = New-Object System.Windows.Controls.MenuItem
    $miCharHeader.Header = "切换角色"
    $miCharHeader.FontWeight = "Normal"
    $miCharHeader.Tag = "CharacterSubMenu"

    foreach ($c in $script:CharacterRoster) {
        $item = New-Object System.Windows.Controls.MenuItem
        $item.Header = $c.Label
        $item.IsCheckable = $true
        $item.IsChecked = ($Config.Character -eq $c.Key)
        $item.Tag = $c.Key
        $item.Add_Click({
            param($sender, $e)
            $ck = [string]$sender.Tag
            $Config.Character = $ck
            Save-Config
            Update-Theme
            $targetPose = if ($Config.Pose -and $Config.Pose -ne "auto") { [string]$Config.Pose } else { "happy" }
            Set-PetSprite $targetPose
            Set-TrayIconForRole
            Update-TrayTooltip -Force
            Trigger-PetBounce
            Play-ReleaseSound
            Show-TemporaryQuoteBubble $ck 5.5
            $script:happyUntil = [DateTime]::UtcNow.AddSeconds(2.0)
            Sync-CharacterMenuChecks
        })
        [void]$miCharHeader.Items.Add($item)
    }
    [void]$cm.Items.Add($miCharHeader)

    # 2. Set Character Pose Sub-Menu (设置角色形态)
    $miPoseHeader = New-Object System.Windows.Controls.MenuItem
    $miPoseHeader.Header = "动作形态"
    $miPoseHeader.FontWeight = "Normal"

    $poses = @(
        @{ Key = "auto";  Label = "自动跟随" },
        @{ Key = "idle";  Label = "待机" },
        @{ Key = "think"; Label = "思考" },
        @{ Key = "work";  Label = "工作" },
        @{ Key = "sleep"; Label = "瞌睡" },
        @{ Key = "happy"; Label = "开心" }
    )

    $currentPose = if ($Config.Pose) { [string]$Config.Pose } else { "auto" }

    foreach ($p in $poses) {
        $pItem = New-Object System.Windows.Controls.MenuItem
        $pItem.Header = $p.Label
        $pItem.IsCheckable = $true
        $pItem.IsChecked = ($currentPose -eq $p.Key)
        $pItem.Tag = $p.Key
        $pItem.Add_Click({
            param($sender, $e)
            $pk = [string]$sender.Tag
            $Config.Pose = $pk
            Save-Config
            if ($pk -eq "auto") {
                Set-PetSprite "idle"
            } else {
                Set-PetSprite $pk
            }
            Trigger-PetBounce
            Play-ReleaseSound
            Select-WpfMenuChoice $sender
        })
        [void]$miPoseHeader.Items.Add($pItem)
        if ($p.Key -eq "auto") { [void]$miPoseHeader.Items.Add((New-Object System.Windows.Controls.Separator)) }
    }
    [void]$cm.Items.Add($miPoseHeader)
    [void]$cm.Items.Add((New-Object System.Windows.Controls.Separator))

    # 2. Quick Actions (visibility dynamically follows Tray -> 额度显示 toggles)
    $miShowQuota = New-Object System.Windows.Controls.MenuItem
    $miShowQuota.Header = "Codex 额度"
    $miShowQuota.Add_Click({
        Start-UserBubbleInspection "quota"
    })
    $script:WpfShowQuotaItem = $miShowQuota
    [void]$cm.Items.Add($miShowQuota)

    $miShowClaudeQuota = New-Object System.Windows.Controls.MenuItem
    $miShowClaudeQuota.Header = "Claude 额度"
    $miShowClaudeQuota.Add_Click({
        Start-UserBubbleInspection "claude"
    })
    $script:WpfShowClaudeQuotaItem = $miShowClaudeQuota
    [void]$cm.Items.Add($miShowClaudeQuota)

    $miShowDeepSeek = New-Object System.Windows.Controls.MenuItem
    $miShowDeepSeek.Header = "DeepSeek 余额"
    $miShowDeepSeek.Add_Click({
        Start-UserBubbleInspection "deepseek"
    })
    $script:WpfShowDeepSeekItem = $miShowDeepSeek
    [void]$cm.Items.Add($miShowDeepSeek)

    $miSayQuote = New-Object System.Windows.Controls.MenuItem
    $miSayQuote.Header = "随机台词"
    $miSayQuote.Add_Click({
        Trigger-PetBounce
        Play-ReleaseSound
        Show-TemporaryQuoteBubble $Config.Character 5.5
    })
    [void]$cm.Items.Add($miSayQuote)

    # 2.5 Bubble Default Mode Submenu
    $miBubbleDefault = New-Object System.Windows.Controls.MenuItem
    $miBubbleDefault.Header = "气泡默认偏好"
    $miBubbleDefault.Tag = "BubbleDefaultMenu"
    $miBubbleDefault.Visibility = if ($script:NotifyIcon) { 'Collapsed' } else { 'Visible' }
    foreach ($mOpt in @(
        @{ Key="quota"; Label="Codex 剩余额度" },
        @{ Key="claude"; Label="Claude 订阅额度" },
        @{ Key="deepseek"; Label="DeepSeek 官方余额" },
        @{ Key="quote"; Label="角色闲聊语录" }
    )) {
        $bOptItem = New-Object System.Windows.Controls.MenuItem
        $bOptItem.Header = $mOpt.Label
        $bOptItem.IsCheckable = $true
        $bOptItem.IsChecked = ($Config.BubbleMode -eq $mOpt.Key)
        $bOptItem.Tag = $mOpt.Key
        $bOptItem.Add_Click({
            param($sender, $e)
            $Config.BubbleMode = [string]$sender.Tag
            Save-Config
            if (-not $script:agentBusy) {
                Set-ActiveBubblePanel $Config.BubbleMode
                if ($Config.BubbleMode -eq "quote") {
                    Set-QuoteDisplayText (Get-RandomCharacterQuote $Config.Character) -Animate
                } elseif ($Config.BubbleMode -eq "claude") {
                    Request-ClaudeQuotaRefresh
                } elseif ($Config.BubbleMode -eq "deepseek") {
                    Request-BalanceRefresh
                } else {
                    Request-QuotaRefresh
                }
                Show-Bubble 5.5
            }
            Select-WpfMenuChoice $sender
        })
        [void]$miBubbleDefault.Items.Add($bOptItem)
    }
    [void]$cm.Items.Add($miBubbleDefault)

    [void]$cm.Items.Add((New-Object System.Windows.Controls.Separator))

    $miAppearance = New-Object System.Windows.Controls.MenuItem
    $miAppearance.Header = "外观"
    [void]$cm.Items.Add($miAppearance)

    # 3. Interactive Scale Slider Row + Presets
    $miScale = New-Object System.Windows.Controls.MenuItem
    $miScale.Header = "立绘缩放比例 ($([int][Math]::Round($Config.Scale * 100))%)"

    $scalePanel = New-Object System.Windows.Controls.StackPanel
    $scalePanel.Orientation = "Horizontal"
    $scalePanel.Width = 175
    $scaleSlider = New-Object System.Windows.Controls.Slider
    $scaleSlider.Minimum = 0.6
    $scaleSlider.Maximum = 1.8
    $scaleSlider.Value = [double]$Config.Scale
    $scaleSlider.Width = 125
    $scaleSlider.TickFrequency = 0.05
    $scaleSlider.IsSnapToTickEnabled = $true
    $scaleSlider.VerticalAlignment = "Center"
    $scaleValTxt = New-Object System.Windows.Controls.TextBlock
    $scaleValTxt.Text = "$([int][Math]::Round($Config.Scale * 100))%"
    $scaleValTxt.Margin = "8,0,0,0"
    $scaleValTxt.FontWeight = "SemiBold"
    $scaleValTxt.VerticalAlignment = "Center"

    $scaleSlider.Tag = @{ ValTxt = $scaleValTxt; MenuItem = $miScale }
    $scaleSlider.Add_ValueChanged({
        param($sender, $e)
        $v = [Math]::Round($sender.Value, 2)
        $Config.Scale = $v
        $script:sliderConfigDirty = $true
        if ($sender.Tag) {
            $sender.Tag.ValTxt.Text = "$([int][Math]::Round($v * 100))%"
            $sender.Tag.MenuItem.Header = "立绘缩放比例 ($([int][Math]::Round($v * 100))%)"
            foreach ($preset in $sender.Tag.MenuItem.Items) {
                if ($preset -is [System.Windows.Controls.MenuItem] -and $preset.IsCheckable) {
                    $preset.IsChecked = ([Math]::Abs($v - [double]$preset.Tag) -lt 0.03)
                }
            }
        }
        Update-Scale
        Update-BubbleScale
        Update-Facing
    })
    $scaleSlider.Add_PreviewMouseLeftButtonUp({ Save-PendingSliderConfig })
    $scaleSlider.Add_LostMouseCapture({ Save-PendingSliderConfig })
    $scaleSlider.Add_LostKeyboardFocus({ Save-PendingSliderConfig })

    [void]$scalePanel.Children.Add($scaleSlider)
    [void]$scalePanel.Children.Add($scaleValTxt)
    $miScaleSliderItem = New-Object System.Windows.Controls.MenuItem
    $miScaleSliderItem.Header = $scalePanel
    $miScaleSliderItem.StaysOpenOnClick = $true
    [void]$miScale.Items.Add($miScaleSliderItem)

    foreach ($sp in @(0.8, 1.0, 1.15, 1.3, 1.5)) {
        $spItem = New-Object System.Windows.Controls.MenuItem
        $spItem.Header = "$([int]($sp * 100))%"
        $spItem.IsCheckable = $true
        $spItem.IsChecked = ([Math]::Abs($Config.Scale - $sp) -lt 0.03)
        $spItem.Tag = [double]$sp
        $spItem.Add_Click({
            param($sender, $e)
            # The slider's existing handler keeps the header, presets and geometry in sync.
            $sender.Parent.Items[0].Header.Children[0].Value = [double]$sender.Tag
            Save-Config
            Select-WpfMenuChoice $sender
        })
        [void]$miScale.Items.Add($spItem)
    }
    [void]$miAppearance.Items.Add($miScale)

    # 4b. Bubble Scale Sub-Menu (气泡缩放 [0.8, 1.3])
    $currBS = if ($Config.BubbleScale) { [double]$Config.BubbleScale } else { 1.0 }
    $currBS = [Math]::Max(0.8, [Math]::Min(1.3, $currBS))
    $miBubbleScale = New-Object System.Windows.Controls.MenuItem
    $miBubbleScale.Header = "气泡缩放 ($([int][Math]::Round($currBS * 100))%)"
    $bsPresets = @(
        @{ Label = "80%";       Val = 0.80 },
        @{ Label = "✦ 100%";    Val = 1.00 },
        @{ Label = "115%";      Val = 1.15 },
        @{ Label = "130%";      Val = 1.30 }
    )
    foreach ($bp in $bsPresets) {
        $bItem = New-Object System.Windows.Controls.MenuItem
        $bItem.Header = $bp.Label
        $bItem.IsCheckable = $true
        $bItem.IsChecked = ([Math]::Abs($currBS - $bp.Val) -lt 0.04)
        $bItem.Tag = [double]$bp.Val
        $bItem.Add_Click({
            param($sender, $e)
            $Config.BubbleScale = [Math]::Max(0.8, [Math]::Min(1.3, [double]$sender.Tag))
            Save-Config
            Update-BubbleScale
            Show-ScalePreviewBubble
            $sender.Parent.Header = "气泡缩放 ($([int][Math]::Round($Config.BubbleScale * 100))%)"
            Select-WpfMenuChoice $sender
        })
        [void]$miBubbleScale.Items.Add($bItem)
    }
    [void]$miAppearance.Items.Add($miBubbleScale)


    # 5. Bubble Font Size Sub-Menu (气泡字体大小适配)
    $currFS = if ($Config.FontScale) { [double]$Config.FontScale } else { 1.0 }
    $miFont = New-Object System.Windows.Controls.MenuItem
    $miFont.Header = "气泡字体大小 ($([int][Math]::Round($currFS * 100))%)"
    $fontPresets = @(
        @{ Label = "88%";       Val = 0.88 },
        @{ Label = "100%"; Val = 1.00 },
        @{ Label = "115%";  Val = 1.15 },
        @{ Label = "130%";  Val = 1.30 }
    )
    foreach ($fp in $fontPresets) {
        $fItem = New-Object System.Windows.Controls.MenuItem
        $fItem.Header = $fp.Label
        $fItem.IsCheckable = $true
        $fItem.IsChecked = ([Math]::Abs($currFS - $fp.Val) -lt 0.04)
        $fItem.Tag = [double]$fp.Val
        $fItem.Add_Click({
            param($sender, $e)
            $Config.FontScale = [double]$sender.Tag
            Save-Config
            Update-FontScale
            Show-ScalePreviewBubble
            $sender.Parent.Header = "气泡字体大小 ($([int][Math]::Round($Config.FontScale * 100))%)"
            Select-WpfMenuChoice $sender
        })
        [void]$miFont.Items.Add($fItem)
    }
    [void]$miAppearance.Items.Add($miFont)

    # 5b. Ticket Stamp Style Sub-Menu (精致压纹 / 简笔画压纹)
    $miStampStyle = New-Object System.Windows.Controls.MenuItem
    $miStampStyle.Header = "气泡印章风格"
    $curStampStyle = if ([string]$Config.QuotaStampStyle -eq "lineart") { "lineart" } else { "embossed" }
    foreach ($stOpt in @(
        @{ Key = "embossed"; Label = "精致压纹" },
        @{ Key = "lineart";  Label = "简笔画压纹" }
    )) {
        $stItem = New-Object System.Windows.Controls.MenuItem
        $stItem.Header = $stOpt.Label
        $stItem.IsCheckable = $true
        $stItem.IsChecked = ($curStampStyle -eq $stOpt.Key)
        $stItem.Tag = $stOpt.Key
        $stItem.Add_Click({
            param($sender, $e)
            Set-QuotaStampStyle ([string]$sender.Tag) -Preview
        })
        [void]$miStampStyle.Items.Add($stItem)
    }
    $script:WpfStampStyleMenu = $miStampStyle
    [void]$miAppearance.Items.Add($miStampStyle)

    # 5. Sound & Volume Slider
    $miSound = New-Object System.Windows.Controls.MenuItem
    $miSound.Header = "音效与音量"

    $miSoundToggle = New-Object System.Windows.Controls.MenuItem
    $miSoundToggle.Header = "启用点击语音音效"
    $miSoundToggle.IsCheckable = $true
    $miSoundToggle.IsChecked = [bool]$Config.SoundEnabled
    $miSoundToggle.Add_Click({
        param($sender, $e)
        $Config.SoundEnabled = -not $Config.SoundEnabled
        $sender.IsChecked = [bool]$Config.SoundEnabled
        Save-Config
        if ($Config.SoundEnabled) { Play-ReleaseSound }
    })
    [void]$miSound.Items.Add($miSoundToggle)

    $volPanel = New-Object System.Windows.Controls.StackPanel
    $volPanel.Orientation = "Horizontal"
    $volPanel.Width = 175
    $volSlider = New-Object System.Windows.Controls.Slider
    $volSlider.Minimum = 0
    $volSlider.Maximum = 1000
    $volSlider.Value = [double]$Config.SoundVolume
    $volSlider.Width = 125
    $volSlider.TickFrequency = 50
    $volSlider.IsSnapToTickEnabled = $true
    $volSlider.VerticalAlignment = "Center"
    $volTxt = New-Object System.Windows.Controls.TextBlock
    $volTxt.Text = "$([int][Math]::Round($Config.SoundVolume / 10))%"
    $volTxt.Margin = "8,0,0,0"
    $volTxt.FontWeight = "SemiBold"
    $volTxt.VerticalAlignment = "Center"

    $volSlider.Tag = $volTxt
    $volSlider.Add_ValueChanged({
        param($sender, $e)
        $v = [int][Math]::Round($sender.Value)
        $Config.SoundVolume = $v
        $script:sliderConfigDirty = $true
        if ($sender.Tag) { $sender.Tag.Text = "$([int][Math]::Round($v / 10))%" }
    })
    $volSlider.Add_PreviewMouseLeftButtonUp({ Save-PendingSliderConfig })
    $volSlider.Add_LostMouseCapture({ Save-PendingSliderConfig })
    $volSlider.Add_LostKeyboardFocus({ Save-PendingSliderConfig })

    [void]$volPanel.Children.Add($volSlider)
    [void]$volPanel.Children.Add($volTxt)
    $miVolSliderItem = New-Object System.Windows.Controls.MenuItem
    $miVolSliderItem.Header = $volPanel
    $miVolSliderItem.StaysOpenOnClick = $true
    [void]$miSound.Items.Add($miVolSliderItem)

    [void]$miSound.Items.Add((New-Object System.Windows.Controls.Separator))

    $miTaskCompleteMenu = New-Object System.Windows.Controls.MenuItem
    $script:WpfTaskCompleteMenu = $miTaskCompleteMenu

    $miTaskCompleteToggle = New-Object System.Windows.Controls.MenuItem
    $miTaskCompleteToggle.Header = "任务完成声音提醒"
    $miTaskCompleteToggle.IsCheckable = $true
    $script:WpfTaskSoundMenuItem = $miTaskCompleteToggle
    $miTaskCompleteToggle.Add_Click({
        $Config.TaskCompleteSoundEnabled = -not ($Config.TaskCompleteSoundEnabled -ne $false)
        Save-Config
        Sync-WpfTaskCompleteMenu
    })
    [void]$miTaskCompleteMenu.Items.Add($miTaskCompleteToggle)
    [void]$miTaskCompleteMenu.Items.Add((New-Object System.Windows.Controls.Separator))

    $miTaskSources = New-Object System.Windows.Controls.MenuItem
    $miTaskSources.Header = "提醒来源"
    $script:WpfTaskSourcesMenu = $miTaskSources

    $miAgComplete = New-Object System.Windows.Controls.MenuItem
    $miAgComplete.Header = "Antigravity"
    $miAgComplete.IsCheckable = $true
    $script:WpfAgCompleteMenuItem = $miAgComplete
    $miAgComplete.Add_Click({
        $Config.AntigravityTranscriptCompleteEnabled = -not [bool]$Config.AntigravityTranscriptCompleteEnabled
        Save-Config
        Sync-WpfTaskCompleteMenu
    })
    [void]$miTaskSources.Items.Add($miAgComplete)

    $miCodexComplete = New-Object System.Windows.Controls.MenuItem
    $miCodexComplete.Header = "Codex"
    $miCodexComplete.IsCheckable = $true
    $script:WpfCodexCompleteMenuItem = $miCodexComplete
    $miCodexComplete.Add_Click({
        $Config.CodexTaskCompleteEnabled = -not ($Config.CodexTaskCompleteEnabled -ne $false)
        Save-Config
        Sync-WpfTaskCompleteMenu
    })
    [void]$miTaskSources.Items.Add($miCodexComplete)

    $miDshComplete = New-Object System.Windows.Controls.MenuItem
    $miDshComplete.Header = "DSH"
    $miDshComplete.IsCheckable = $true
    $script:WpfDshCompleteMenuItem = $miDshComplete
    $miDshComplete.Add_Click({
        $Config.DshTaskCompleteEnabled = -not ($Config.DshTaskCompleteEnabled -ne $false)
        Save-Config
        Sync-WpfTaskCompleteMenu
    })
    [void]$miTaskSources.Items.Add($miDshComplete)

    $miClaudeComplete = New-Object System.Windows.Controls.MenuItem
    $miClaudeComplete.Header = "Claude Code"
    $miClaudeComplete.IsCheckable = $true
    $script:WpfClaudeCompleteMenuItem = $miClaudeComplete
    $miClaudeComplete.Add_Click({
        $Config.ClaudeTaskCompleteEnabled = -not ($Config.ClaudeTaskCompleteEnabled -ne $false)
        Save-Config
        Sync-WpfTaskCompleteMenu
    })
    [void]$miTaskSources.Items.Add($miClaudeComplete)

    [void]$miTaskCompleteMenu.Items.Add($miTaskSources)

    $miMuteHidden = New-Object System.Windows.Controls.MenuItem
    $miMuteHidden.Header = "隐藏气泡/桌宠时关闭铃声"
    $miMuteHidden.IsCheckable = $true
    $script:WpfMuteHiddenMenuItem = $miMuteHidden
    $miMuteHidden.Add_Click({
        $Config.MuteTaskSoundWhenHidden = -not ($Config.MuteTaskSoundWhenHidden -ne $false)
        Save-Config
        Sync-WpfTaskCompleteMenu
    })
    [void]$miTaskCompleteMenu.Items.Add($miMuteHidden)

    $miQuietToggle = New-Object System.Windows.Controls.MenuItem
    $miQuietToggle.Header = "启用免打扰时段静音"
    $miQuietToggle.IsCheckable = $true
    $script:WpfQuietToggleMenuItem = $miQuietToggle
    $miQuietToggle.Add_Click({
        $Config.QuietHoursEnabled = -not [bool]$Config.QuietHoursEnabled
        Save-Config
        Sync-WpfTaskCompleteMenu
    })
    [void]$miTaskCompleteMenu.Items.Add($miQuietToggle)

    $miQuietPresets = New-Object System.Windows.Controls.MenuItem
    $script:WpfQuietPresetsMenu = $miQuietPresets
    foreach ($qp in @(
        @{ Label = "夜间 (23:00–08:00)"; Tag = "23:00-08:00" },
        @{ Label = "晚睡 (00:00–09:00)"; Tag = "00:00-09:00" },
        @{ Label = "早睡 (22:00–07:00)"; Tag = "22:00-07:00" },
        @{ Label = "午休 (12:30–14:00)"; Tag = "12:30-14:00" }
    )) {
        $qpWpf = New-Object System.Windows.Controls.MenuItem
        $qpWpf.Header = $qp.Label
        $qpWpf.IsCheckable = $true
        $qpWpf.Tag = $qp.Tag
        $qpWpf.Add_Click({
            param($sender, $e)
            Set-QuietHoursPreset ([string]$sender.Tag)
        })
        [void]$miQuietPresets.Items.Add($qpWpf)
    }
    [void]$miTaskCompleteMenu.Items.Add($miQuietPresets)
    [void]$miTaskCompleteMenu.Items.Add((New-Object System.Windows.Controls.Separator))
    $miPreviewComplete = New-Object System.Windows.Controls.MenuItem
    $miPreviewComplete.Header = "试听完成提示音"
    $miPreviewComplete.Add_Click({ [void](Play-TaskCompleteSound -Preview) })
    [void]$miTaskCompleteMenu.Items.Add($miPreviewComplete)
    [void]$miSound.Items.Add($miTaskCompleteMenu)
    Sync-WpfTaskCompleteMenu

    # 6. Auto-Quotes (定时碎碎念)
    $miAutoQuote = New-Object System.Windows.Controls.MenuItem
    $miAutoQuote.Header = "定时碎碎念"
    $aqPresets = @(
        @{ Label = "关闭";      Val = 0 },
        @{ Label = "每 1 分钟"; Val = 1 },
        @{ Label = "每 3 分钟"; Val = 3 },
        @{ Label = "每 5 分钟"; Val = 5 },
        @{ Label = "每 15 分钟"; Val = 15 }
    )
    foreach ($aq in $aqPresets) {
        $aqItem = New-Object System.Windows.Controls.MenuItem
        $aqItem.Header = $aq.Label
        $aqItem.IsCheckable = $true
        $aqItem.IsChecked = ([int]$Config.AutoQuoteMinutes -eq $aq.Val)
        $aqItem.Tag = [int]$aq.Val
        $aqItem.Add_Click({
            param($sender, $e)
            $Config.AutoQuoteMinutes = [int]$sender.Tag
            Save-Config
            $script:lastAutoQuoteTime = [DateTime]::UtcNow
            Select-WpfMenuChoice $sender
        })
        [void]$miAutoQuote.Items.Add($aqItem)
    }

    # 7. Sleep Timeout
    $miSleep = New-Object System.Windows.Controls.MenuItem
    $miSleep.Header = "打盹时间"
    $sleepPresets = @(
        @{ Label = "30 秒";    Val = 30 },
        @{ Label = "1 分钟";   Val = 60 },
        @{ Label = "3 分钟";   Val = 180 },
        @{ Label = "5 分钟";   Val = 300 },
        @{ Label = "从不打盹"; Val = 999999 }
    )
    foreach ($slp in $sleepPresets) {
        $sItem = New-Object System.Windows.Controls.MenuItem
        $sItem.Header = $slp.Label
        $sItem.IsCheckable = $true
        $sItem.IsChecked = ([int]$Config.SleepSeconds -eq $slp.Val)
        $sItem.Tag = [int]$slp.Val
        $sItem.Add_Click({
            param($sender, $e)
            $Config.SleepSeconds = [int]$sender.Tag
            Save-Config
            $script:lastInteractTime = [DateTime]::UtcNow
            Select-WpfMenuChoice $sender
        })
        [void]$miSleep.Items.Add($sItem)
    }
    [void]$cm.Items.Add($miSleep)
    [void]$cm.Items.Add($miAutoQuote)
    [void]$cm.Items.Add($miSound)

    [void]$cm.Items.Add((New-Object System.Windows.Controls.Separator))

    $miBroadcast = New-Object System.Windows.Controls.MenuItem
    $miBroadcast.Tag = "BroadcastMenu"
    Sync-WpfBroadcastMenu $miBroadcast
    $b10 = New-Object System.Windows.Controls.MenuItem; $b10.Header = "暂停播报 10 分钟"
    $b10.Add_Click({ param($sender, $e) $Config.PauseMonitorUntil = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + 600000; Apply-AgentStatus @{ state = "idle" }; Save-Config; Sync-WpfBroadcastMenu $sender.Parent })
    [void]$miBroadcast.Items.Add($b10)
    $b30 = New-Object System.Windows.Controls.MenuItem; $b30.Header = "暂停播报 30 分钟"
    $b30.Add_Click({ param($sender, $e) $Config.PauseMonitorUntil = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() + 1800000; Apply-AgentStatus @{ state = "idle" }; Save-Config; Sync-WpfBroadcastMenu $sender.Parent })
    [void]$miBroadcast.Items.Add($b30)
    $bResume = New-Object System.Windows.Controls.MenuItem; $bResume.Header = "立即恢复播报"
    $bResume.Add_Click({ param($sender, $e) $Config.PauseMonitorUntil = 0; Save-Config; Sync-WpfBroadcastMenu $sender.Parent })
    [void]$miBroadcast.Items.Add($bResume)
    [void]$cm.Items.Add($miBroadcast)

    # 8. Hover Details, Topmost & Reset Position
    $miHoverDetail = New-Object System.Windows.Controls.MenuItem
    $miHoverDetail.Header = "悬停详情"
    $miHoverDetail.IsCheckable = $true
    $miHoverDetail.IsChecked = [bool]$Config.HoverDetailsEnabled
    $script:WpfHoverDetailMenuItem = $miHoverDetail
    $miHoverDetail.Add_Click({
        Set-HoverDetailsEnabled (-not [bool]$Config.HoverDetailsEnabled)
    })
    [void]$cm.Items.Add($miHoverDetail)
    $miViewTaskDetail = New-Object System.Windows.Controls.MenuItem
    $miViewTaskDetail.Header = "查看任务详情"
    $miViewTaskDetail.Visibility = 'Collapsed'
    $script:WpfViewTaskDetailMenuItem = $miViewTaskDetail
    $miViewTaskDetail.Add_Click({
        [void]$Window.Dispatcher.BeginInvoke([System.Windows.Threading.DispatcherPriority]::ContextIdle,
            [Action]{ Show-TaskDetailFromMenu -Keyboard })
    })
    [void]$cm.Items.Add($miViewTaskDetail)

    $miTop = New-Object System.Windows.Controls.MenuItem
    $miTop.Header = "窗口置顶"
    $miTop.IsCheckable = $true
    $miTop.IsChecked = [bool]$Config.Topmost
    $miTop.Add_Click({
        param($sender, $e)
        $Config.Topmost = -not $Config.Topmost
        $sender.IsChecked = [bool]$Config.Topmost
        Sync-AgentPetTopmost -Force
        Save-Config
    })
    [void]$cm.Items.Add($miTop)

    $cm.Add_Opened({
        param($sender, $e)
        Set-AgentPetContextMenuTheme $sender
        foreach ($item in $sender.Items) {
            if ($item.Tag -eq "BubbleDefaultMenu") {
                $item.Visibility = if ($script:NotifyIcon) { 'Collapsed' } else { 'Visible' }
                foreach ($choice in $item.Items) { $choice.IsChecked = ($choice.Tag -eq $Config.BubbleMode) }
            } elseif ($item.Tag -eq "BroadcastMenu") {
                Sync-WpfBroadcastMenu $item
            }
        }
        if ($script:WpfHoverDetailMenuItem) {
            $script:WpfHoverDetailMenuItem.IsChecked = [bool]$Config.HoverDetailsEnabled
        }
        if ($script:WpfViewTaskDetailMenuItem) {
            $script:WpfViewTaskDetailMenuItem.Visibility = if (Test-TaskDetailAvailable) { 'Visible' } else { 'Collapsed' }
        }
        Sync-QuotaDisplayMenus
        Sync-WpfTaskCompleteMenu
        Sync-CharacterMenuChecks
    })
    $cm.Add_Closed({ Save-PendingSliderConfig })

    [void]$cm.Items.Add((New-Object System.Windows.Controls.Separator))

    $miResetPos = New-Object System.Windows.Controls.MenuItem
    $miResetPos.Header = "重置位置到右下角"
    $miResetPos.Add_Click({
        $wa = [System.Windows.SystemParameters]::WorkArea
        $Window.Left = $wa.Right - $Window.Width - 28
        $Window.Top  = $wa.Bottom - $Window.Height - 16
        $Config.Left = $Window.Left
        $Config.Top  = $Window.Top
        Save-Config
        Update-Facing
    })
    [void]$cm.Items.Add($miResetPos)

    [void]$cm.Items.Add((New-Object System.Windows.Controls.Separator))

    # 9. Version Info & Exit
    $miExit = New-Object System.Windows.Controls.MenuItem
    $miExit.Header = "退出 AgentPet"
    $miExit.Tag = "AgentPet v$script:AppVersion"
    $miExit.Style = $cm.Resources['ExitMenuItemStyle']
    $miExit.Add_Click({
        $Window.Close()
    })
    [void]$cm.Items.Add($miExit)

    # Root icons use the same 20-unit coordinate space and stay aligned with the row text.
    $rowIcons = @(
        @{ Item = $miCharHeader; Data = 'M 10,2 A 3.2,3.2 0 1 1 9.99,2 M 3,17 C 3,10 17,10 17,17' }
        @{ Item = $miPoseHeader; Data = 'M 8,2 Q 9,7 14,8 Q 9,9 8,14 Q 7,9 2,8 Q 7,7 8,2 M 15,11 V 17 M 12,14 H 18' }
        @{ Item = $miShowQuota; Data = 'M 3,15 A 8,8 0 1 1 17,15 H 3 M 9,12 L 13,8' }
        @{ Item = $miShowClaudeQuota; Data = 'M 10,3 A 7,7 0 1 1 9.99,3 M 10,6.5 A 3.5,3.5 0 1 1 9.99,6.5' }
        @{ Item = $miShowDeepSeek; Data = 'M 16,6 H 4 Q 2,6 2,8 V 15 Q 2,17 4,17 H 16 Q 18,17 18,15 V 8 Q 18,6 16,6 M 3,6 L 14,3 Q 16,3 16,6 M 18,10 H 13 A 1.5,1.5 0 0 0 13,13 H 18' }
        @{ Item = $miSayQuote; Data = 'M 5,14 L 3,17 V 12 A 7,7 0 1 1 9,16 Q 7,16 5,14 Z M 6,9 H 14 M 6,12 H 11' }
        @{ Item = $miBubbleDefault; Data = 'M 5,15 L 3,17 V 12 A 7,7 0 1 1 9,16 Q 7,16 5,15 Z M 6,9 H 13 M 8,7 V 11' }
        @{ Item = $miAppearance; Data = 'M 11,2 A 8,8 0 1 0 10,18 H 11 Q 13,18 12,16 Q 10,13 14,13 H 16 Q 18,13 18,10 A 8,8 0 0 0 11,2 Z M 6,9 H 6.2 M 8,6 H 8.2 M 12,6 H 12.2 M 15,8 H 15.2' }
        @{ Item = $miSleep; Data = 'M 10,2 A 8,8 0 1 0 18,12 A 7,7 0 0 1 10,2 Z' }
        @{ Item = $miAutoQuote; Data = 'M 4,3 H 16 Q 18,3 18,5 V 12 Q 18,14 16,14 H 8 L 3,18 V 5 Q 3,3 4,3 Z M 6,7 H 14 M 6,10 H 12' }
        @{ Item = $miSound; Data = 'M 3,7 H 6 L 10,4 V 16 L 6,13 H 3 Z M 13,7 Q 16,10 13,13 M 15,4 Q 20,10 15,16' }
        @{ Item = $miBroadcast; Data = 'M 4,14 H 16 Q 14,12 14,8 A 4,4 0 0 0 6,8 Q 6,12 4,14 Z M 8,17 Q 10,19 12,17' }
        @{ Item = $miHoverDetail; Data = 'M 3,4 H 17 V 16 H 3 Z M 3,8 H 17 M 6,6 H 6.2' }
        @{ Item = $miViewTaskDetail; Data = 'M 3,4 H 17 V 16 H 3 Z M 6,8 H 14 M 6,12 H 14' }
        @{ Item = $miTop; Data = 'M 8,3 H 14 L 13,9 L 16,12 H 5 L 8,9 Z M 10,12 V 18' }
        @{ Item = $miResetPos; Data = 'M 4,4 L 15,15 M 8,15 H 15 V 8' }
    )
    foreach ($row in $rowIcons) {
        $icon = New-Object System.Windows.Shapes.Path
        $icon.Data = [System.Windows.Media.Geometry]::Parse($row.Data)
        $icon.Width = 15
        $icon.Height = 15
        $icon.Stretch = 'Uniform'
        $icon.StrokeThickness = 1.25
        $icon.StrokeStartLineCap = 'Round'
        $icon.StrokeEndLineCap = 'Round'
        $icon.StrokeLineJoin = 'Round'
        $icon.SetResourceReference([System.Windows.Shapes.Shape]::StrokeProperty, 'MenuMutedBrush')
        $row.Item.Icon = $icon
        $row.Item.MinHeight = 32
    }
    foreach ($item in @($miShowQuota, $miShowClaudeQuota, $miShowDeepSeek, $miSayQuote)) {
        $item.SetResourceReference([System.Windows.Controls.Control]::BackgroundProperty, 'MenuQuickBrush')
    }

    $Window.ContextMenu = $cm
    Sync-QuotaDisplayMenus
}

$PetImage.Add_MouseRightButtonUp({
    param($s, $e)
    $e.Handled = $true
    if ($Window.ContextMenu) {
        $Window.ContextMenu.PlacementTarget = $PetImage
        $Window.ContextMenu.IsOpen = $true
    }
})

# ============================================================================
# 13. Mouse Drag, Click & Bubble Mode Interaction
# ============================================================================
$script:lastInteractTime  = [DateTime]::UtcNow
$script:lastAutoQuoteTime = [DateTime]::UtcNow
$script:happyUntil        = [DateTime]::MinValue
$script:agentBusy         = $false
$script:userInspectUntil  = [DateTime]::MinValue
$script:refreshingUntil   = [DateTime]::MinValue
$script:isDragging        = $false
$script:mouseDownScreen   = New-Object System.Windows.Point(0, 0)
$script:winStartLeft          = 0.0
$script:winStartTop           = 0.0
$script:releasingPetMouseUp   = $false

$PetImage.Add_MouseLeftButtonDown({
    param($s, $e)
    $script:lastInteractTime = [DateTime]::UtcNow
    $script:isDragging = $false
    $script:releasingPetMouseUp = $false
    $source = [System.Windows.PresentationSource]::FromVisual($Window)
    $script:dpiX = if ($source -and $source.CompositionTarget) { $source.CompositionTarget.TransformToDevice.M11 } else { 1.0 }
    $script:dpiY = if ($source -and $source.CompositionTarget) { $source.CompositionTarget.TransformToDevice.M22 } else { 1.0 }
    $script:ignorePetUp = $false
    $script:mouseDownScreen = $PetImage.PointToScreen($e.GetPosition($PetImage))
    $script:winStartLeft = $Window.Left
    $script:winStartTop  = $Window.Top
    [void]$PetImage.CaptureMouse()
    Start-PetPressSquash
    Play-PressSound
    $e.Handled = $true
})

$PetImage.Add_MouseMove({
    param($s, $e)
    if ($PetImage.IsMouseCaptured -and $e.LeftButton -eq [System.Windows.Input.MouseButtonState]::Pressed) {
        $curScreen = $PetImage.PointToScreen($e.GetPosition($PetImage))
        $dx = ($curScreen.X - $script:mouseDownScreen.X) / $script:dpiX
        $dy = ($curScreen.Y - $script:mouseDownScreen.Y) / $script:dpiY
        if ((-not $script:isDragging) -and ([Math]::Abs($dx) -gt 5 -or [Math]::Abs($dy) -gt 5)) {
            $script:isDragging = $true
            Close-HoverDetailCard
        }
        if ($script:isDragging) {
            $candidateLeft = $script:winStartLeft + $dx
            $candidateTop  = $script:winStartTop + $dy
            $dragBounds = Get-CharacterDragBounds $candidateLeft $candidateTop
            $Window.Left = [Math]::Max($dragBounds.MinLeft, [Math]::Min($dragBounds.MaxLeft, $candidateLeft))
            $Window.Top  = [Math]::Max($dragBounds.MinTop, [Math]::Min($dragBounds.MaxTop, $candidateTop))
            Update-Facing
        }
    }
})

function Release-PetMouseCapture {
    if ($PetImage -and $PetImage.IsMouseCaptured) {
        $PetImage.ReleaseMouseCapture()
    }
}

$PetImage.Add_MouseLeftButtonUp({
    param($s, $e)
    if ($script:ignorePetUp) { $e.Handled = $true; return }
    $wasDragging = [bool]$script:isDragging
    $script:isDragging = $false
    $script:releasingPetMouseUp = $true
    try {
        Release-PetMouseCapture
    } finally {
        $script:releasingPetMouseUp = $false
    }
    if ($wasDragging) {
        Clamp-CharacterWindowPosition
        $Config.Left = [Math]::Round($Window.Left)
        $Config.Top  = [Math]::Round($Window.Top)
        Save-Config
        Update-Facing
        Trigger-PetBounce
    } else {
        Stop-UserBubbleInspection
        $script:manualBubbleHidden = $false
        Trigger-PetBounce
        Play-ReleaseSound
        $script:happyUntil = [DateTime]::UtcNow.AddSeconds(1.8)
        $defMode = if ($Config.BubbleMode -in @("quota","claude","deepseek","quote")) { $Config.BubbleMode } else { "quota" }
        if ($script:agentBusy -and $script:lastAgentState -in @("waiting", "approval")) {
            Set-ActiveBubblePanel "work"
            Show-Bubble 0
        } elseif ($script:agentBusy) {
            # Temporary view default panel for 8.0s during busy state without changing default preference
            $script:userInspectUntil = [DateTime]::UtcNow.AddSeconds(8.0)
            if ($defMode -eq "quote") {
                Set-QuoteDisplayText (Get-RandomCharacterQuote $Config.Character) -Animate
            } elseif ($defMode -eq "claude") {
                Request-ClaudeQuotaRefresh
            } elseif ($defMode -eq "deepseek") {
                Request-BalanceRefresh
            } else {
                Request-QuotaRefresh
            }
            Set-ActiveBubblePanel $defMode
            Show-Bubble 8.0
        } else {
            Set-PetSprite "happy"
            if (-not $script:isBubbleOpen) {
                if ($defMode -eq "quote") {
                    Set-QuoteDisplayText (Get-RandomCharacterQuote $Config.Character) -Animate
                } elseif ($defMode -eq "claude") {
                    Request-ClaudeQuotaRefresh
                } elseif ($defMode -eq "deepseek") {
                    Request-BalanceRefresh
                } else {
                    Request-QuotaRefresh
                }
                Set-ActiveBubblePanel $defMode
                Show-Bubble 5.5
            } else {
                Show-Bubble 5.5
            }
        }
    }
    $e.Handled = $true
})

$PetImage.Add_LostMouseCapture({
    if ($script:releasingPetMouseUp) { return }
    $script:ignorePetUp = $true
    if ($script:isDragging) {
        Clamp-CharacterWindowPosition
        $Config.Left = [Math]::Round($Window.Left)
        $Config.Top = [Math]::Round($Window.Top)
        Save-Config
        Update-Facing
    }
    $script:isDragging = $false

    if ($PetScale -and ($PetScale.ScaleY -lt 0.96 -or $PetScale.ScaleX -gt 1.04)) {
        Trigger-PetBounce
    }
})

# Clicking speech bubble blank area cycles enabled panels without modifying $Config.BubbleMode
$Bubble.Add_MouseLeftButtonUp({
    param($s, $e)
    if ($script:currentBubblePanel -eq "work" -and $script:isBubbleOpen -and
        $Config.ClickBubbleOpensAgent -ne $false -and $script:lastAgentState -in @("waiting", "approval", "success", "done") -and
        $script:lastWorkStatusObj.completion.outcome -notin @("aborted", "failed")) {
        if ($WorkDetailButton -and (Test-VisualElementInside $e.OriginalSource $WorkDetailButton)) { return }
        $now = [DateTime]::UtcNow
        $script:lastInteractTime = $now
        $status = $script:lastWorkStatusObj
        $feedback = Invoke-FocusWaitingAgentWindow $status
        if ($feedback) {
            $script:workFocusFeedbackKey = Get-WaitingBubbleFeedbackKey $status
            $script:workFocusFeedbackUntil = $now.AddSeconds(3)
        } else {
            $script:workFocusFeedbackUntil = $null
            Trigger-PetBounce
            Play-ReleaseSound
        }
        Set-BubbleFeedbackText $WorkFocusFeedbackText $WorkTask $feedback
        $e.Handled = $true
        return
    }
    # Only background surfaces cycle panels. Text and button templates are separate targets.
    if ($e.OriginalSource -notin @($Bubble, $BubbleBorder, $QuoteCloudHost, $QuoteCloudPath, $QuotePanel,
                                   $WorkBodyArea, $DeepSeekHeaderBanner,
                                   $DeepSeekBodyHost, $DeepSeekFrostedCard,
                                   $ClaudeQuotaPanel, $ClaudeQuotaHeaderBanner, $ClaudeQuotaHeaderGrid,
                                   $ClaudeQuotaBodyHost, $ClaudeDualView, $ClaudeWeeklyView, $ClaudeEmptyView,
                                   $ClaudeQuotaFooter, $Tail, $TailNear)) {
        return
    }
    $script:lastInteractTime = [DateTime]::UtcNow
    if ($script:lastAgentState -in @("waiting", "approval")) { $e.Handled = $true; return }
    if ($script:agentBusy -and [DateTime]::UtcNow -ge $script:userInspectUntil) { return }
    Trigger-PetBounce
    Play-ReleaseSound

    $cur = if ($script:currentBubblePanel) { $script:currentBubblePanel } else { "quota" }
    $nextMode = Get-NextBubbleCycleMode $cur

    if (($script:agentBusy -or $script:userInspectPanel) -and $nextMode -in @("quota", "claude", "deepseek")) {
        Start-UserBubbleInspection $nextMode
        $e.Handled = $true
        return
    }
    if ($nextMode -eq "quote") {
        Show-TemporaryQuoteBubble $Config.Character 5.5
        $e.Handled = $true
        return
    }
    $script:manualBubbleHidden = $false
    if ($nextMode -eq "deepseek") {
        Request-BalanceRefresh
    } elseif ($nextMode -eq "claude") {
        Request-ClaudeQuotaRefresh
    } else {
        Request-QuotaRefresh
    }
    Set-ActiveBubblePanel $nextMode
    Show-Bubble 5.5
    $e.Handled = $true
})

# Button click event isolation
if ($QuoteText) {
    $QuoteText.Add_MouseLeftButtonUp({
        param($s, $e)
        if ($script:QuoteTypewriterTimer -and $script:QuoteTypewriterTimer.IsEnabled) {
            Stop-QuoteTypewriter -RevealFull
        }
    })
}
if ($QuoteHintBadge) {
    $QuoteHintBadge.Add_Click({
        param($s, $e)
        $e.Handled = $true
        Show-TemporaryQuoteBubble $Config.Character 5.5
    })
}
if ($RefreshDeepSeekBtn) {
    $RefreshDeepSeekBtn.Add_Click({
        param($s, $e)
        $e.Handled = $true
        Start-UserBubbleInspection "deepseek"
    })
}
if ($RefreshQuotaBtn) {
    $RefreshQuotaBtn.Add_Click({
        param($s, $e)
        $e.Handled = $true
        Start-UserBubbleInspection "quota"
    })
}
if ($RefreshClaudeQuotaBtn) {
    $RefreshClaudeQuotaBtn.Add_Click({
        param($s, $e)
        $e.Handled = $true
        Start-UserBubbleInspection "claude"
    })
}


# ============================================================================
# 14. Background Node.js Agent & Quota Monitor Integration
# ============================================================================
$script:MonitorProc = $null

$script:CachedNodeExe = $null
$script:LastNodeScanTime = [DateTime]::MinValue

function Test-MonitorNode([string]$file) {
    if (-not [IO.File]::Exists($file)) { return $false }
    try {
        $v = [Diagnostics.FileVersionInfo]::GetVersionInfo($file)
        return ($v.FileMajorPart -ge 24 -or ($v.FileMajorPart -eq 22 -and $v.FileMinorPart -ge 15))
    } catch { return $false }
}

function Find-NodeExe {
    if ($script:CachedNodeExe -and (Test-Path -LiteralPath $script:CachedNodeExe)) {
        return $script:CachedNodeExe
    }
    $now = [DateTime]::UtcNow
    if (($now - $script:LastNodeScanTime).TotalSeconds -lt 30) {
        return $null
    }
    $script:LastNodeScanTime = $now

    $fromPath = @(Get-Command node.exe -CommandType Application -All -ErrorAction SilentlyContinue | ForEach-Object { $_.Source })
    $candidates = $fromPath + @(
        "C:\Program Files\nodejs\node.exe",
        "C:\Program Files (x86)\nodejs\node.exe",
        (Join-Path $env:LOCALAPPDATA "Programs\node\node.exe"),
        (Join-Path $env:USERPROFILE ".cache\codex-runtimes\codex-primary-runtime\dependencies\node\bin\node.exe"),
        (Join-Path $env:USERPROFILE ".cache\codex-runtimes\codex-primary-runtime\bin\node.exe"),
        (Join-Path $env:ProgramW6432 "nodejs\node.exe"),
        (Join-Path $BaseDir "node\node.exe")
    )
    foreach ($c in $candidates) {
        if (Test-MonitorNode $c) {
            $script:CachedNodeExe = $c
            return $c
        }
    }

    $codexAppDir = Join-Path $env:LOCALAPPDATA "OpenAI\Codex\runtimes"
    if (Test-Path -LiteralPath $codexAppDir) {
        try {
            $subdirs = [System.IO.Directory]::GetDirectories($codexAppDir)
            foreach ($sd in $subdirs) {
                $cand = Join-Path $sd "bin\node.exe"
                if (Test-MonitorNode $cand) {
                    $script:CachedNodeExe = $cand
                    return $cand
                }
                foreach ($ssd in [System.IO.Directory]::GetDirectories($sd)) {
                    $cand2 = Join-Path $ssd "bin\node.exe"
                    if (Test-MonitorNode $cand2) {
                        $script:CachedNodeExe = $cand2
                        return $cand2
                    }
                }
            }
        } catch {}
    }

    # P2-PERF-1: Fast, non-recursive sibling runtime directory check (prevents UI thread lock)
    $cacheDir = Join-Path $env:USERPROFILE ".cache\codex-runtimes"
    if (Test-Path -LiteralPath $cacheDir) {
        try {
            $subdirs = [System.IO.Directory]::GetDirectories($cacheDir)
            foreach ($sd in $subdirs) {
                $cand = Join-Path $sd "dependencies\node\bin\node.exe"
                if (Test-MonitorNode $cand) {
                    $script:CachedNodeExe = $cand
                    return $cand
                }
                $cand2 = Join-Path $sd "bin\node.exe"
                if (Test-MonitorNode $cand2) {
                    $script:CachedNodeExe = $cand2
                    return $cand2
                }
            }
        } catch {}
    }

    # Diagnostic throttled logging for missing Node runtime
    Log-Throttled "NodeMissing" "未找到 Node.js 可执行文件。已检查 PATH、常见安装路径与 Codex 依赖运行时。工作状态监控已停用。" 60
    return $null
}

function Start-AgentMonitor {
    if ($script:MonitorProc -and -not $script:MonitorProc.HasExited) { return }
    $elapsed = $script:appUptime.ElapsedMilliseconds
    if ($elapsed -lt $script:nextMonitorMs) { return }
    $script:nextMonitorMs = $elapsed + [Math]::Min(30000.0,1000.0 * [Math]::Pow(2,[Math]::Min(5,[int]$script:monitorFailures)))
    $script:monitorFailures = [int]$script:monitorFailures + 1
    $nodeExe = Find-NodeExe
    if (-not $nodeExe -or -not (Test-Path -LiteralPath $MonitorScript)) { return }
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $nodeExe
        $stallSec = if ($null -ne $Config.StallDetectSeconds) { [int]$Config.StallDetectSeconds } else { 45 }
        if ($stallSec -lt 0) { $stallSec = 45 }
        $script:monitorGeneration = [Guid]::NewGuid().ToString('N')
        $script:statusSequence = 0
        $psi.Arguments = "`"$MonitorScript`" --generation $script:monitorGeneration --parent-pid $PID --stall-seconds $stallSec"
        $psi.WorkingDirectory = $BaseDir
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardOutput = $false
        $psi.RedirectStandardError = $false
        $script:MonitorProc = [System.Diagnostics.Process]::Start($psi)
        $script:monitorStartedMs = $elapsed
        $script:monitorStartTime = [DateTime]::UtcNow
    } catch {
        Log-Throttled "MonitorStart" "Failed to start agent-monitor daemon: $($_.Exception.Message)" 30
    }
}

# --- BEGIN TASK COMPLETE TRACKER STATE MACHINE ---
$script:startupCutoffMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
$script:activeWorkCohort = @{}
$script:cohortTerminalSeq = 0L
$script:cohortPollSeq = 0L
$script:consumedCompletionIds = New-Object System.Collections.Generic.List[string]
$script:consumedCompletionIdSet = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
$script:pendingTaskCompleteDueUtc = $null
$script:pendingCompletionEventIds = @()
$script:pendingCohortBatchKey = ""

function Test-IsCompletionConsumed([string]$eventId) {
    if ([string]::IsNullOrWhiteSpace($eventId)) { return $false }
    return $script:consumedCompletionIdSet.Contains($eventId)
}

function Register-ConsumedCompletionId([string]$eventId) {
    if ([string]::IsNullOrWhiteSpace($eventId)) { return }
    if ($script:consumedCompletionIdSet.Add($eventId)) {
        [void]$script:consumedCompletionIds.Add($eventId)
        while ($script:consumedCompletionIds.Count -gt 128) {
            $evict = $script:consumedCompletionIds[0]
            $script:consumedCompletionIds.RemoveAt(0)
            [void]$script:consumedCompletionIdSet.Remove($evict)
        }
    }
}

function Consume-CancelledCohortCandidates([string]$reason = '') {
    # AC-01: consume all pending / active-cohort completed candidates being discarded so replaying an old snapshot never re-arms
    foreach ($cid in @($script:pendingCompletionEventIds)) {
        if ($cid) { Register-ConsumedCompletionId ([string]$cid) }
    }
    foreach ($entry in @($script:activeWorkCohort.Values)) {
        if ($entry -and $entry.Status -eq 'completed' -and $entry.CompletionEventId) {
            Register-ConsumedCompletionId ([string]$entry.CompletionEventId)
        }
    }
}

function Reset-TaskCompletionTracker([string]$reason = 'Reset') {
    if ($reason -and $reason -notin @('Settled', 'TestInit', 'ProbeReset')) {
        Consume-CancelledCohortCandidates $reason
    }
    $script:activeWorkCohort.Clear()
    $script:pendingTaskCompleteDueUtc = $null
    $script:pendingCompletionEventIds = @()
    $script:pendingCohortBatchKey = ""
}

function Test-IsValidTaskCompletionCandidate($comp) {
    if ($null -eq $comp) { return $false }
    if ([string]$comp.outcome -ne 'completed') { return $false }
    $srcLow = if ($comp.source) { ([string]$comp.source).Trim().ToLowerInvariant() } else { "" }
    if ($srcLow -match 'antigravity|agy') {
        if (-not [bool]$Config.AntigravityTranscriptCompleteEnabled) { return $false }
    } elseif ($srcLow -match 'codex') {
        if ($Config.CodexTaskCompleteEnabled -eq $false) { return $false }
    } elseif ($srcLow -match 'dsh|deepseek') {
        if ($Config.DshTaskCompleteEnabled -eq $false) { return $false }
    } elseif ($srcLow -match 'claude') {
        if ($Config.ClaudeTaskCompleteEnabled -eq $false) { return $false }
    }
    if ([bool]$comp.strictTurnEnd) { return $true }
    if ([bool]$Config.AntigravityTranscriptCompleteEnabled -and [bool]$comp.eligibleForAntigravityFinalReply) {
        return $true
    }
    return $false
}

function Get-CompletionSettleDelaySeconds($completedEntries) {
    foreach ($entry in $completedEntries) {
        if ($entry -and [bool]$entry.EligibleAg) { return 3.5 }
    }
    return 2.0
}

function Get-NormalizedSessionSnapshots($stObj) {
    $list = New-Object System.Collections.ArrayList
    if (-not $stObj) { return ,@() }
    if ($stObj.sessionSnapshots -and @($stObj.sessionSnapshots).Count -gt 0) {
        foreach ($s in $stObj.sessionSnapshots) {
            if ($s -and $s.state) { [void]$list.Add($s) }
        }
        return ,$list.ToArray()
    }
    if ($stObj.agents) {
        foreach ($propName in @("antigravity", "dsh", "codex", "claude")) {
            $sub = $stObj.agents.$propName
            if (-not $sub) { continue }
            if ($sub.sessions -and @($sub.sessions).Count -gt 0) {
                foreach ($ss in $sub.sessions) {
                    if ($ss -and $ss.state) { [void]$list.Add($ss) }
                }
            } elseif ($sub.state) {
                [void]$list.Add($sub)
            }
        }
        if ($list.Count -gt 0) { return ,$list.ToArray() }
    }
    if ($stObj.state -and [string]$stObj.state -ne "idle") {
        [void]$list.Add($stObj)
    }
    return ,$list.ToArray()
}

function Test-AreTurnIdsMismatched([string]$activeTurnId, [string]$compTurnId) {
    if ([string]::IsNullOrWhiteSpace($activeTurnId) -or $activeTurnId -eq 'unknown') { return $false }
    if ([string]::IsNullOrWhiteSpace($compTurnId) -or $compTurnId -eq 'unknown') { return $false }
    $aExp = $activeTurnId.StartsWith('id:')
    $cExp = $compTurnId.StartsWith('id:')
    if ($aExp -eq $cExp) {
        return ($activeTurnId -cne $compTurnId)
    }
    return $false
}

function Test-IsStaleOrMismatchedTurnCandidate($oldEntry, [string]$compTurnId, [long]$compTurnStart, [long]$compEventAt, [long]$effCompAt) {
    # Reject internal timeline inversion on the candidate itself (event before its own turn start)
    if ($compTurnStart -gt 0 -and $compEventAt -gt 0 -and $compEventAt -lt $compTurnStart) {
        return $true
    }
    if (-not $oldEntry) { return $false }

    $wasObservedActive = ($oldEntry.Status -eq 'active') -or ([bool]$oldEntry.SeenActive)
    if (-not $wasObservedActive) { return $false }

    $refActiveAt = if ($oldEntry.LastActiveSnapAtMs -and [long]$oldEntry.LastActiveSnapAtMs -gt 0) { [long]$oldEntry.LastActiveSnapAtMs } else { 0L }
    $refTurnStart = if ($oldEntry.ActiveTurnStartedAtMs -and [long]$oldEntry.ActiveTurnStartedAtMs -gt 0) { [long]$oldEntry.ActiveTurnStartedAtMs } else { 0L }

    # Delayed/replayed older turn always starts before observed active turn; reject even if appended later
    if ($refTurnStart -gt 0 -and $compTurnStart -gt 0 -and $compTurnStart -lt $refTurnStart) {
        return $true
    }
    if ($refTurnStart -gt 0 -and $effCompAt -gt 0 -and $effCompAt -lt $refTurnStart) {
        return $true
    }
    if (-not ($compTurnId -and $compTurnId -eq $oldEntry.ActiveTurnId -and $refTurnStart -gt 0) -and $refActiveAt -gt 0 -and $effCompAt -gt 0 -and $effCompAt -lt $refActiveAt) {
        return $true
    }

    # Different turnId: allow only if candidate proves via turnStartedAtMs that it started strictly after the prior turn (rapid A->B between polls)
    if (Test-AreTurnIdsMismatched ([string]$oldEntry.ActiveTurnId) $compTurnId) {
        $isNewerRapidTurn = (
            ($refTurnStart -gt 0 -and $compTurnStart -gt $refTurnStart) -or
            ($refTurnStart -le 0 -and $refActiveAt -gt 0 -and $compTurnStart -gt $refActiveAt)
        )
        if (-not $isNewerRapidTurn) {
            return $true
        }
    }
    return $false
}

function Test-IsTerminalEntryMoreRecent([long]$candAtMs, [long]$candPollSeq, [long]$refAtMs, [long]$refPollSeq, [switch]$FavorCandidateOnTie) {
    if ($candAtMs -gt $refAtMs) { return $true }
    if ($candAtMs -lt $refAtMs) { return $false }
    if ($candPollSeq -gt $refPollSeq) { return $true }
    if ($candPollSeq -lt $refPollSeq) { return $false }
    return [bool]$FavorCandidateOnTie
}

function Update-TaskCompletionTracker($stObj, [long]$nowMs, [DateTime]$utcNow) {
    if (-not $stObj) { return }
    $pauseUntil = if ($null -ne $Config.PauseMonitorUntil) { [long]$Config.PauseMonitorUntil } else { 0 }
    if ($pauseUntil -gt $nowMs) {
        Reset-TaskCompletionTracker "Paused"
        return
    }

    $script:cohortPollSeq++
    $pollSeq = [long]$script:cohortPollSeq

    $snapshots = Get-NormalizedSessionSnapshots $stObj
    if (-not $snapshots -or $snapshots.Count -eq 0 -or [string]$stObj.state -eq "idle") {
        if ($snapshots.Count -eq 0) {
            $hadVanished = $false
            foreach ($k in @($script:activeWorkCohort.Keys)) {
                $entry = $script:activeWorkCohort[$k]
                if ($entry.Status -eq 'active') {
                    $entry.Status = 'vanished'
                    $script:cohortTerminalSeq++
                    $entry.TerminalSeq = $script:cohortTerminalSeq
                    $entry.TerminalPollSeq = $pollSeq
                    $entry.CompletionEventAtMs = $nowMs
                    $hadVanished = $true
                }
            }
            if ($hadVanished) {
                Reset-TaskCompletionTracker "VanishedToIdle"
                return
            }
            # Preserve an already-armed legitimate completion countdown across normal 8s TERMINAL_HOLD_MS expiry
            if ($null -eq $script:pendingTaskCompleteDueUtc) {
                $script:activeWorkCohort.Clear()
            }
            return
        }
    }

    $activeStateSet = @('working', 'thinking', 'waiting', 'approval', 'stalled', 'calling', 'result')
    $seenKeys = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)

    foreach ($snap in $snapshots) {
        if (-not $snap -or -not $snap.state) { continue }
        $sSrc = if ($snap.source) { [string]$snap.source } else { "Agent" }
        $sRaw = if ($snap.rawId) { [string]$snap.rawId } elseif ($snap.sessionId) { [string]$snap.sessionId } else { "default" }
        $key = if ($snap.sessionKey) { [string]$snap.sessionKey } else { "$sSrc|$sRaw" }
        [void]$seenKeys.Add($key)

        $sState = [string]$snap.state
        $comp = $snap.completion
        $compOutcome = if ($comp) { [string]$comp.outcome } else { "" }
        $compEventId = if ($comp) { [string]$comp.eventId } else { "" }
        $compTurnId  = if ($comp -and $comp.turnId) { [string]$comp.turnId } else { "" }
        $compEventAt = if ($comp -and $comp.eventAt) { [long]$comp.eventAt } elseif ($snap.at -and [long]$snap.at -gt 0) { [long]$snap.at } else { 0L }
        $compTurnStart = if ($comp -and $comp.turnStartedAtMs) { [long]$comp.turnStartedAtMs } else { 0L }
        $snapTurnId = if ($snap.turnId) { [string]$snap.turnId } else { "" }
        $snapTurnStart = if ($snap.turnStartedAtMs -and [long]$snap.turnStartedAtMs -gt 0) { [long]$snap.turnStartedAtMs } else { 0L }
        $snapAtMs = if ($snap.at -and [long]$snap.at -gt 0) { [long]$snap.at } else { $nowMs }

        if ($sState -in $activeStateSet) {
            $wasKnown = $script:activeWorkCohort.ContainsKey($key)
            $oldEntry = if ($wasKnown) { $script:activeWorkCohort[$key] } else { $null }
            # AC-01: consume ONLY this session's superseded completed candidate; preserve peer sessions waiting in cohort
            if ($oldEntry -and $oldEntry.Status -eq 'completed' -and $oldEntry.CompletionEventId) {
                Register-ConsumedCompletionId ([string]$oldEntry.CompletionEventId)
            }
            $wasAlreadyActive = ($oldEntry -and $oldEntry.Status -eq 'active')
            $firstAt = if ($wasKnown) { [long]$oldEntry.FirstActiveAtMs } else { $nowMs }
            $prevActiveSnap = if ($wasAlreadyActive -and $oldEntry.LastActiveSnapAtMs) { [long]$oldEntry.LastActiveSnapAtMs } else { 0L }
            $nextActiveSnap = if ($wasAlreadyActive) { [Math]::Max($prevActiveSnap, $snapAtMs) } else { $snapAtMs }
            $prevTurnId = if ($wasAlreadyActive) { [string]$oldEntry.ActiveTurnId } else { "" }
            $nextTurnId = if ($snapTurnId) { $snapTurnId } else { $prevTurnId }
            $prevTurnStart = if ($wasAlreadyActive -and $oldEntry.ActiveTurnStartedAtMs) { [long]$oldEntry.ActiveTurnStartedAtMs } else { 0L }
            $nextTurnStart = if ($snapTurnStart -gt 0) { [Math]::Max($prevTurnStart, $snapTurnStart) } else { $prevTurnStart }

            $script:activeWorkCohort[$key] = [ordered]@{
                SessionKey            = $key
                SeenActive            = $true
                FirstActiveAtMs       = $firstAt
                LastActiveAtMs        = $nowMs
                LastActiveSnapAtMs    = $nextActiveSnap
                ActiveTurnId          = $nextTurnId
                ActiveTurnStartedAtMs = $nextTurnStart
                Status                = 'active'
                LastState             = $sState
                CompletionEventId     = ''
                CompletionEventAtMs   = 0L
                EligibleAg            = $false
                TerminalSeq           = 0L
                TerminalPollSeq       = 0L
            }
            $script:pendingTaskCompleteDueUtc = $null
            $script:pendingCompletionEventIds = @()
            $script:pendingCohortBatchKey = ""
            continue
        }

        if (($sState -eq 'error') -or ($compOutcome -in @('aborted', 'failed'))) {
            if ($compEventId) { Register-ConsumedCompletionId $compEventId }
            $wasKnownActive = $script:activeWorkCohort.ContainsKey($key)
            $oldEntry = if ($wasKnownActive) { $script:activeWorkCohort[$key] } else { $null }
            $effBadAt = if ($compEventAt -gt 0) { $compEventAt } elseif ($snapAtMs -gt 0) { $snapAtMs } else { $nowMs }

            # AC-02: ignore stale/replayed older-turn error/abort while allowing rapid subsequent-turn abort
            if ($oldEntry -and (Test-IsStaleOrMismatchedTurnCandidate $oldEntry $compTurnId $compTurnStart $compEventAt $effBadAt)) {
                continue
            }

            if ($wasKnownActive -or ($effBadAt -gt $script:startupCutoffMs)) {
                if ($oldEntry -and $oldEntry.Status -eq 'completed' -and $oldEntry.CompletionEventId) {
                    Register-ConsumedCompletionId ([string]$oldEntry.CompletionEventId)
                }
                $prevSeen = if ($wasKnownActive) { [bool]$oldEntry.SeenActive } else { $false }
                $firstAt = if ($wasKnownActive) { [long]$oldEntry.FirstActiveAtMs } else { $nowMs }
                $badStatus = if ($compOutcome -eq 'aborted') { 'aborted' } else { 'failed' }
                $sameBad = ($wasKnownActive -and $oldEntry.Status -eq $badStatus -and $oldEntry.CompletionEventId -eq $compEventId)
                if (-not $sameBad) { $script:cohortTerminalSeq++ }
                $seq = if ($sameBad) { [long]$oldEntry.TerminalSeq } else { $script:cohortTerminalSeq }
                $tPoll = if ($sameBad -and $oldEntry.TerminalPollSeq -gt 0) { [long]$oldEntry.TerminalPollSeq } else { $pollSeq }
                $script:activeWorkCohort[$key] = [ordered]@{
                    SessionKey            = $key
                    SeenActive            = $prevSeen
                    FirstActiveAtMs       = $firstAt
                    LastActiveAtMs        = $nowMs
                    LastActiveSnapAtMs    = 0L
                    ActiveTurnId          = ''
                    ActiveTurnStartedAtMs = 0L
                    Status                = $badStatus
                    LastState             = $sState
                    CompletionEventId     = $compEventId
                    CompletionEventAtMs   = $effBadAt
                    EligibleAg            = $false
                    TerminalSeq           = $seq
                    TerminalPollSeq       = $tPoll
                }
                if (-not $sameBad) {
                    $script:pendingTaskCompleteDueUtc = $null
                    $script:pendingCompletionEventIds = @()
                    $script:pendingCohortBatchKey = ""
                }
            }
            continue
        }

        if (Test-IsValidTaskCompletionCandidate $comp) {
            if (-not $comp.eventAt -or $compEventAt -le 0 -or $compEventAt -gt $nowMs + 2000 -or $compTurnStart -gt $nowMs + 2000) { continue }
            $wasKnown = $script:activeWorkCohort.ContainsKey($key)
            $oldEntry = if ($wasKnown) { $script:activeWorkCohort[$key] } else { $null }
            $wasObservedActive = $wasKnown -and ([bool]$oldEntry.SeenActive)
            $effCompAt = if ($compEventAt -gt 0) { $compEventAt } elseif ($snapAtMs -gt 0) { $snapAtMs } else { $nowMs }

            # AC-02: reject stale/replayed older-turn completions while allowing rapid subsequent turns (compTurnStart > prior turnStart)
            if (Test-IsStaleOrMismatchedTurnCandidate $oldEntry $compTurnId $compTurnStart $compEventAt $effCompAt) {
                if ($compEventId) { Register-ConsumedCompletionId $compEventId }
                continue
            }

            $turnStartedPostStartup = ($compTurnStart -gt $script:startupCutoffMs)
            $isPostStartup = ($effCompAt -gt $script:startupCutoffMs)
            $isUnconsumed = (-not (Test-IsCompletionConsumed $compEventId))

            if (($wasObservedActive -or $turnStartedPostStartup) -and $isPostStartup -and $isUnconsumed) {
                $sameComp = ($wasKnown -and $oldEntry.Status -eq 'completed' -and $oldEntry.CompletionEventId -eq $compEventId)
                if ($oldEntry -and $oldEntry.Status -eq 'completed' -and $oldEntry.CompletionEventId -and (-not $sameComp)) {
                    Register-ConsumedCompletionId ([string]$oldEntry.CompletionEventId)
                }
                if (-not $sameComp) { $script:cohortTerminalSeq++ }
                $seq = if ($sameComp) { [long]$oldEntry.TerminalSeq } else { $script:cohortTerminalSeq }
                $tPoll = if ($sameComp -and $oldEntry.TerminalPollSeq -gt 0) { [long]$oldEntry.TerminalPollSeq } else { $pollSeq }
                $firstAt = if ($wasKnown) { [long]$oldEntry.FirstActiveAtMs } else { $nowMs }
                $script:activeWorkCohort[$key] = [ordered]@{
                    SessionKey            = $key
                    SeenActive            = $true
                    FirstActiveAtMs       = $firstAt
                    LastActiveAtMs        = $nowMs
                    LastActiveSnapAtMs    = if ($oldEntry) { [long]$oldEntry.LastActiveSnapAtMs } else { 0L }
                    ActiveTurnId          = if ($compTurnId) { $compTurnId } elseif ($oldEntry) { [string]$oldEntry.ActiveTurnId } else { '' }
                    ActiveTurnStartedAtMs = if ($compTurnStart -gt 0) { $compTurnStart } elseif ($oldEntry) { [long]$oldEntry.ActiveTurnStartedAtMs } else { 0L }
                    Status                = 'completed'
                    LastState             = $sState
                    CompletionEventId     = $compEventId
                    CompletionCandidate   = $comp
                    CompletionEventAtMs   = $effCompAt
                    EligibleAg            = ([bool]$comp.eligibleForAntigravityFinalReply -and -not [bool]$comp.strictTurnEnd)
                    TerminalSeq           = $seq
                    TerminalPollSeq       = $tPoll
                }
            } else {
                if ($compEventId) { Register-ConsumedCompletionId $compEventId }
                if ($wasKnown -and $oldEntry.Status -eq 'active') {
                    $script:cohortTerminalSeq++
                    $oldEntry.Status = 'step_only'
                    $oldEntry.LastState = $sState
                    $oldEntry.CompletionEventAtMs = $effCompAt
                    $oldEntry.TerminalSeq = $script:cohortTerminalSeq
                    $oldEntry.TerminalPollSeq = $pollSeq
                }
            }
            continue
        }

        # Non-strict terminal / step_only state
        if ($script:activeWorkCohort.ContainsKey($key)) {
            $entry = $script:activeWorkCohort[$key]
            if ($entry.Status -ne 'step_only' -and $entry.Status -ne 'completed') {
                $script:cohortTerminalSeq++
                $entry.Status = 'step_only'
                $entry.LastState = $sState
                $entry.CompletionEventAtMs = $snapAtMs
                $entry.TerminalSeq = $script:cohortTerminalSeq
                $entry.TerminalPollSeq = $pollSeq
            }
        }
    }

    foreach ($k in @($script:activeWorkCohort.Keys)) {
        if (-not $seenKeys.Contains($k)) {
            $entry = $script:activeWorkCohort[$k]
            if ($entry.Status -eq 'active') {
                $script:cohortTerminalSeq++
                $entry.Status = 'vanished'
                $entry.CompletionEventAtMs = $nowMs
                $entry.TerminalSeq = $script:cohortTerminalSeq
                $entry.TerminalPollSeq = $pollSeq
                $script:pendingTaskCompleteDueUtc = $null
                $script:pendingCompletionEventIds = @()
                $script:pendingCohortBatchKey = ""
            }
        }
    }

    $activeCountInCohort = 0
    $completedEntries = New-Object System.Collections.ArrayList
    $badEntries = New-Object System.Collections.ArrayList
    foreach ($entry in $script:activeWorkCohort.Values) {
        if ($entry.Status -eq 'active') {
            $activeCountInCohort++
        } elseif ($entry.Status -eq 'completed' -and -not (Test-IsCompletionConsumed $entry.CompletionEventId)) {
            [void]$completedEntries.Add($entry)
        } elseif ($entry.Status -in @('aborted', 'failed', 'vanished')) {
            [void]$badEntries.Add($entry)
        }
    }

    if ($activeCountInCohort -gt 0) {
        $script:pendingTaskCompleteDueUtc = $null
        $script:pendingCompletionEventIds = @()
        $script:pendingCohortBatchKey = ""
        return
    }

    if ($completedEntries.Count -gt 0) {
        # AC-03: Compare actual termination timestamps (and shared poll seq), completely invariant to snapshot enumeration order; ties conservatively resolve to bad stop
        $maxGoodAt = -1L
        $maxGoodPoll = -1L
        foreach ($ce in $completedEntries) {
            $cAt = [long]$ce.CompletionEventAtMs
            $cPoll = [long]$ce.TerminalPollSeq
            if (Test-IsTerminalEntryMoreRecent $cAt $cPoll $maxGoodAt $maxGoodPoll) {
                $maxGoodAt = $cAt
                $maxGoodPoll = $cPoll
            }
        }
        $endedWithBad = $false
        foreach ($be in $badEntries) {
            $bAt = [long]$be.CompletionEventAtMs
            $bPoll = [long]$be.TerminalPollSeq
            if (Test-IsTerminalEntryMoreRecent $bAt $bPoll $maxGoodAt $maxGoodPoll -FavorCandidateOnTie) {
                $endedWithBad = $true
                break
            }
        }
        if ($endedWithBad) {
            Reset-TaskCompletionTracker "CohortEndedWithAbortOrVanish"
            return
        }

        $ids = @($completedEntries | ForEach-Object { [string]$_.CompletionEventId } | Where-Object { $_ } | Sort-Object -Unique)
        $batchKey = ($ids -join ';')
        if ($ids.Count -gt 0 -and ($script:pendingCohortBatchKey -ne $batchKey -or $null -eq $script:pendingTaskCompleteDueUtc)) {
            $delaySec = Get-CompletionSettleDelaySeconds $completedEntries
            $script:pendingTaskCompleteDueUtc = $utcNow.AddSeconds($delaySec)
        if ($script:appUptime) { $script:settleAtMs = $script:appUptime.ElapsedMilliseconds + 1000 * $delaySec }
            $script:pendingCompletionEventIds = $ids
            $script:pendingCohortBatchKey = $batchKey
        }
        return
    }

    if ($badEntries.Count -gt 0) {
        Reset-TaskCompletionTracker "BadStop"
        return
    }

    if ($null -eq $script:pendingTaskCompleteDueUtc) {
        $script:activeWorkCohort.Clear()
    }
}

function Try-SettleTaskCompleteSound([DateTime]$utcNow, [datetime]$localNow) {
    if ($null -eq $script:pendingTaskCompleteDueUtc) { return $false }
    if ($script:appUptime -and $null -ne $script:settleAtMs) {
        if ($script:appUptime.ElapsedMilliseconds -lt $script:settleAtMs) { return $false }
    } elseif ($utcNow -lt $script:pendingTaskCompleteDueUtc) { return $false }

    $nowMs = ([DateTimeOffset]$utcNow).ToUnixTimeMilliseconds()
    $pauseUntil = if ($null -ne $Config.PauseMonitorUntil) { [long]$Config.PauseMonitorUntil } else { 0 }
    if ($pauseUntil -gt $nowMs) {
        Reset-TaskCompletionTracker "PausedAtSettle"
        return $false
    }

    foreach ($entry in $script:activeWorkCohort.Values) {
        if ($entry.Status -eq 'active') {
            $script:pendingTaskCompleteDueUtc = $null
            $script:pendingCompletionEventIds = @()
            $script:pendingCohortBatchKey = ""
            return $false
        }
    }

    $idsToConsume = @($script:pendingCompletionEventIds)
    $hasEnabledCompletion = $false
    foreach ($entry in $script:activeWorkCohort.Values) {
        if ($entry.Status -eq 'completed' -and $entry.CompletionEventId -in $idsToConsume -and (Test-IsValidTaskCompletionCandidate $entry.CompletionCandidate)) {
            $hasEnabledCompletion = $true
            break
        }
    }
    foreach ($cid in $idsToConsume) {
        Register-ConsumedCompletionId ([string]$cid)
    }
    Reset-TaskCompletionTracker "Settled"

    if (-not $hasEnabledCompletion) { return $false }
    if (Test-ShouldMuteTaskCompleteSound $localNow) {
        Write-PetLog "Task completion chime suppressed by mute policy."
        return $false
    }
    return [bool](Play-TaskCompleteSound -LocalNow $localNow)
}

function Invoke-AgentMonitorTickTail([DateTime]$utcNow, [datetime]$localNow) {
    $nowMs = ([DateTimeOffset]$utcNow).ToUnixTimeMilliseconds()
    $stAgeSec = ($nowMs - $script:lastStatusHeartbeatMs) / 1000.0
    $monitorDead = (-not $script:MonitorProc -or $script:MonitorProc.HasExited)
    $monitorJustStarted = (-not $script:agentBusy -and $script:monitorStartTime -and (($utcNow - $script:monitorStartTime).TotalSeconds -lt 15.0))
    $isWaiting = ($script:lastAgentState -eq "waiting" -or $script:lastAgentState -eq "approval")
    $timeoutLimit = if ($isWaiting) { 60.0 } else { 35.0 }

    if ((-not $monitorJustStarted) -and ($monitorDead -or ($script:agentBusy -and ($stAgeSec -gt $timeoutLimit)))) {
        Reset-TaskCompletionTracker "Watchdog"
        if ($script:agentBusy -or $script:soloCompletionUntil) {
            $script:soloCompletionUntil = $null
            Set-WaitingWindowAttention $false
            $script:agentBusy = $false
            $script:lastWorkStatusObj = $null
            $script:LastDetailContentKey = $null
            $script:LastDetailMetaKey = $null
            Close-HoverDetailCard
            $script:lastAgentState = $null
            $script:waitingLastAlert = $null
            $script:lastInteractTime = $utcNow
            Set-PetSprite "idle"
            if (-not (Test-HasProtectedUserBubble)) {
                Set-ActiveBubblePanel $Config.BubbleMode
                Hide-Bubble
            }
        }
    }

    $pauseUntil = if ($null -ne $Config.PauseMonitorUntil) { [long]$Config.PauseMonitorUntil } else { 0 }
    if ($pauseUntil -gt $nowMs) {
        Reset-TaskCompletionTracker "Paused"
        if ($script:soloCompletionUntil -and -not $script:agentBusy) { Hide-Bubble }
    }

    return [bool](Try-SettleTaskCompleteSound $utcNow $localNow)
}
# --- END TASK COMPLETE TRACKER STATE MACHINE ---

function Get-SoloCompletionDeadline($status, [DateTime]$utcNow) {
    if ($status.state -notin @('success', 'done') -or -not $status.source -or
        $status.completion.outcome -in @('aborted', 'failed') -or
        $status.activeCount -gt 0 -or $status.totalActiveSessions -gt 0 -or
        $status.sessionCount -gt 1 -or $script:activeWorkCohort.Count -gt 1) { return }

    $sessions = @((Get-NormalizedSessionSnapshots $status) | Where-Object { $_.state -and $_.state -ne 'idle' })
    if ($sessions.Count -ne 1 -or $sessions[0].state -notin @('success', 'done') -or
        $sessions[0].sessionCount -gt 1) { return }

    $previous = $script:lastWorkStatusObj
    if ($previous -and $previous.state -in @('success', 'done') -and
        $previous.source -eq $status.source -and $previous.rawId -eq $status.rawId -and
        $previous.completion.eventId -eq $status.completion.eventId) {
        return $script:soloCompletionUntil
    }
    # Use the event time when present. A monitor heartbeat must not restart the hold.
    $eventMs = if ($status.completion.eventAt) { $status.completion.eventAt } else { $sessions[0].at }
    $completedAt = $utcNow
    if ($eventMs -gt 0 -and $eventMs -le ([DateTimeOffset]$utcNow).ToUnixTimeMilliseconds()) {
        $completedAt = [DateTimeOffset]::FromUnixTimeMilliseconds([long]$eventMs).UtcDateTime
    }
    return $completedAt.AddSeconds(15)
}

function Apply-AgentStatus($stObj, [DateTime]$UtcNow = [DateTime]::UtcNow) {
    if (-not $stObj) { return }
    $nowMs = ([DateTimeOffset]$UtcNow).ToUnixTimeMilliseconds()
    $pauseUntil = if ($null -ne $Config.PauseMonitorUntil) { [long]$Config.PauseMonitorUntil } else { 0 }
    if ($pauseUntil -gt $nowMs) {
        Reset-TaskCompletionTracker "Paused"
        Set-WaitingWindowAttention $false
        $script:lastWorkStatusObj = $null
        $script:LastDetailContentKey = $null
        $script:LastDetailMetaKey = $null
        Close-HoverDetailCard
        if ($script:agentBusy -or $script:soloCompletionUntil) {
            $script:soloCompletionUntil = $null
            $script:agentBusy = $false
            $script:lastAgentState = $null
            $script:waitingLastAlert = $null
            Set-PetSprite "idle"
            if (-not (Test-HasProtectedUserBubble)) {
                Set-ActiveBubblePanel $Config.BubbleMode
                Hide-Bubble
            }
        }
        return
    }
    $state = [string]$stObj.state
    if (-not $state -or $state -eq "idle") {
        Update-TaskCompletionTracker $stObj $nowMs $UtcNow
        Set-WaitingWindowAttention $false
        if ($script:soloCompletionUntil -gt $UtcNow -and $script:currentBubblePanel -eq 'work' -and
            $script:isBubbleOpen -and -not $script:trayWindowHidden -and -not $script:manualBubbleHidden) {
            if ($script:agentBusy) {
                # The monitor is idle. Keep only the already displayed card and its click target.
                $script:agentBusy = $false
                $script:lastInteractTime = $UtcNow
                $script:bubbleCloseTime = $script:soloCompletionUntil
            }
            return
        }
        $script:lastWorkStatusObj = $null
        $script:LastDetailContentKey = $null
        $script:LastDetailMetaKey = $null
        Close-HoverDetailCard
        if ($script:agentBusy -or $script:soloCompletionUntil) {
            $script:soloCompletionUntil = $null
            $script:agentBusy = $false
            $script:lastInteractTime = $UtcNow
            $script:lastAgentState = $null
            $script:waitingLastAlert = $null
            Set-PetSprite "idle"
            if (-not (Test-HasProtectedUserBubble)) {
                Set-ActiveBubblePanel $Config.BubbleMode
                Hide-Bubble
            }
        }
        return
    }

    # Freshness check (P0 & Issue 9):
    # Waiting states allow up to 300s without heartbeat update. Active states allow up to 35s.
    $atMs = if ($stObj.at) { [double]$stObj.at } else { $nowMs }
    $ageSec = ($nowMs - $atMs) / 1000.0
    $maxAgeSec = if ($state -in @("waiting", "approval", "stalled")) { 300.0 } else { 35.0 }
    if ($ageSec -lt -2 -or $ageSec -gt $maxAgeSec) {
        Reset-TaskCompletionTracker "StaleStatus"
        Set-WaitingWindowAttention $false
        $script:lastWorkStatusObj = $null
        $script:LastDetailContentKey = $null
        $script:LastDetailMetaKey = $null
        Close-HoverDetailCard
        if ($script:agentBusy -or $script:soloCompletionUntil) {
            $script:soloCompletionUntil = $null
            $script:agentBusy = $false
            $script:lastInteractTime = $UtcNow
            $script:lastAgentState = $null
            $script:waitingLastAlert = $null
            Set-PetSprite "idle"
            if (-not (Test-HasProtectedUserBubble)) {
                Set-ActiveBubblePanel $Config.BubbleMode
                Hide-Bubble
            }
        }
        return
    }

    $script:soloCompletionUntil = Get-SoloCompletionDeadline $stObj $UtcNow
    Update-TaskCompletionTracker $stObj $nowMs $UtcNow
    $script:lastWorkStatusObj = $stObj
    if ($script:detailPinned -and -not (Test-TaskDetailAvailable)) {
        Close-HoverDetailCard
    }
    $script:agentBusy = $true
    $script:lastInteractTime = $UtcNow

    # 1. Row 1: Short State Header Text & Character/State Visual Style
    $WorkHeader.Text = Get-WorkShortHeaderText $state
    $prevState = $script:lastAgentState
    $script:lastAgentState = $state

    # 2. Row 2: Active Agent Source Pills (Primary + ×N + Active Secondary Pills)
    $fs = if ($Config.FontScale) { [double]$Config.FontScale } else { 1.0 }
    if ($fs -lt 0.80) { $fs = 0.80 }
    if ($fs -gt 1.40) { $fs = 1.40 }

    $rawSource = if ($stObj.source) { [string]$stObj.source } else { "Antigravity" }
    $primaryStyle = Get-AgentSourceStyle $rawSource
    $agentKey = $primaryStyle.Key

    if ($WorkSource.Text -cne $primaryStyle.Label) { $WorkSource.Text = $primaryStyle.Label }
    $WorkSource.FontSize = [Math]::Round(10.5 * $fs, 1)
    try {
        $pFg = $BrushConv.ConvertFromString($primaryStyle.Foreground)
        $WorkSource.Foreground = $pFg
        $WorkSourceBadge.Background = $BrushConv.ConvertFromString($primaryStyle.Background)
        $WorkSourceBadge.BorderBrush = $BrushConv.ConvertFromString($primaryStyle.BorderBrush)
    } catch {}

    if ($WorkSourceIcon) {
        $iconSz = [Math]::Round(13.0 * $fs, 1)
        $WorkSourceIcon.Width = $iconSz
        $WorkSourceIcon.Height = $iconSz
        if ($script:AgentIcons.ContainsKey($agentKey)) {
            if ($WorkSourceIcon.Source -ne $script:AgentIcons[$agentKey]) { $WorkSourceIcon.Source = $script:AgentIcons[$agentKey] }
            $WorkSourceIcon.Visibility = [System.Windows.Visibility]::Visible
        } else {
            $WorkSourceIcon.Visibility = [System.Windows.Visibility]::Collapsed
        }
    }

    $primarySub = if ($stObj.agents -and $agentKey) { $stObj.agents.$agentKey } else { $null }
    $sessionCount = if ($primarySub -and $primarySub.sessionCount) { [int]$primarySub.sessionCount } elseif ($stObj.sessionCount) { [int]$stObj.sessionCount } else { 0 }
    if ($WorkSourceCount) {
        if ($sessionCount -gt 1) {
            $cntText = "×$sessionCount"
            if ($WorkSourceCount.Text -cne $cntText) { $WorkSourceCount.Text = $cntText }
            $WorkSourceCount.FontSize = [Math]::Round(9.5 * $fs, 1)
            $WorkSourceCount.Foreground = $WorkSource.Foreground
            $WorkSourceCount.Visibility = [System.Windows.Visibility]::Visible
        } else {
            $WorkSourceCount.Visibility = [System.Windows.Visibility]::Collapsed
        }
    }

    $otherActiveStyles = @()
    if ($stObj.agents) {
        $activeWorkStates = @("working", "thinking", "waiting", "approval", "stalled")
        foreach ($k in @("antigravity", "codex", "dsh", "claude")) {
            if ($k -eq $agentKey) { continue }
            $sub = $stObj.agents.$k
            if ($sub -and $sub.state -and ($activeWorkStates -contains [string]$sub.state)) {
                $otherActiveStyles += (Get-AgentSourceStyle $k)
            }
        }
    }
    $script:WorkOtherActiveCount = $otherActiveStyles.Count
    $script:WorkActiveSecondaryStyles = $otherActiveStyles

    # Tooltip on WorkSourceBadge & WorkSourcesPanel showing dynamic Agent overview (update only when changed to prevent ToolTip flicker)
    if ($stObj.agents -and $WorkSourceBadge) {
        $agDesc = if ($stObj.agents.antigravity) { "$($stObj.agents.antigravity.state)" } else { "空闲" }
        $cxDesc = if ($stObj.agents.codex) { "$($stObj.agents.codex.state)" } else { "空闲" }
        $dsDesc = if ($stObj.agents.dsh) { "$($stObj.agents.dsh.state)" } else { "空闲" }
        $clDesc = if ($stObj.agents.claude) { "$($stObj.agents.claude.state)" } else { "空闲" }
        if ($stObj.agents.antigravity -and $stObj.agents.antigravity.sessionCount -gt 1) { $agDesc += " ($($stObj.agents.antigravity.sessionCount) 个会话)" }
        if ($stObj.agents.codex -and $stObj.agents.codex.sessionCount -gt 1) { $cxDesc += " ($($stObj.agents.codex.sessionCount) 个会话)" }
        if ($stObj.agents.dsh -and $stObj.agents.dsh.sessionCount -gt 1) { $dsDesc += " ($($stObj.agents.dsh.sessionCount) 个会话)" }
        if ($stObj.agents.claude -and $stObj.agents.claude.sessionCount -gt 1) { $clDesc += " ($($stObj.agents.claude.sessionCount) 个会话)" }
        $overviewTip = "【Agent 实时看板】`nAntigravity: $agDesc`nCodex: $cxDesc`nDSH: $dsDesc`nClaude Code: $clDesc"
        if ([string]$WorkSourceBadge.ToolTip -cne $overviewTip) { $WorkSourceBadge.ToolTip = $overviewTip }
        if ($WorkSourcesPanel -and ([string]$WorkSourcesPanel.ToolTip -cne $overviewTip)) { $WorkSourcesPanel.ToolTip = $overviewTip }
        foreach ($os in $otherActiveStyles) {
            $secPill = Get-OrCreateWorkSourcePillElement $os $fs
            if ($secPill -and ([string]$secPill.ToolTip -cne $overviewTip)) { $secPill.ToolTip = $overviewTip }
        }
    } elseif ($WorkSourceBadge) {
        if ($null -ne $WorkSourceBadge.ToolTip) { $WorkSourceBadge.ToolTip = $null }
        if ($WorkSourcesPanel -and ($null -ne $WorkSourcesPanel.ToolTip)) { $WorkSourcesPanel.ToolTip = $null }
        if ($script:WorkSecondaryPillPool) {
            foreach ($secPill in $script:WorkSecondaryPillPool.Values) {
                if ($secPill -and ($null -ne $secPill.ToolTip)) { $secPill.ToolTip = $null }
            }
        }
    }
    if ($WorkInlineSourceHost -and ($null -ne $WorkInlineSourceHost.ToolTip)) { $WorkInlineSourceHost.ToolTip = $null }

    # 3. Row 3: State hint / urgent task summary split
    $nextTaskText = Get-WorkBubbleDisplayTask $stObj
    if ($WorkTask.Text -cne $nextTaskText) { $WorkTask.Text = $nextTaskText }

    # P1-2: Do not override user inspection of quota panel unless agent enters waiting/approval state
    $now = $UtcNow
    $isUserInspecting = ($script:userInspectUntil -and $now -lt $script:userInspectUntil)
    $isWaiting = ($state -eq "waiting" -or $state -eq "approval")
    Set-WaitingWindowAttention $isWaiting
    if ($isWaiting) { Stop-UserBubbleInspection; $isUserInspecting = $false }

    if ((-not $script:manualBubbleHidden -and (-not $isUserInspecting)) -or $isWaiting) {
        Set-ActiveBubblePanel "work"
        Show-Bubble 0
    }

    # WO-06 + AG-03: waiting or approval alert (immediate on new state OR new question prompt; dedupe heartbeats; 60s reminder)
    if ($isWaiting) {
        $waitingAlertKey = if ($stObj.questionId) {
            $sessionKey = if ($stObj.source -eq 'Antigravity') { $stObj.rawId -replace '\.db$', '' } else { $stObj.rawId }
            "$($stObj.source)|$state|$sessionKey|$($stObj.questionId)"
        } else {
            $waitRawId  = if ($stObj.rawId) { [string]$stObj.rawId } elseif ($stObj.sessionId) { [string]$stObj.sessionId } else { "" }
            $waitStep   = if ($null -ne $stObj.stepIdx) { [string]$stObj.stepIdx } else { "" }
            $waitPrompt = if ($stObj.taskDetail) { [string]$stObj.taskDetail } elseif ($stObj.task) { [string]$stObj.task } else { "" }
            "$($stObj.source)|$state|$waitRawId|$waitStep|$waitPrompt"
        }
        $alertMs = if ($script:appUptime) { $script:appUptime.ElapsedMilliseconds } else { $nowMs }
        if (-not $script:waitAlerts) { $script:waitAlerts = [Collections.Hashtable]::new([StringComparer]::Ordinal) }
        foreach ($k in @($script:waitAlerts.Keys)) {
            if ($alertMs - $script:waitAlerts[$k] -ge 60000) { $script:waitAlerts.Remove($k) }
        }
        $isNewWaitPrompt = ($prevState -ne $state) -or ($script:lastWaitingAlertKey -cne $waitingAlertKey)
        if ($isNewWaitPrompt) { $script:lastWaitingAlertKey = $waitingAlertKey }
        if (-not $script:waitAlerts.ContainsKey($waitingAlertKey)) {
            $script:waitAlerts[$waitingAlertKey] = $alertMs
            $script:lastWaitingAlertKey = $waitingAlertKey
            $script:waitingLastAlert = $UtcNow
            Set-ActiveBubblePanel "work"
            Show-Bubble 0 -Force
            Trigger-PetBounce
            Play-ApproveSound

        }
    } else {
        $script:waitingLastAlert = $null
        $script:lastWaitingAlertKey = $null
    }
    $script:lastStatusHeartbeatMs = $nowMs

    if ($script:currentBubblePanel -eq "work") {
        [void](Apply-WorkVisualStyle $state (Get-CurrentTheme))
        Update-WorkTaskLineBudget
    }
    if ([bool]$Config.HoverDetailsEnabled -or ($script:DetailWindow -and $script:DetailWindow.IsVisible)) {
        Update-DetailWindowContent $stObj
    }

    # WO-01: Complete pose mapping (success/done -> happy, waiting/approval uses character wait sprite if available else think)
    $charWaitKey = "$([string]$Config.Character)-wait"
    $waitSprite = if ($Config.Character -eq "deepseek" -and $script:ImageCache.ContainsKey($charWaitKey)) { "wait" } else { "think" }
    $spriteState = switch ($state) {
        "thinking" { "think" }
        "waiting"  { $waitSprite }
        "approval" { $waitSprite }
        "stalled"  { "think" }
        "working"  { "work"  }
        "calling"  { "work"  }
        "result"   { "think" }
        "success"  { "happy" }
        "done"     { "happy" }
        "error"    { "think" }
        default    { "work"  }
    }
    Set-PetSprite $spriteState
}

$script:lastStatusMtime = [DateTime]::MinValue
$script:lastQuotaMtime  = [DateTime]::MinValue

function Poll-AgentMonitor {
    # 0. Watchdog: ensure agent-monitor daemon is running
    $hadMonitorProc = ($null -ne $script:MonitorProc)
    if (-not $script:MonitorProc -or $script:MonitorProc.HasExited) {
        if ($hadMonitorProc -and $script:MonitorProc.HasExited) {
            $script:MonitorProc = $null
            Reset-TaskCompletionTracker "MonitorExited"
            if ($script:agentBusy -or $script:soloCompletionUntil) { $script:soloCompletionUntil = $null; Apply-AgentStatus @{state="idle"} }; $script:startupCutoffMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        }
        Start-AgentMonitor
    }

    # 1. Watch runtime-quota.json file modification (atomic parse before updating mtime, Issue 11)
    if ($Config.CodexQuotaEnabled -ne $false -and [IO.File]::Exists($RuntimeQuotaPath)) {
        try {
            $item = Get-Item -LiteralPath $RuntimeQuotaPath -ErrorAction SilentlyContinue
            if ($item -and $item.LastWriteTimeUtc -ne $script:lastQuotaMtime) {
                $raw = Get-Content -LiteralPath $RuntimeQuotaPath -Raw -Encoding UTF8 -ErrorAction Stop
                $q = $raw | ConvertFrom-Json -ErrorAction Stop
                if ($q -and $q.generation -eq $script:monitorGeneration) {
                    $script:lastQuotaMtime = $item.LastWriteTimeUtc
                    Apply-QuotaObject $q -FromDisk
                }
            }
        } catch {
            Log-Throttled "QuotaRead" "Failed to parse runtime-quota.json: $($_.Exception.GetType().Name)"
        }
    }

    # 1.5 Watch runtime-claude-quota.json file modification
    if ($Config.ClaudeQuotaEnabled -ne $false -and $RuntimeClaudeQuotaPath -and (Test-Path -LiteralPath $RuntimeClaudeQuotaPath)) {
        try {
            $item = Get-Item -LiteralPath $RuntimeClaudeQuotaPath -ErrorAction SilentlyContinue
            if ($item -and $item.LastWriteTimeUtc -ne $script:lastClaudeQuotaMtime) {
                $raw = Get-Content -LiteralPath $RuntimeClaudeQuotaPath -Raw -Encoding UTF8 -ErrorAction Stop
                $cq = $raw | ConvertFrom-Json -ErrorAction Stop
                if ($cq -and $cq.generation -eq $script:monitorGeneration) {
                    $script:lastClaudeQuotaMtime = $item.LastWriteTimeUtc
                    Apply-ClaudeQuotaObject $cq
                }
            }
        } catch {
            Log-Throttled "ClaudeQuotaRead" "Failed to parse runtime-claude-quota.json: $($_.Exception.GetType().Name)"
        }
    }
    if ($script:currentBubblePanel -eq "claude" -and $script:isBubbleOpen -and
        $script:lastClaudeQuotaObj.status -eq "rate_limited" -and $ClaudeEmptySub) {
        $retry = Get-ClaudeQuotaRetryText $script:lastClaudeQuotaObj ([DateTime]::UtcNow)
        $ClaudeEmptySub.Text = if ($retry) { "预计$retry" } else { "等待自动重试" }
    }
    if ($script:claudeQuotaRequestTimeout -and ([DateTime]::UtcNow -ge $script:claudeQuotaRequestTimeout)) {
        $script:claudeQuotaRequestTimeout = $null
        Set-RefreshButtonBusy $RefreshClaudeQuotaBtn $false
        if ($ClaudeUpdatedText -and $ClaudeUpdatedText.Text -eq "刷新中...") {
            $ClaudeUpdatedText.Text = if ($script:lastClaudeQuotaObj -and $script:lastClaudeQuotaObj.ok) { Format-ClaudeQuotaUpdatedLabel $script:lastClaudeQuotaObj } else { "" }
        }
    }

    # 3. Watch runtime-balance.json file modification (WO-35 baseline & 15s startup deadline)
    if ($Config.DeepSeekBalanceEnabled -ne $false -and [IO.File]::Exists($RuntimeBalancePath)) {
        try {
            $item = Get-Item -LiteralPath $RuntimeBalancePath -ErrorAction SilentlyContinue
            if ($item -and $item.LastWriteTimeUtc -ne $script:lastBalanceMtime) {
                $raw = Get-Content -LiteralPath $RuntimeBalancePath -Raw -Encoding UTF8 -ErrorAction Stop
                $b = $raw | ConvertFrom-Json -ErrorAction Stop
                if ($b -and $b.generation -eq $script:monitorGeneration) {
                    $script:lastBalanceMtime = $item.LastWriteTimeUtc
                    Receive-BalanceSnapshot $b
                }
            }
        } catch {
            Log-Throttled "BalanceRead" "Failed to parse runtime-balance.json: $($_.Exception.GetType().Name)"
        }
    }
    if ($script:balanceStartupPending -and $script:balanceStartupDeadline -and ([DateTime]::UtcNow -ge $script:balanceStartupDeadline)) {
        $script:balanceStartupPending = $false
        $script:balanceStartupDeadline = $null
        Apply-BalanceObject @{
            type = "balance"
            provider = "unknown"
            providerFamily = "deepseek"
            status = "unavailable"
            balances = @()
            isAvailable = $false
            errorCode = "STARTUP_TIMEOUT"
            errorMessage = "启动后未获取到余额数据"
        }
    }

    # 2. Watch runtime-status.json file modification (atomic parse before updating mtime, Issue 11)
    if (Test-Path -LiteralPath $RuntimeStatusPath) {
        try {
            $item = Get-Item -LiteralPath $RuntimeStatusPath -ErrorAction SilentlyContinue
            if ($item -and $script:monitorGeneration -and ($item.LastWriteTimeUtc -ne $script:lastStatusMtime -or $script:tickCounter % 4 -eq 0 -or -not $script:statusSequence)) {
                $raw = Get-Content -LiteralPath $RuntimeStatusPath -Raw -Encoding UTF8 -ErrorAction Stop
                $st = $raw | ConvertFrom-Json -ErrorAction Stop
                if (($script:MonitorProc -and -not $script:MonitorProc.HasExited) -and $st -and $st.generation -eq $script:monitorGeneration -and $st.seq -gt $script:statusSequence) {
                    $script:statusSequence = $st.seq
                    if ($script:appUptime.ElapsedMilliseconds - $script:monitorStartedMs -gt 30000) { $script:monitorFailures = 0; $script:nextMonitorMs = 0 }
                    $script:lastStatusMtime = $item.LastWriteTimeUtc
                    Apply-AgentStatus $st
                }
            }
        } catch {
            Log-Throttled "StatusRead" "Failed to parse runtime-status.json: $($_.Exception.GetType().Name)"
        }
    }
}

# ============================================================================
# 15. Win32 Window SourceInitialized Hook (Click-Through & No-Activate)
# ============================================================================
function Test-ElementHit([System.Windows.UIElement]$el, [System.Windows.Point]$screenPt) {
    if (-not $el) { return $false }
    try {
        if (-not $el.IsVisible) { return $false }
        $effOpacity = 1.0
        $cur = [System.Windows.DependencyObject]$el
        while ($cur) {
            if ($cur -is [System.Windows.UIElement]) {
                if ($cur.Visibility -ne [System.Windows.Visibility]::Visible) { return $false }
                $effOpacity *= [double]$cur.Opacity
                if ($effOpacity -lt 0.08) { return $false }
            }
            $cur = [System.Windows.Media.VisualTreeHelper]::GetParent($cur)
        }
        if ($el.ActualWidth -le 0 -or $el.ActualHeight -le 0) { return $false }
        $pt = $el.PointFromScreen($screenPt)
        return ($pt.X -ge 0 -and $pt.Y -ge 0 -and $pt.X -le $el.ActualWidth -and $pt.Y -le $el.ActualHeight)
    } catch {
        return $false
    }
}

function Test-PetOpaqueHit([System.Windows.Point]$screenPt) {
    try {
        if ($PetImage.ActualWidth -le 1 -or $PetImage.ActualHeight -le 1) { return $false }
        $pt = $PetImage.PointFromScreen($screenPt)
        if ($pt.X -lt 0 -or $pt.Y -lt 0 -or $pt.X -gt $PetImage.ActualWidth -or $pt.Y -gt $PetImage.ActualHeight) {
            return $false
        }
        $alphaInfo = $script:AlphaCache[$script:CurrentSpriteKey]
        if (-not $alphaInfo) { return $true }
        $u = $pt.X / $PetImage.ActualWidth
        $v = $pt.Y / $PetImage.ActualHeight
        $px = [int][Math]::Min($alphaInfo.Width - 1, [Math]::Max(0, [Math]::Floor($u * $alphaInfo.Width)))
        $py = [int][Math]::Min($alphaInfo.Height - 1, [Math]::Max(0, [Math]::Floor($v * $alphaInfo.Height)))
        $alphaIdx = ($py * $alphaInfo.Stride) + ($px * 4) + 3
        return ($alphaInfo.Bytes[$alphaIdx] -gt 12)
    } catch {
        return $true
    }
}

function Get-StageNcHitTestResult([System.Windows.Point]$screenPt) {
    $bubbleActive = ($Bubble -and $Bubble.Visibility -eq [System.Windows.Visibility]::Visible -and $Bubble.Opacity -ge 0.08)
    if (($bubbleActive -and ((Test-ElementHit $BubbleBorder $screenPt) -or
                             (Test-ElementHit $QuoteCloudPath $screenPt) -or
                             (Test-ElementHit $Tail $screenPt) -or
                             (Test-ElementHit $TailNear $screenPt))) -or
        (Test-PetOpaqueHit $screenPt)) {
        return [AgentPetNative]::HTCLIENT
    }
    return [AgentPetNative]::HTTRANSPARENT
}

$Window.Add_SourceInitialized({
    try {
        $hwnd = (New-Object System.Windows.Interop.WindowInteropHelper($Window)).Handle
        [AgentPetNative]::ApplyToolWindowStyle($hwnd)
        Sync-AgentPetTopmost -Force
        $src = [System.Windows.Interop.HwndSource]::FromHwnd($hwnd)
        if ($src) {
            $src.AddHook({
                param([IntPtr]$hwnd, [int]$msg, [IntPtr]$wParam, [IntPtr]$lParam, [ref]$handled)
                if ($msg -eq [AgentPetNative]::WM_MOUSEACTIVATE) {
                    $handled.Value = $true
                    return [IntPtr][AgentPetNative]::MA_NOACTIVATE
                }
                if ($msg -eq [AgentPetNative]::WM_NCHITTEST) {
                    try {
                        $lp = $lParam.ToInt64()
            $x = (($lp -band 65535) -bxor 32768) - 32768
            $y = ((($lp -shr 16) -band 65535) -bxor 32768) - 32768
                        $screenPt = New-Object System.Windows.Point($x, $y)

                        $handled.Value = $true
                        return [IntPtr](Get-StageNcHitTestResult $screenPt)
                    } catch {}
                }
                return [IntPtr]::Zero
            })
        }
    } catch {}
})

# ============================================================================
# 16. Main Heartbeat Timer (250ms) & Startup Initialization
# ============================================================================
$Timer = New-Object System.Windows.Threading.DispatcherTimer
$Timer.Interval = [TimeSpan]::FromMilliseconds(250)
$script:tickCounter = 0

$Timer.Add_Tick({
    $now = [DateTime]::UtcNow
    if ($script:previousUiTick -and $now -lt $script:previousUiTick) {
        # Keep relative timeouts intact when the wall clock moves backwards.
        $shift = $now - $script:previousUiTick
        if ([long]$Config.PauseMonitorUntil -gt 0) {
            $Config.PauseMonitorUntil = [Math]::Max(0L, [long]$Config.PauseMonitorUntil + [long]$shift.TotalMilliseconds)
        }
        foreach ($key in @('refreshingUntil','balanceRequestTimeout','claudeQuotaRequestTimeout',
            'lastBalanceRefreshRequestTime','lastClaudeQuotaRefreshAt','claudeRetryFeedbackUntil',
            'userInspectUntil','lastInteractTime','bubbleCloseTime')) {
            $value = Get-Variable -Scope Script -Name $key -ValueOnly -ErrorAction SilentlyContinue
            if ($value -is [DateTime] -and $value -lt [DateTime]::MaxValue -and $value.Ticks -gt -$shift.Ticks) {
                Set-Variable -Scope Script -Name $key -Value ($value + $shift)
            }
        }
        if ($script:balanceRequestStartedMs) { $script:balanceRequestStartedMs += [long]$shift.TotalMilliseconds }
        if ($script:lastStatusHeartbeatMs) { $script:lastStatusHeartbeatMs += [long]$shift.TotalMilliseconds }
        $script:startupCutoffMs += [long]$shift.TotalMilliseconds
        foreach ($entry in $script:activeWorkCohort.Values) {
            foreach ($field in @('LastActiveSnapAtMs','ActiveTurnStartedAtMs','FirstActiveAtMs')) {
                if ($entry[$field]) { $entry[$field] += [long]$shift.TotalMilliseconds }
            }
        }
    }
    $script:previousUiTick = $now
    $script:tickCounter++
    if ($script:configRetryAt -and $now -ge $script:configRetryAt) { Save-PendingSliderConfig }

    # 0.0 Check graceful stop flag from stop-agent.ps1 (with freshness & startup timestamp guard)
    $stopFlag = Join-Path (Join-Path $BaseDir "runtime") "stop.flag"
    if (Test-Path -LiteralPath $stopFlag) {
        $validStop = $false
        try {
            $rawTs = [IO.File]::ReadAllText($stopFlag).Trim()
            $flagMs = 0L
            if (-not [long]::TryParse($rawTs, [ref]$flagMs)) {
                $flagMs = ([DateTimeOffset][IO.File]::GetLastWriteTimeUtc($stopFlag)).ToUnixTimeMilliseconds()
            }
            # Elapsed time survives wall-clock changes without altering the PID start timestamp.
            $ageMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() - $flagMs
            $validStop = $ageMs -ge -2000 -and $ageMs -le 60000 -and $ageMs -le $script:appUptime.ElapsedMilliseconds
        } catch {}
        Remove-Item -LiteralPath $stopFlag -Force -ErrorAction SilentlyContinue
        if ($validStop) {
            Write-PetLog "Received graceful stop signal (stop.flag). Closing window..."
            Request-AgentPetExit
            return
        } else {
            Write-PetLog "Ignored stop.flag outside the valid time window."
        }
    }

    # 0. Check wake flag from duplicate launch (recover bounds + bring to front + bounce)
    $wakeFlag = Join-Path $BaseDir "wake.flag"
    if (($script:wakeEvent -and $script:wakeEvent.WaitOne(0)) -or (Test-Path -LiteralPath $wakeFlag)) {
        try { Remove-Item -LiteralPath $wakeFlag -Force -ErrorAction SilentlyContinue } catch {}
        Write-PetLog "Received wake signal from second launch. Restoring visibility and position."
        # Unified character visible boundary constraint (allowing legal negative Top at screen top edge)
        Clamp-CharacterWindowPosition
        $Config.Left = [Math]::Round($Window.Left)
        $Config.Top  = [Math]::Round($Window.Top)
        Save-Config

        $Window.Opacity = 1.0
        $Window.Visibility = [System.Windows.Visibility]::Visible
        Set-AgentPetWindowVisible $true
        Sync-AgentPetTopmost -Force
        Trigger-PetBounce
        Play-ReleaseSound
        $script:happyUntil = [DateTime]::UtcNow.AddSeconds(2.0)
        Set-PetSprite "happy"
        Set-QuoteDisplayText (Get-CharacterWakeQuote $Config.Character) -Animate
        Set-ActiveBubblePanel "quote"
        Show-Bubble 4.0
    }

    if (($script:tickCounter % 4) -eq 0 -and (-not $script:trayWindowHidden) -and ([bool]$Config.Topmost -or [bool]$script:waitingAttentionActive)) {
        $menuOpen = (($Window.ContextMenu -and $Window.ContextMenu.IsOpen) -or ($script:TrayMenu -and $script:TrayMenu.Visible))
        if (-not $menuOpen) {
            Sync-AgentPetTopmost
        }
    }

    # Renew inspection before status updates can choose the work panel.
    Update-UserBubbleInspection $now ([bool]$Bubble.IsMouseOver)
    Update-TemporaryQuoteInspection $now ([bool]$Bubble.IsMouseOver)

    # 0.5 Safety revert for balance refresh notice (AP05: report timeout honestly, never "已是最新")
    if (Get-Command Update-BalanceRefreshTimeout -ErrorAction SilentlyContinue) {
        Update-BalanceRefreshTimeout $now
    } elseif ($script:balanceRequestTimeout -and $now -gt $script:balanceRequestTimeout) {
        $script:balanceRequestTimeout = $null
        if ($DeepSeekStatusNotice) {
            $DeepSeekStatusNotice.Text = "刷新超时，点击 ↻ 重试"
            $DeepSeekStatusNotice.ToolTip = "本次刷新 15 秒内未获得结果"
        }
    }

    # 1. Poll agent-monitor.mjs stdout & runtime-status.json
    Poll-AgentMonitor
    if ($script:workFocusFeedbackUntil -or $script:claudeRetryFeedbackUntil) {
        Update-BubbleActionFeedback $now
    }
    Update-TrayTooltip

    # 1.5 Watchdog fallback, PauseMonitorUntil check, and delayed task-completion chime settlement
    [void](Invoke-AgentMonitorTickTail $now ([datetime]::Now))

    # 2. Keep bubble open while user is hovering over it (never shorten an active hold deadline)
    if ($script:isBubbleOpen -and (-not $script:agentBusy) -and (-not $script:userInspectPanel) -and (-not $script:quoteInspectActive)) {
        if ($Bubble.IsMouseOver) {
            $hoverCloseAt = $now.AddSeconds(2.8)
            if ($script:bubbleCloseTime -lt $hoverCloseAt) {
                $script:bubbleCloseTime = $hoverCloseAt
            }
        } elseif ($now -ge $script:bubbleCloseTime) {
            Hide-Bubble
        }
    }

    # 3. Manage idle / happy / sleep state transitions & auto-quotes when not busy
    if (-not $script:agentBusy) {
        if ($Config.Pose -and $Config.Pose -ne "auto") {
            if ($now -lt $script:happyUntil) {
                if ($script:CurrentState -ne "happy") { Set-PetSprite "happy" }
            } else {
                if ($script:CurrentState -ne $Config.Pose) { Set-PetSprite $Config.Pose }
            }
        } else {
            if ($now -lt $script:happyUntil) {
                if ($script:CurrentState -ne "happy") { Set-PetSprite "happy" }
            } else {
                $idleSec = ($now - $script:lastInteractTime).TotalSeconds
                if ($idleSec -ge [double]$Config.SleepSeconds) {
                    if ($script:CurrentState -ne "sleep") { Set-PetSprite "sleep" }
                } else {
                    if ($script:CurrentState -ne "idle") { Set-PetSprite "idle" }
                }
            }
        }

        # Auto-Quotes (定时碎碎念)
        $aqMin = [int]$Config.AutoQuoteMinutes
        if ($aqMin -gt 0 -and (-not $script:isBubbleOpen) -and (-not $script:manualBubbleHidden)) {
            if (($now - $script:lastAutoQuoteTime).TotalMinutes -ge $aqMin) {
                $script:lastAutoQuoteTime = $now
                Set-QuoteDisplayText (Get-RandomCharacterQuote $Config.Character) -Animate
                Set-ActiveBubblePanel "quote"
                Show-Bubble 5.2
            }
        }
    }

    # 4. Refresh quota reset countdown labels every ~15 seconds (respecting refresh window P2-2)
    if (($script:tickCounter % 60) -eq 0 -and $script:lastClaudeQuotaObj.ok -and -not $script:claudeQuotaRequestTimeout) { Apply-ClaudeQuotaObject $script:lastClaudeQuotaObj }
    if (($script:tickCounter % 60) -eq 0 -and $script:lastQuotaObject -and $script:refreshingUntil -eq [DateTime]::MinValue) {
        Apply-QuotaObject $script:lastQuotaObject
    }
    Update-QuotaRefreshTimeout $now

    # P1-2: If agent is busy and user temporary view expired, restore work panel unless manually hidden
    if ($script:agentBusy -and (-not $script:manualBubbleHidden) -and $script:userInspectUntil -gt [DateTime]::MinValue -and $now -ge $script:userInspectUntil) {
        $script:userInspectUntil = [DateTime]::MinValue
        $script:quoteInspectActive = $false
        $script:userInspectHovering = $false
        if ($WorkStatusPanel.Visibility -ne [System.Windows.Visibility]::Visible) {
            Set-ActiveBubblePanel "work"
            Show-Bubble 0
        }
    }
})

# Initial Window Setup
$savedLeft = $Config.Left; $savedTop = $Config.Top
Update-Scale
$Config.Left = $savedLeft; $Config.Top = $savedTop
Update-BubbleScale
Update-FontScale
Update-Theme
$initPose = if ($Config.Pose -and $Config.Pose -ne "auto") { [string]$Config.Pose } else { "idle" }
Set-PetSprite $initPose
Read-InitialQuotaSnapshot
Read-InitialBalanceSnapshot
Build-ContextMenu
Initialize-TrayIcon

$Window.Topmost = [bool]$Config.Topmost
$hasSavedPos = ($null -ne $Config.Left -and $null -ne $Config.Top -and ($Config.Left -ne -1 -or $Config.Top -ne -1))
if ($hasSavedPos) {
    $Window.Left = [double]$Config.Left
    $Window.Top  = [double]$Config.Top
    Clamp-CharacterWindowPosition
} else {
    $bounds = Get-CurrentScreenBounds 0 0
    $Window.Left = $bounds.Right - $Window.Width - 28
    $Window.Top  = $bounds.Bottom - $Window.Height - 16
    Clamp-CharacterWindowPosition
}

$Window.Add_Loaded({
    Write-PetLog "Window Loaded event triggered successfully."
    Update-Facing
    Sync-AgentPetTopmost -Force
    Start-AgentMonitor
    $Timer.Start()
    if ($script:NotifyIcon -and $script:NotifyIcon.Visible -and [bool]$Config.StartHidden) {
        Set-AgentPetWindowVisible $false
        Update-TrayTooltip -Force
        return
    }
    # Pop open a friendly greeting bubble on launch for 5.5 seconds
    Set-QuoteDisplayText (Get-RandomCharacterQuote $Config.Character) -Animate
    Set-ActiveBubblePanel "quote"
    Show-Bubble 5.5
})

$Window.Add_ContentRendered({
    if ($script:NotifyIcon -and $script:NotifyIcon.Visible -and [bool]$Config.StartHidden) {
        Set-AgentPetWindowVisible $false
        Update-TrayTooltip -Force
    }
})

$Window.Add_Closed({
    Save-PendingSliderConfig
    try { $Timer.Stop() } catch {}
    try { Close-HoverDetailCard -Dispose } catch {}
    try {
        if ($script:NotifyIcon) {
            $script:NotifyIcon.Visible = $false
            $script:NotifyIcon.Dispose()
            $script:NotifyIcon = $null
        }
        if ($script:TrayIconAsset) { try { $script:TrayIconAsset.Dispose() } catch {}; $script:TrayIconAsset = $null }
        if ($script:TrayIconBitmap) { try { $script:TrayIconBitmap.Dispose() } catch {}; $script:TrayIconBitmap = $null }
        if ($script:TrayIconHandle -ne [IntPtr]::Zero) { try { [AgentPetNative]::DestroyIcon($script:TrayIconHandle) } catch {}; $script:TrayIconHandle = [IntPtr]::Zero }
    } catch {}
    # P0-1: Wait and confirm monitor termination before cleaning PID files
    if ($script:MonitorProc -and (-not $script:MonitorProc.HasExited)) {
        try {
            Start-Process -FilePath "taskkill.exe" -ArgumentList "/F", "/T", "/PID", "$($script:MonitorProc.Id)" -WindowStyle Hidden -ErrorAction SilentlyContinue
            [void]$script:MonitorProc.WaitForExit(1500)
            if (-not $script:MonitorProc.HasExited) {
                try { $script:MonitorProc.Kill() } catch {}
                [void]$script:MonitorProc.WaitForExit(500)
            }
        } catch {
            try { $script:MonitorProc.Kill() } catch {}
        }
    }
    # Clean up temporary flag files & verified PID files (P0-1)
    foreach ($flag in @($RefreshFlagPath, $RefreshBalanceFlagPath, $RefreshClaudeQuotaFlagPath)) {
        try { [IO.File]::Delete($flag) }
        catch { Write-PetLog "Could not remove $([IO.Path]::GetFileName($flag)): $($_.Exception.Message)" }
    }
    try {
        # Forced termination skips Node's exit callback. Only remove the child we started.
        if ($script:MonitorProc -and $script:MonitorProc.HasExited -and [IO.File]::Exists($script:MonPidPath)) {
            $raw = [IO.File]::ReadAllText($script:MonPidPath).Trim()
            $ownsMarker = $raw -eq [string]$script:MonitorProc.Id
            if ($raw.StartsWith('{')) {
                $record = $raw | ConvertFrom-Json -ErrorAction Stop; $owner = $record.pid
                $ownsMarker = ($owner -is [int] -or $owner -is [long]) -and $owner -eq $script:MonitorProc.Id
                if ($record.generation -and $record.generation -ne $script:monitorGeneration) { $ownsMarker = $false }
            }
            if ($ownsMarker) { [IO.File]::Delete($script:MonPidPath) }
        }
    } catch {}
    try {
        if (Test-Path -LiteralPath $script:AppPidPath) {
            Remove-Item $script:AppPidPath -Force -ErrorAction SilentlyContinue
        }
    } catch {}
    if ($script:wakeEvent) { $script:wakeEvent.Dispose() }
    foreach ($handle in $script:InstanceMutexes) { $handle.Dispose() }
    Write-PetLog "Window Closed event completed."
})

Write-PetLog "Calling Window.ShowDialog()..."
try {
    [void]$Window.ShowDialog()
    Write-PetLog "Window.ShowDialog() returned normally."
} catch {
    Write-PetLog "FATAL in ShowDialog(): $($_.Exception.ToString())"
    [System.Windows.Forms.MessageBox]::Show("桌宠运行遇到错误：`n$($_.Exception.Message)", "AgentPet 运行错误", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Error)
}
Write-PetLog "=== AgentPet Process Exiting (PID $PID) ==="

