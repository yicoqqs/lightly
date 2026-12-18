"""Windows-only smoke test. Run after scripts/run-windows.ps1 -BuildOnly."""
import ctypes as c
from ctypes import wintypes as w
import pathlib
import subprocess
import sys
import tempfile
import time
import uuid
import winreg

stage = pathlib.Path(__file__).resolve().parents[1] / "build/windows/local-run"
ui = c.WinDLL("user32", use_last_error=True)
reg = c.WinDLL("advapi32")
reg.RegOverridePredefKey.argtypes = [w.HKEY, w.HKEY]
ui.FindWindowExW.argtypes = [w.HWND, w.HWND, w.LPCWSTR, w.LPCWSTR]
ui.FindWindowExW.restype = w.HWND
ui.GetDlgItem.argtypes = [w.HWND, c.c_int]
ui.GetDlgItem.restype = w.HWND
ui.SendMessageW.argtypes = [w.HWND, w.UINT, w.WPARAM, w.LPARAM]
ui.SendMessageW.restype = w.LPARAM
ui.GetWindowTextW.argtypes = [w.HWND, w.LPWSTR, c.c_int]
ui.IsWindowVisible.argtypes = [w.HWND]
ui.IsWindowEnabled.argtypes = [w.HWND]
ui.GetClientRect.argtypes = [w.HWND, c.POINTER(w.RECT)]
ui.PostMessageW.argtypes = [w.HWND, w.UINT, w.WPARAM, w.LPARAM]


def wait(check):
    deadline = time.monotonic() + 15
    msg = w.MSG()
    while time.monotonic() < deadline:
        while ui.PeekMessageW(c.byref(msg), None, 0, 0, 1):
            ui.TranslateMessage(c.byref(msg))
            ui.DispatchMessageW(c.byref(msg))
        result = check()
        if result:
            return result
        time.sleep(.05)
    raise AssertionError("Timed out at line %s" % check.__code__.co_firstlineno)


def text(hwnd):
    buf = c.create_unicode_buffer(256)
    ui.GetWindowTextW(hwnd, buf, len(buf))
    return buf.value


