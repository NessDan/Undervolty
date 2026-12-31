using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;

namespace Undervolty.App
{
    internal static class NativeMethods
    {
        internal const int DWMWA_USE_IMMERSIVE_DARK_MODE_BEFORE_20H1 = 19;
        internal const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
        internal const int DWMWA_WINDOW_CORNER_PREFERENCE = 33;
        internal const int DWMWCP_ROUND = 2;

        internal const int SW_RESTORE = 9;
        internal const int SW_SHOW = 5;
        internal const uint GR_GDIOBJECTS = 0;
        internal const int ATTACH_PARENT_PROCESS = -1;
        internal const uint MOVEFILE_REPLACE_EXISTING = 0x00000001;
        internal const uint MOVEFILE_WRITE_THROUGH = 0x00000008;
        internal const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
        internal const uint STILL_ACTIVE = 259;
        internal const uint RDW_INVALIDATE = 0x0001;
        internal const uint RDW_ERASE = 0x0004;
        internal const uint RDW_ALLCHILDREN = 0x0080;
        internal const uint RDW_UPDATENOW = 0x0100;
        internal const uint RDW_FRAME = 0x0400;

        [DllImport("user32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool DestroyIcon(IntPtr hIcon);

        [DllImport("user32.dll")]
        internal static extern uint GetGuiResources(IntPtr hProcess, uint uiFlags);

        [DllImport("user32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool SetForegroundWindow(IntPtr hWnd);

        [DllImport("user32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        [DllImport("user32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool IsIconic(IntPtr hWnd);

        [DllImport("user32.dll")]
        internal static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        internal static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

        [DllImport("ntdll.dll")]
        internal static extern int NtQuerySystemInformation(int SystemInformationClass, IntPtr SystemInformation, int SystemInformationLength, out int ReturnLength);

        [DllImport("user32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool RedrawWindow(IntPtr hWnd, IntPtr lprcUpdate, IntPtr hrgnUpdate, uint flags);

        internal static void ForceRedrawTree(IntPtr hWnd, bool updateNow)
        {
            if (hWnd == IntPtr.Zero) return;
            uint flags = RDW_INVALIDATE | RDW_ERASE | RDW_ALLCHILDREN;
            if (updateNow) flags |= RDW_UPDATENOW;
            try
            {
                RedrawWindow(hWnd, IntPtr.Zero, IntPtr.Zero, flags);
            }
            catch
            {
            }
        }

        [DllImport("user32.dll")]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool SetProcessDPIAware();

        [DllImport("user32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool SetProcessDpiAwarenessContext(IntPtr dpiContext);

        [DllImport("dwmapi.dll")]
        internal static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool AttachConsole(int dwProcessId);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool SetProcessWorkingSetSize(IntPtr hProcess, IntPtr dwMinimumWorkingSetSize, IntPtr dwMaximumWorkingSetSize);

        [DllImport("kernel32.dll")]
        internal static extern ulong GetTickCount64();

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool MoveFileExW(string lpExistingFileName, string lpNewFileName, uint dwFlags);

        [DllImport("kernel32.dll", SetLastError = true)]
        internal static extern IntPtr OpenProcess(uint dwDesiredAccess, [MarshalAs(UnmanagedType.Bool)] bool bInheritHandle, int dwProcessId);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool CloseHandle(IntPtr hObject);

        [DllImport("kernel32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool GetExitCodeProcess(IntPtr hProcess, out uint lpExitCode);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        internal static extern bool QueryFullProcessImageNameW(IntPtr hProcess, uint dwFlags, StringBuilder lpExeName, ref uint lpdwSize);

        /// <summary>
        /// Checks whether a PID is still running and belongs to Undervolty.exe using
        /// PROCESS_QUERY_LIMITED_INFORMATION so non-elevated UI instances can reliably inspect
        /// UAC-elevated worker processes without hitting Win32Exception (Access Denied).
        /// </summary>
        internal static bool IsUndervoltyProcessAlive(int pid)
        {
            if (pid <= 0) return false;
            IntPtr hProc = IntPtr.Zero;
            try
            {
                hProc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
                if (hProc == IntPtr.Zero) return false;

                uint exitCode;
                if (!GetExitCodeProcess(hProc, out exitCode) || exitCode != STILL_ACTIVE)
                {
                    return false;
                }

                StringBuilder sb = new StringBuilder(1024);
                uint size = (uint)sb.Capacity;
                if (!QueryFullProcessImageNameW(hProc, 0u, sb, ref size) || size == 0u)
                {
                    return false;
                }

                string leaf = Path.GetFileNameWithoutExtension(sb.ToString());
                return string.Equals(leaf, "Undervolty", StringComparison.OrdinalIgnoreCase);
            }
            catch
            {
                return false;
            }
            finally
            {
                if (hProc != IntPtr.Zero)
                {
                    try { CloseHandle(hProc); } catch { }
                }
            }
        }

        /// <summary>
        /// Resolves only the leaf executable filename (e.g. "cs2.exe") of a PID using
        /// PROCESS_QUERY_LIMITED_INFORMATION (zero memory read, safe alongside kernel anti-cheats).
        /// </summary>
        internal static bool TryGetProcessExeLeafName(int pid, out string exeLeaf)
        {
            exeLeaf = string.Empty;
            if (pid <= 0) return false;
            IntPtr hProc = IntPtr.Zero;
            try
            {
                hProc = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
                if (hProc == IntPtr.Zero) return false;

                StringBuilder sb = new StringBuilder(1024);
                uint size = (uint)sb.Capacity;
                if (!QueryFullProcessImageNameW(hProc, 0u, sb, ref size) || size == 0u)
                {
                    return false;
                }
                string leaf = Path.GetFileName(sb.ToString());
                if (string.IsNullOrWhiteSpace(leaf)) return false;
                exeLeaf = leaf;
                return true;
            }
            catch
            {
                return false;
            }
            finally
            {
                if (hProc != IntPtr.Zero)
                {
                    try { CloseHandle(hProc); } catch { }
                }
            }
        }

        internal static bool TryGetForegroundExeLeafName(out int pid, out string exeLeaf)
        {
            pid = 0;
            exeLeaf = string.Empty;
            try
            {
                IntPtr hwnd = GetForegroundWindow();
                if (hwnd == IntPtr.Zero) return false;
                uint rawPid;
                GetWindowThreadProcessId(hwnd, out rawPid);
                if (rawPid == 0u) return false;
                pid = (int)rawPid;
                return TryGetProcessExeLeafName(pid, out exeLeaf);
            }
            catch
            {
                return false;
            }
        }

        internal static void MoveReplaceWriteThrough(string sourcePath, string destPath)
        {
            if (!MoveFileExW(sourcePath, destPath, MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH))
            {
                int err = Marshal.GetLastWin32Error();
                throw new System.ComponentModel.Win32Exception(err, "MoveFileExW(MOVEFILE_WRITE_THROUGH) failed.");
            }
        }

        internal static void TrimWorkingSet()
        {
            try
            {
                GC.Collect();
                GC.WaitForPendingFinalizers();
                GC.Collect();
                SetProcessWorkingSetSize(System.Diagnostics.Process.GetCurrentProcess().Handle, new IntPtr(-1), new IntPtr(-1));
            }
            catch
            {
            }
        }

        internal static void EnablePerMonitorV2Dpi()
        {
            try
            {
                // DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2 = (IntPtr)(-4)
                if (!SetProcessDpiAwarenessContext(new IntPtr(-4)))
                {
                    SetProcessDPIAware();
                }
            }
            catch
            {
                try
                {
                    SetProcessDPIAware();
                }
                catch
                {
                }
            }
        }

        internal static void ApplyDarkTitleBarAndRoundedCorners(IntPtr handle)
        {
            if (handle == IntPtr.Zero)
            {
                return;
            }
            try
            {
                int dark = 1;
                int hr = DwmSetWindowAttribute(handle, DWMWA_USE_IMMERSIVE_DARK_MODE, ref dark, sizeof(int));
                if (hr != 0)
                {
                    DwmSetWindowAttribute(handle, DWMWA_USE_IMMERSIVE_DARK_MODE_BEFORE_20H1, ref dark, sizeof(int));
                }
            }
            catch
            {
            }

            try
            {
                int cornerPref = DWMWCP_ROUND;
                DwmSetWindowAttribute(handle, DWMWA_WINDOW_CORNER_PREFERENCE, ref cornerPref, sizeof(int));
            }
            catch
            {
            }
        }

        internal static void AttachToParentConsoleIfInteractive()
        {
            try
            {
                if (!Console.IsOutputRedirected)
                {
                    AttachConsole(ATTACH_PARENT_PROCESS);
                }
            }
            catch
            {
            }
        }
    }
}
