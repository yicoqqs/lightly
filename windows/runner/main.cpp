#include <algorithm>
#include <future>
#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include "cef_browser.h"
#include "include/cef_sandbox_win.h"
#include "flutter_window.h"
#include "utils.h"

namespace {
constexpr wchar_t kSingleInstanceMutex[] =
    L"Local\\ClearDownload_7D531805_8E7B_4D22_91B3_AFE779EF8CE0";
constexpr wchar_t kWindowClass[] = L"FLUTTER_RUNNER_WIN32_WINDOW";
constexpr wchar_t kWindowTitle[] = L"\u8F7B";

HWND FindExistingWindow() {
  // A detached tab shares the class and can have the same title, but only
  // the owning Flutter window can handle second-launch messages.
  HWND window = nullptr;
  while ((window = ::FindWindowExW(nullptr, window, kWindowClass, kWindowTitle))) {
    if (!::GetPropW(window, FlutterWindow::kDetachedBrowserWindow)) return window;
  }
  return ::FindWindowW(kWindowClass, L"\u8F7B\u4E0B\u8F7D");
}

void FocusExistingWindow(const std::wstring& target, ULONG_PTR copy_data_type) {
  // The first instance may still be creating its Flutter window.
  for (int attempt = 0; attempt < 50; ++attempt) {
    HWND window = FindExistingWindow();
    if (window != nullptr) {
      DWORD process_id = 0;
      ::GetWindowThreadProcessId(window, &process_id);
      if (process_id) ::AllowSetForegroundWindow(process_id);
      ::PostMessageW(window, FlutterWindow::kActivateWindow, target.empty() ? 0 : 1, 0);
      if (!target.empty()) {
        COPYDATASTRUCT data{copy_data_type,
                            static_cast<DWORD>((target.size() + 1) * sizeof(wchar_t)),
                            const_cast<wchar_t*>(target.c_str())};
        ::SendMessageTimeoutW(window, WM_COPYDATA, 0,
                             reinterpret_cast<LPARAM>(&data),
                             SMTO_ABORTIFHUNG | SMTO_BLOCK, 5000, nullptr);
      }
      return;
    }
    ::Sleep(100);
  }
}

bool ExistingInstanceIsDifferentInstall() {
  HWND window = FindExistingWindow();
  if (window == nullptr) return false;
  DWORD process_id = 0;
  ::GetWindowThreadProcessId(window, &process_id);
  HANDLE process = ::OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, FALSE, process_id);
  if (process == nullptr) return false;
  wchar_t existing_path[32768] = {};
  DWORD existing_length = 32768;
  const bool found = ::QueryFullProcessImageNameW(process, 0, existing_path, &existing_length) != 0;
  ::CloseHandle(process);
  wchar_t current_path[32768] = {};
  const DWORD current_length = ::GetModuleFileNameW(nullptr, current_path, 32768);
  return found && current_length > 0 &&
         ::CompareStringOrdinal(existing_path, -1, current_path, -1, TRUE) != CSTR_EQUAL;
}
}  // namespace