def exercise(path):
    player = c.CDLL(str(stage / "clear_video_player.dll"))
    opened = player.clear_video_open
    opened.argtypes = [c.c_char_p, c.c_char_p]
    title = "Picture test " + uuid.uuid4().hex
    find = lambda: ui.FindWindowExW(None, None, "ClearDownloadMediaPlayer", title)
    dialog = lambda: ui.FindWindowExW(None, None, "#32770", "画面设置")
    for attempt in range(2):
        result = opened(str(path).encode(), title.encode())
        assert result == 0
        pane = wait(find)
        try:
            ui.PostMessageW(pane, 0x100, ord("P"), 0)
            panel = wait(dialog)
            item = lambda i: ui.GetDlgItem(panel, i)
            signal = lambda: text(item(301))
            status = lambda: text(item(302))
            wait(lambda: "HDR (PQ)" in signal() and "检测中" not in signal())
            print("signal", signal(), flush=True)

            def choose(i, index):
                ui.SendMessageW(item(i + index), 0xF5, 0, 0)  # BM_CLICK
                assert "无法" not in status(), status()

            def selected(first):
                checked = [j for j in range(3) if ui.SendMessageW(item(first + j), 0xF0, 0, 0)]
                assert len(checked) == 1, (first, checked)
                return checked[0]

            def read():
                return ([selected(i) for i in (310, 313, 316)] +
                        [int(text(item(i))) for i in range(330, 333)])

            if not attempt:
                assert read() == [0] * 6
                choose(310, 2)
                print("native", status(), flush=True)
                choose(310, 1)
                wait(lambda: "输出  SDR" in signal())
                choose(313, 2)
                choose(313, 1)
                choose(316, 2)
                choose(316, 1)
                for i, value in enumerate((-5, 9, 14), 320):
                    bounds = w.RECT()
                    ui.GetClientRect(item(i), c.byref(bounds))
                    for x, expected in ((0, -100), (bounds.right // 2, 0), (bounds.right - 1, 100)):
                        ui.SendMessageW(item(i), 0x201, 1, x)  # WM_LBUTTONDOWN
                        ui.SendMessageW(item(i), 0x202, 0, x)
                        assert abs(int(text(item(i + 10))) - expected) <= 1
                    # The trackbar can send two plain clicks instead of WM_LBUTTONDBLCLK.
                    ui.SendMessageW(item(i), 0x201, 1, bounds.right - 1)
                    ui.SendMessageW(item(i), 0x202, 0, bounds.right - 1)
                    assert int(text(item(i + 10))) == 0
                    ui.SendMessageW(item(i), 0x201, 1, bounds.right // 2)
                    ui.SendMessageW(item(i), 0x200, 1, bounds.right // 4)
                    ui.SendMessageW(item(i), 0x202, 0, bounds.right // 4)
                    assert -60 < int(text(item(i + 10))) < -45
                    ui.SendMessageW(item(i), 0x405, 1, value)  # TBM_SETPOS
                    ui.SendMessageW(panel, 0x114, 5, item(i))
            print("settings", read(), flush=True)
            assert read() == [1, 1, 1, -5, 9, 14]
            if attempt:
                ui.SendMessageW(item(303), 0xF5, 0, 0)  # BM_CLICK, reset
                assert read() == [0] * 6 and "无法" not in status(), status()
                ui.SendMessageW(panel, 0x111, 1, 0)
                wait(lambda: not dialog())
                surface = ui.FindWindowExW(pane, None, "ClearDownloadVideoSurface", None)
                assert surface
                ui.PostMessageW(surface, 0x205, 0, 0)  # WM_RBUTTONUP
                menu = wait(lambda: ui.FindWindowExW(None, None, "#32768", None))
                handle = ui.SendMessageW(menu, 0x1E1, 0, 0)  # MN_GETHMENU
                name = c.create_unicode_buffer(80)
                ui.GetMenuStringW(w.HMENU(handle), 0, name, len(name), 0x400)
                print("first command", name.value, flush=True)
                assert name.value.startswith("画面设置")
                for key in (0x28, 13):  # Down, Enter
                    ui.PostMessageW(menu, 0x100, key, 1)
                    ui.PostMessageW(menu, 0x101, key, 0xC0000001)
                    time.sleep(.1)
                wait(dialog)
                print("menu and reset OK", flush=True)
        finally:
            ui.PostMessageW(pane, 0x10, 0, 0)
            wait(lambda: not find() and not dialog())

    # Exercise the P-key bridge and zero bounds sent by the Flutter tab.
    class WindowClass(c.Structure):
        _fields_ = [("style", w.UINT), ("proc", c.c_void_p), ("extra", c.c_int * 2),
                    ("instance", w.HINSTANCE), ("icons", w.HANDLE * 3),
                    ("menu", w.LPCWSTR), ("name", w.LPCWSTR)]

    window_class = WindowClass()
    window_class.name = "FLUTTER_RUNNER_WIN32_WINDOW"
    window_class.proc = c.cast(ui.DefWindowProcW, c.c_void_p)
    kernel = c.WinDLL("kernel32")
    kernel.GetModuleHandleW.restype = w.HMODULE
    window_class.instance = kernel.GetModuleHandleW(None)
    if not ui.RegisterClassW(c.byref(window_class)):
        raise c.WinError(c.get_last_error())
    ui.CreateWindowExW.restype = w.HWND
    host = ui.CreateWindowExW(0, window_class.name, "Test host", 0x10CF0000,
                              0, 0, 900, 600, None, None, w.HINSTANCE(window_class.instance), None)
    assert host
    tab = player.clear_video_open_tab(str(path).encode(), title.encode())
    assert tab > 0
    find_tab = lambda: ui.FindWindowExW(host, None, "ClearDownloadMediaPlayer", title)
    try:
        # Simulate clicking the toolbar before the first native layout.
        player.clear_video_tab_key(tab, ord("P"))
        player.clear_video_tab_bounds(tab, 0, 0, 800, 480)
        pane = wait(find_tab)
        wait(lambda: ui.IsWindowVisible(pane) and ui.IsWindowEnabled(ui.GetDlgItem(pane, 100)))
        panel = wait(dialog)
        wait(lambda: "HDR (PQ)" in text(ui.GetDlgItem(panel, 301)))
        assert ui.SendMessageW(ui.GetDlgItem(panel, 316), 0xF0, 0, 0) == 1
        player.clear_video_tab_bounds(tab, 0, 0, 0, 0)
        wait(lambda: not dialog())
        player.clear_video_tab_bounds(tab, 0, 0, 800, 480)
        wait(lambda: ui.IsWindowVisible(pane))
        player.clear_video_tab_key(tab, ord("P"))
        wait(dialog)
        print("tab shortcut and hide OK", flush=True)
    finally:
        player.clear_video_close_tab(tab)
        wait(lambda: not find_tab())
        ui.DestroyWindow(w.HWND(host))


def run_isolated():
    # Start the entire process on a hidden desktop, including mpv's worker threads.
    class Startup(c.Structure):
        _fields_ = [("cb", w.DWORD), ("reserved", w.LPWSTR), ("desktop", w.LPWSTR),
                    ("title", w.LPWSTR), ("geometry", w.DWORD * 8), ("show", w.WORD),
                    ("size", w.WORD), ("data", c.c_void_p), ("streams", w.HANDLE * 3)]

    class Process(c.Structure):
        _fields_ = [("handle", w.HANDLE), ("thread", w.HANDLE), ("ids", w.DWORD * 2)]

    kernel = c.WinDLL("kernel32", use_last_error=True)
    kernel.WaitForSingleObject.argtypes = [w.HANDLE, w.DWORD]
    kernel.GetExitCodeProcess.argtypes = [w.HANDLE, c.POINTER(w.DWORD)]
    kernel.CloseHandle.argtypes = [w.HANDLE]
    ui.CreateDesktopW.restype = w.HANDLE
    ui.CloseDesktop.argtypes = [w.HANDLE]
    name = "LightlyPictureTest" + uuid.uuid4().hex
    desktop = ui.CreateDesktopW(name, None, None, 0, 0x01FF, None)
    if not desktop:
        raise c.WinError(c.get_last_error())
    startup = Startup()
    startup.cb, startup.desktop = c.sizeof(startup), name
    child = Process()
    args = [sys.executable, "-B", "-u", "-X", "utf8", __file__, "--player"]
    cmd = c.create_unicode_buffer(subprocess.list2cmdline(args))
    try:
        if not kernel.CreateProcessW(sys.executable, cmd, None, None, True, 0, None, None,
                                     c.byref(startup), c.byref(child)):
            raise c.WinError(c.get_last_error())
        kernel.CloseHandle(child.thread)
        status = w.DWORD()
        kernel.WaitForSingleObject(child.handle, 0xFFFFFFFF)
        if not kernel.GetExitCodeProcess(child.handle, c.byref(status)):
            raise c.WinError(c.get_last_error())
        kernel.CloseHandle(child.handle)
        return status.value
    finally:
        ui.CloseDesktop(desktop)


def run():
    # Redirect HKCU only in this test process. Never touch the real player's settings.
    root = winreg.HKEY_CURRENT_USER
    key = "Software\\LightlyPictureTest" + uuid.uuid4().hex
    with winreg.CreateKeyEx(root, key, 0, winreg.KEY_ALL_ACCESS) as isolated:
        if reg.RegOverridePredefKey(root, int(isolated)) != 0:
            raise RuntimeError("Cannot isolate playback preferences")
        try:
            with tempfile.TemporaryDirectory(dir=stage.parent) as folder:
                path = pathlib.Path(folder) / "hdr.mp4"
                subprocess.run([str(stage / "ffmpeg.exe"), "-v", "error", "-f", "lavfi",
                                "-i", "color=gray:s=640x360:r=12:d=30", "-c:v", "libx264",
                                "-color_primaries", "bt2020", "-color_trc", "smpte2084",
                                "-colorspace", "bt2020nc", str(path)], check=True)
                exercise(path)
        finally:
            reg.RegOverridePredefKey(root, None)
            # Drivers may also have written preferences under this temporary root.
            reg.RegDeleteTreeW.argtypes = [w.HKEY, w.LPCWSTR]
            if reg.RegDeleteTreeW(int(isolated), None) != 0:
                raise RuntimeError("Cannot clean up the temporary test key")
            winreg.DeleteKey(root, key)


if __name__ == "__main__":
    if sys.argv[1:] == ["--player"]:
        run()
    else:
        sys.exit(run_isolated())