int RunWinMain(HINSTANCE instance, LPWSTR, int, void* sandbox,
               cef_version_info_t*) {
  auto command_line_arguments = GetCommandLineArguments();
  CefMainArgs cef_args(instance);
  // Calling CefExecuteProcess for the main process only returns -1, but it
  // also loads the delay-linked CEF DLL before Flutter can start.
  for (const auto& argument : command_line_arguments) {
    if (argument == "--") break;
    if (argument.starts_with("--type=") || argument.starts_with("-type=") ||
        argument.starts_with("/type=")) {
      const int subprocess_exit =
          CefExecuteProcess(cef_args, CreateCefApp(), sandbox);
      if (subprocess_exit >= 0) return subprocess_exit;
      break;
    }
  }

  const auto video = std::find(command_line_arguments.begin(),
                               command_line_arguments.end(), "--open-video");
  const bool starts_with_video = video != command_line_arguments.end() &&
                                 std::next(video) != command_line_arguments.end();
  HANDLE single_instance_mutex = ::CreateMutexW(nullptr, FALSE, kSingleInstanceMutex);
  if (single_instance_mutex != nullptr &&
      ::GetLastError() == ERROR_ALREADY_EXISTS) {
    if (ExistingInstanceIsDifferentInstall()) {
      ::MessageBoxW(nullptr,
                    L"\u53e6\u4e00\u4e2a\u5b89\u88c5\u76ee\u5f55\u4e2d\u7684\u8f7b\u6b63\u5728\u8fd0\u884c\u3002\u8bf7\u5148\u9000\u51fa\u65e7\u7a97\u53e3\uff0c\u518d\u6253\u5f00\u5f53\u524d\u7248\u672c\u3002\u672a\u5b8c\u6210\u4efb\u52a1\u4f1a\u4fdd\u7559\u3002",
                    L"\u8f7b\u5df2\u6709\u8fd0\u884c\u5b9e\u4f8b", MB_OK | MB_ICONINFORMATION);
    } else {
      const auto part = std::find(command_line_arguments.begin(),
                                  command_line_arguments.end(), "--open-part");
      if (part != command_line_arguments.end() &&
          std::next(part) != command_line_arguments.end()) {
        FocusExistingWindow(CefString(*std::next(part)).ToWString(),
                            FlutterWindow::kOpenPartCopyData);
      } else if (starts_with_video) {
        FocusExistingWindow(CefString(*std::next(video)).ToWString(),
                            FlutterWindow::kOpenVideoCopyData);
      } else {
        const auto url = std::find(command_line_arguments.begin(),
                                   command_line_arguments.end(), "--open-url");
        const auto target = url != command_line_arguments.end() &&
                            std::next(url) != command_line_arguments.end()
                                ? CefString(*std::next(url)).ToWString()
                                : std::wstring();
        FocusExistingWindow(target, FlutterWindow::kOpenUrlCopyData);
      }
    }
    ::CloseHandle(single_instance_mutex);
    return EXIT_SUCCESS;
  }

  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
  // Profile preferences must be ready before CEF reads them, but Flutter's
  // first frame does not depend on this disk I/O.
  auto browser_profile = std::async(std::launch::async, PrepareBrowserProfile);
  flutter::DartProject project(L"data");

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project, /*start_maximized=*/true);
  DeferCefInitialization([&] {
    const auto profile_wait_start = GetTickCount64();
    browser_profile.wait();
    const auto profile_wait_end = GetTickCount64();
    CefInitializationTiming timing;
    const bool ready = InitializeCef(cef_args, CreateCefApp(), sandbox, timing);
    window.TraceBrowserStartup("cef_profile_wait_start", -1, nullptr, -1, profile_wait_start);
    window.TraceBrowserStartup("cef_profile_wait_end", -1, nullptr, -1, profile_wait_end);
    if (timing.engine_start) {
      window.TraceBrowserStartup("cef_initialize_start", -1, nullptr, -1, timing.engine_start);
      window.TraceBrowserStartup("cef_initialize_end", -1, nullptr, -1, timing.engine_end);
    }
    window.TraceCefInitializationResources(timing);
    if (timing.context_end) {
      window.TraceBrowserStartup("cef_request_context_ready", -1, nullptr, -1, timing.context_end);
    }
    return ready;
  });
  Win32Window::Point origin(10, 10);
  Win32Window::Size size(1280, 720);
  if (!window.Create(kWindowTitle, origin, size)) {
    ShutdownCef();
    ::CoUninitialize();
    if (single_instance_mutex != nullptr) ::CloseHandle(single_instance_mutex);
    return EXIT_FAILURE;
  }
  std::vector<std::unique_ptr<FlutterWindow>> secondary_windows;
  FlutterWindow::download_window = window.GetHandle();
  // Give the asynchronous creation of the first tab a head start while the
  // first Flutter frame is being prepared. Video launches stay on demand.
  if (!starts_with_video) window.PrepareInitialBrowserTab();
  bool primary_hidden = false;

  bool running = true;
  while (running && window.GetHandle()) {
    ::MsgWaitForMultipleObjectsEx(0, nullptr, IsCefInitialized() ? 10 : INFINITE,
                                 QS_ALLINPUT, MWMO_INPUTAVAILABLE);
    ::MSG msg;
    while (::PeekMessage(&msg, nullptr, 0, 0, PM_REMOVE)) {
      if (msg.message == WM_QUIT) {
        running = false;
        break;
      }
      if (msg.message == FlutterWindow::kNewWindow) {
        const std::unique_ptr<std::string> address(
            reinterpret_cast<std::string*>(msg.lParam));
        const bool private_window = msg.wParam != 0;
        auto browser_project = project;
        std::vector<std::string> arguments{"--browser-window"};
        if (private_window) arguments.emplace_back("--private-window");
        if (address) {
          arguments.emplace_back("--open-url");
          arguments.push_back(*address);
        }
        browser_project.set_dart_entrypoint_arguments(std::move(arguments));
        auto secondary = std::make_unique<FlutterWindow>(browser_project, false,
                                                         private_window);
        const auto offset = 32u + static_cast<unsigned>(secondary_windows.size() % 8) * 24u;
        if (secondary->Create(private_window ? L"\u8F7B - \u9690\u8EAB\u7A97\u53E3" : kWindowTitle,
                              {offset, offset}, size)) {
          secondary_windows.push_back(std::move(secondary));
        }
        continue;
      }
      if (msg.message == FlutterWindow::kShowDownloads) {
        primary_hidden = false;
        ShowWindow(window.GetHandle(), IsIconic(window.GetHandle()) ? SW_RESTORE : SW_SHOW);
        SetForegroundWindow(window.GetHandle());
        SendMessageW(window.GetHandle(), msg.message, 0, msg.lParam);
        continue;
      }
      if (msg.hwnd == window.GetHandle() &&
          (msg.message == WM_CLOSE ||
           (msg.message == WM_SYSCOMMAND && (msg.wParam & 0xFFF0) == SC_CLOSE)) &&
          !secondary_windows.empty() && !window.HasActiveCast()) {
        primary_hidden = true;
        ShowWindow(window.GetHandle(), SW_HIDE);
        continue;
      }
      if (window.DismissBrowserPopupForInput(msg) ||
          std::any_of(secondary_windows.begin(), secondary_windows.end(),
                      [&](const auto& secondary) {
                        return secondary->DismissBrowserPopupForInput(msg);
                      })) continue;
      ::TranslateMessage(&msg);
      ::DispatchMessage(&msg);
    }
    std::erase_if(secondary_windows, [](const auto& secondary) {
      return secondary->GetHandle() == nullptr;
    });
    if (window.GetHandle() && IsWindowVisible(window.GetHandle())) primary_hidden = false;
    if (secondary_windows.empty() && primary_hidden && window.GetHandle() &&
        !window.HasDetachedTabs()) {
      // A detached tab can start a cast after its owner was hidden. Route
      // the last close through that engine instead of abandoning its session.
      primary_hidden = false;
      if (window.HasActiveCast()) PostMessageW(window.GetHandle(), WM_CLOSE, 0, 0);
      else DestroyWindow(window.GetHandle());
    }
    if (running && IsCefInitialized()) CefDoMessageLoopWork();
  }

  for (const auto& secondary : secondary_windows) {
    if (secondary->GetHandle()) DestroyWindow(secondary->GetHandle());
  }
  FlutterWindow::download_window = nullptr;
  ShutdownCef();
  ::CoUninitialize();
  if (single_instance_mutex != nullptr) ::CloseHandle(single_instance_mutex);
  return EXIT_SUCCESS;
}
