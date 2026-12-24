#include "flutter_window.h"

#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <commctrl.h>
#include <dwmapi.h>
#include <gdiplus.h>
#include <windowsx.h>
#include <mmdeviceapi.h>
#include <functiondiscoverykeys_devpkey.h>
#include <wrl/client.h>
#include <algorithm>
#include <cmath>
#include <exception>
#include <filesystem>
#include <optional>
#include <set>
#include <tuple>

#include <flutter/method_channel.h>
#include <flutter/method_result_functions.h>
#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"
#include "include/cef_parser.h"
#include "include/cef_cookie.h"
#include "include/cef_navigation_entry.h"
#include "include/cef_ssl_status.h"
#include "include/cef_devtools_message_observer.h"
#include "../../native/cef_devtools_dock_menu.h"
#include "douyin_webview.h"
#include "quark_login_window.h"
#include "browser_passwords.h"
#include "utils.h"
#include "window_cursor.h"
#include "windows_default_browser.h"
#include "../../native/cef_tab_screenshot.h"
#include "../../native/cef_page_translation.h"
#include "../../native/cef_extension_urls.h"

// These APIs are exported by the bundled Flutter engine. Extra views do not
// own the engine, which lets a detached tab retain its original Dart state.
struct FlutterDesktopViewControllerProperties {
  int width;
  int height;
};
extern "C" FLUTTER_EXPORT FlutterDesktopEngineRef FlutterDesktopEngineForId(int64_t id);
extern "C" FLUTTER_EXPORT FlutterDesktopViewControllerRef
FlutterDesktopEngineCreateViewController(
    FlutterDesktopEngineRef engine, const FlutterDesktopViewControllerProperties* properties);

namespace {
std::wstring WideTabTitle(const std::string& title) {
  if (title.empty() || title.size() > 4096) return {};
  const int length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
      title.data(), static_cast<int>(title.size()), nullptr, 0);
  if (length == 0) return {};
  std::wstring result(length, L'\0');
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
      title.data(), static_cast<int>(title.size()), result.data(), length);
  return result;
}

// Paths can be reused after a download is moved. Also reject reparse points:
// the shell must never follow a replacement link during cleanup.
std::string DownloadFileIdentity(const std::wstring& path) {
  HANDLE file = CreateFileW(path.c_str(), FILE_READ_ATTRIBUTES,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
      OPEN_EXISTING, FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
  if (file == INVALID_HANDLE_VALUE) return {};
  BY_HANDLE_FILE_INFORMATION info{};
  const bool read = GetFileInformationByHandle(file, &info) != FALSE;
  CloseHandle(file);
  if (!read || (info.dwFileAttributes &
      (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT)) ||
      (!info.nFileIndexHigh && !info.nFileIndexLow)) return {};
  std::string stamp = "win1";
  for (DWORD part : {info.dwVolumeSerialNumber, info.nFileIndexHigh,
           info.nFileIndexLow, info.ftCreationTime.dwHighDateTime,
           info.ftCreationTime.dwLowDateTime, info.nFileSizeHigh, info.nFileSizeLow,
           info.ftLastWriteTime.dwHighDateTime, info.ftLastWriteTime.dwLowDateTime}) {
    stamp += "-" + std::to_string(part);
  }
  return stamp;
}

bool RecycleDownload(HWND owner, const std::wstring& path, const std::string& expected) {
  using Microsoft::WRL::ComPtr;
  if (expected.empty() || path.size() < 3 || path[1] != L':') return false;
  const auto root = path.substr(0, 3);
  SHQUERYRBINFO bin{};
  bin.cbSize = sizeof(bin);
  if (GetDriveTypeW(root.c_str()) != DRIVE_FIXED ||
      FAILED(SHQueryRecycleBinW(root.c_str(), &bin))) return false;
  ComPtr<IFileOperation> operation;
  ComPtr<IShellItem> item;
  if (FAILED(CoCreateInstance(CLSID_FileOperation, nullptr, CLSCTX_INPROC_SERVER,
                              IID_PPV_ARGS(&operation))) ||
      FAILED(operation->SetOwnerWindow(owner)) ||
      FAILED(operation->SetOperationFlags(FOFX_RECYCLEONDELETE | FOF_ALLOWUNDO |
          FOF_WANTNUKEWARNING | FOF_NOERRORUI | FOF_SILENT | FOFX_EARLYFAILURE)) ||
      FAILED(SHCreateItemFromParsingName(path.c_str(), nullptr, IID_PPV_ARGS(&item))) ||
      FAILED(operation->DeleteItem(item.Get(), nullptr)) ||
      DownloadFileIdentity(path) != expected ||
      FAILED(operation->PerformOperations())) return false;
  BOOL aborted = TRUE;
  return SUCCEEDED(operation->GetAnyOperationsAborted(&aborted)) && !aborted &&
         GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES;
}

flutter::EncodableList TransferPathsFromDrop(HDROP drop) {
  flutter::EncodableList paths;
  if (!drop) return paths;
  const UINT count = std::min<UINT>(5000, DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0));
  for (UINT index = 0; index < count; ++index) {
    const UINT length = DragQueryFileW(drop, index, nullptr, 0);
    if (!length) continue;
    std::wstring path(length + 1, L'\0');
    if (DragQueryFileW(drop, index, path.data(), length + 1) != length) continue;
    const auto utf8 = Utf8FromUtf16(path.c_str());
    if (!utf8.empty()) paths.emplace_back(utf8);
  }
  return paths;
}

HRESULT PickLocalPaths(HWND owner, bool folder, bool video, const std::string* initial,
                       flutter::EncodableList& paths) {
  using Microsoft::WRL::ComPtr;
  if (!IsWindow(owner)) return E_HANDLE;

  ComPtr<IFileOpenDialog> dialog;
  HRESULT status = CoCreateInstance(__uuidof(FileOpenDialog), nullptr,
                                    CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&dialog));
  if (FAILED(status)) return status;
  const FILEOPENDIALOGOPTIONS options =
      FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST | FOS_NOCHANGEDIR |
      (folder ? FOS_PICKFOLDERS : video ? FOS_FILEMUSTEXIST
                                      : (FOS_FILEMUSTEXIST | FOS_ALLOWMULTISELECT));
  status = dialog->SetOptions(options);
  if (FAILED(status)) return status;
  if (video) {
    dialog->SetTitle(L"\u91cd\u65b0\u5b9a\u4f4d\u89c6\u9891");
    const COMDLG_FILTERSPEC filter = {L"\u89c6\u9891\u6587\u4ef6",
        L"*.mp4;*.mkv;*.mov;*.avi;*.webm;*.m4v;*.wmv;*.flv;*.mpg;*.mpeg;*.ts;*.m2ts;"
        L"*.mts;*.3gp;*.asf;*.rm;*.rmvb;*.ogv;*.vob;*.mxf;*.f4v;*.divx"};
    status = dialog->SetFileTypes(1, &filter);
    if (FAILED(status)) return status;
  } else {
    dialog->SetTitle(folder ? L"\u9009\u62E9\u6587\u4EF6\u5939"
                            : L"\u9009\u62E9\u8981\u53D1\u9001\u7684\u6587\u4EF6");
  }
  if ((folder || video) && initial && !initial->empty()) {
    const auto directory = CefString(*initial).ToWString();
    ComPtr<IShellItem> item;
    if (SUCCEEDED(SHCreateItemFromParsingName(directory.c_str(), nullptr,
                                             IID_PPV_ARGS(&item)))) {
      dialog->SetFolder(item.Get());
    }
  }

  status = dialog->Show(owner);
  if (status == HRESULT_FROM_WIN32(ERROR_CANCELLED)) return S_OK;
  if (FAILED(status)) return status;

  ComPtr<IShellItemArray> items;
  status = dialog->GetResults(&items);
  if (FAILED(status)) return status;
  DWORD count = 0;
  status = items->GetCount(&count);
  if (FAILED(status)) return status;
  for (DWORD index = 0; index < count; ++index) {
    ComPtr<IShellItem> item;
    status = items->GetItemAt(index, &item);
    if (FAILED(status)) return status;
    PWSTR path = nullptr;
    status = item->GetDisplayName(SIGDN_FILESYSPATH, &path);
    if (FAILED(status)) return status;
    const std::unique_ptr<wchar_t, decltype(&CoTaskMemFree)> path_memory(
        path, CoTaskMemFree);
    auto utf8 = Utf8FromUtf16(path_memory.get());
    if (utf8.empty()) return E_FAIL;
    paths.emplace_back(std::move(utf8));
  }
  return S_OK;
}

bool IsLocalVideoFile(const std::wstring& path) {
  const auto extension = path.find_last_of(L'.');
  if (extension == std::wstring::npos) return false;
  const auto* suffix = path.c_str() + extension;
  for (const auto* supported : {L".mp4", L".mkv", L".mov", L".avi", L".webm",
                               L".m4v", L".wmv", L".flv", L".mpg", L".mpeg",
                               L".ts", L".m2ts", L".3gp", L".asf", L".rm",
                               L".rmvb"}) {
    if (_wcsicmp(suffix, supported) != 0) continue;
    const DWORD attributes = GetFileAttributesW(path.c_str());
    return attributes != INVALID_FILE_ATTRIBUTES &&
           !(attributes & FILE_ATTRIBUTE_DIRECTORY);
  }
  return false;
}

constexpr wchar_t kBrowserSettingsKey[] = L"Software\\ClearDownload\\Browser";
constexpr wchar_t kDevToolsDockValue[] = L"DevToolsDock";
constexpr char kHttpsOnly[] = "https_only_mode_enabled";
constexpr char kHttpsBalanced[] = "https_first_balanced_mode_enabled";

class CacheClearedCallback final : public CefCompletionCallback {
 public:
  explicit CacheClearedCallback(std::function<void()> done)
      : done_(std::move(done)) {}
  void OnComplete() override { done_(); }

 private:
  std::function<void()> done_;
  IMPLEMENT_REFCOUNTING(CacheClearedCallback);
};

class CookiesClearedCallback final : public CefDeleteCookiesCallback {
 public:
  explicit CookiesClearedCallback(std::function<void(bool)> done)
      : done_(std::move(done)) {}
  void OnComplete(int deleted) override { done_(deleted >= 0); }

 private:
  std::function<void(bool)> done_;
  IMPLEMENT_REFCOUNTING(CookiesClearedCallback);
};

class SiteCookieVisitor final : public CefCookieVisitor {
 public:
  SiteCookieVisitor(std::string deleting_domain,
                    std::function<void(std::set<std::string>)> done)
      : deleting_domain_(std::move(deleting_domain)), done_(std::move(done)) {}

  bool Visit(const CefCookie& cookie, int, int, bool& remove) override {
    auto host = CefString(&cookie.domain).ToString();
    if (host.starts_with('.')) host.erase(0, 1);
    if (deleting_domain_.empty()) {
      if (!host.empty()) hosts_.insert(std::move(host));
    } else {
      remove = host == deleting_domain_;
    }
    return true;
  }

 private:
  ~SiteCookieVisitor() override { done_(std::move(hosts_)); }
  const std::string deleting_domain_;
  std::set<std::string> hosts_;
  std::function<void(std::set<std::string>)> done_;
  IMPLEMENT_REFCOUNTING(SiteCookieVisitor);
};

constexpr UINT_PTR kCefNavigationTimer = 0xC3F;
constexpr int32_t kCastRemoteTab = -7;
constexpr UINT kCefNavigationPaintMs = 50;
constexpr UINT kBookmarkTabIntervalMs = 140;
constexpr UINT_PTR kBrowserPaneSubclass = 1;

// A hidden CEF child may still receive position/show requests from Chromium.
LRESULT CALLBACK ConstrainBrowserPane(HWND window, UINT message, WPARAM wparam,
                                     LPARAM lparam, UINT_PTR subclass,
                                     DWORD_PTR presentation) {
  if (message == WM_WINDOWPOSCHANGING) {
    auto* position = reinterpret_cast<WINDOWPOS*>(lparam);
    const bool visible = (presentation & 1) != 0;
    if (!visible) {
      if (position->flags & SWP_SHOWWINDOW) {
        position->flags &= ~SWP_SHOWWINDOW;
        position->flags |= SWP_HIDEWINDOW;
      }
      if (!(position->flags & SWP_NOMOVE)) {
        RECT viewport{};
        if (GetClientRect(GetParent(window), &viewport)) {
          position->x = viewport.right;
          position->y = viewport.bottom;
        }
      }
    } else if (!(position->flags & SWP_NOMOVE)) {
      position->y = std::max(position->y, static_cast<int>(presentation >> 1));
    }
  } else if (message == WM_NCDESTROY) {
    RemoveWindowSubclass(window, ConstrainBrowserPane, subclass);
  }
  return DefSubclassProc(window, message, wparam, lparam);
}

void ParkBrowserPane(HWND pane) {
  if (!IsWindow(pane)) return;
  const HWND host = GetParent(pane);
  RECT viewport{};
  if (!GetClientRect(host, &viewport)) return;
  const bool had_cursor = lightly::CursorOverWindow(pane);
  lightly::ReleaseWindowCapture(pane);
  SetWindowSubclass(pane, ConstrainBrowserPane, kBrowserPaneSubclass, 0);
  SetWindowPos(pane, nullptr, viewport.right, viewport.bottom, 0, 0,
               SWP_NOACTIVATE | SWP_NOZORDER | SWP_NOSIZE | SWP_HIDEWINDOW);
  if (had_cursor) lightly::RestoreFlutterCursor(host);
}
const auto kStartupTick = GetTickCount64();
ULONGLONG StartupProcessAgeMs() {
  FILETIME created{}, exited{}, kernel{}, user{}, now{};
  if (!GetProcessTimes(GetCurrentProcess(), &created, &exited, &kernel, &user)) {
    return 0;
  }
  GetSystemTimeAsFileTime(&now);
  const auto ticks = [](FILETIME time) {
    return (static_cast<ULONGLONG>(time.dwHighDateTime) << 32) |
           time.dwLowDateTime;
  };
  return ticks(now) >= ticks(created) ? (ticks(now) - ticks(created)) / 10000 : 0;
}
const auto kProcessAgeAtStartupTick = StartupProcessAgeMs();
bool StartupTraceEnabled() {
  static const bool enabled =
      GetEnvironmentVariableW(L"CLEAR_DOWNLOAD_STARTUP_TRACE", nullptr, 0) > 0;
  return enabled;
}

void EvaluateDevToolsFrontend(CefRefPtr<CefBrowser> browser, const std::string& script) {
  auto params = CefDictionaryValue::Create();
  params->SetString("expression", script);
  browser->GetHost()->ExecuteDevToolsMethod(0, "Runtime.evaluate", params);
}

class DockedDevToolsClient final : public CefClient,
                                   public CefLifeSpanHandler,
                                   public CefLoadHandler,
                                   public CefDevToolsMessageObserver,
                                   public CefKeyboardHandler {
 public:
  using Callback = std::function<void(CefRefPtr<CefBrowser>)>;
  using DockCallback = std::function<void(const std::string&)>;
  DockedDevToolsClient(Callback callback, DockCallback on_dock)
      : callback_(std::move(callback)), on_dock_(std::move(on_dock)) {}

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override { return this; }
  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    callback_(browser);
    if (!browser->IsValid()) return;
    const auto host = browser->GetHost();
    observer_ = host->AddDevToolsMessageObserver(this);
    host->ExecuteDevToolsMethod(0, "Runtime.enable", nullptr);
    auto binding = CefDictionaryValue::Create();
    binding->SetString("name", kDevToolsDockBinding);
    host->ExecuteDevToolsMethod(0, "Runtime.addBinding", binding);
    auto source = CefDictionaryValue::Create();
    source->SetString("source", kDevToolsDockMenu);
    source->SetBool("runImmediately", true);
    host->ExecuteDevToolsMethod(0, "Page.addScriptToEvaluateOnNewDocument", source);
  }
  void OnBeforeClose(CefRefPtr<CefBrowser>) override {
    observer_ = nullptr;
    callback_(nullptr);
  }
  void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int) override {
    if (frame->IsMain() &&
        frame->GetURL().ToString().starts_with(kDevToolsFrontendPrefix)) {
      EvaluateDevToolsFrontend(browser, kDevToolsDockMenu);
    }
  }
  void OnDevToolsEvent(CefRefPtr<CefBrowser>, const CefString& method,
                       const void* params, size_t size) override {
    if (method != "Runtime.bindingCalled" || !params || size > 512) return;
    const auto parsed = CefParseJSON(
        CefString(std::string(static_cast<const char*>(params), size)),
        JSON_PARSER_RFC);
    if (parsed && parsed->GetType() == VTYPE_DICTIONARY) {
      const auto event = parsed->GetDictionary();
      if (event->GetString("name") == kDevToolsDockBinding) {
        on_dock_(event->GetString("payload").ToString());
      }
    }
  }
  bool OnPreKeyEvent(CefRefPtr<CefBrowser> browser, const CefKeyEvent& event,
                     CefEventHandle, bool*) override {
    if (event.type != KEYEVENT_RAWKEYDOWN || event.windows_key_code != VK_F12 ||
        (event.modifiers & (EVENTFLAG_CONTROL_DOWN | EVENTFLAG_SHIFT_DOWN |
                            EVENTFLAG_ALT_DOWN | EVENTFLAG_COMMAND_DOWN))) {
      return false;
    }
    if (!(event.modifiers & EVENTFLAG_IS_REPEAT)) {
      const auto window = GetAncestor(browser->GetHost()->GetWindowHandle(), GA_ROOT);
      PostMessageW(window, FlutterWindow::kBrowserShortcut, VK_F12, 0);
    }
    return true;
  }

 private:
  CefRefPtr<CefRegistration> observer_;
  Callback callback_;
  DockCallback on_dock_;
  IMPLEMENT_REFCOUNTING(DockedDevToolsClient);
};

flutter::EncodableMap DefaultAudioInput() {
  using flutter::EncodableValue;
  using Microsoft::WRL::ComPtr;
  ComPtr<IMMDeviceEnumerator> devices;
  if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr,
                              CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&devices)))) {
    return {{EncodableValue("status"), EncodableValue("unavailable")}};
  }
  ComPtr<IMMDevice> input;
  const HRESULT result = devices->GetDefaultAudioEndpoint(eCapture, eConsole, &input);
  if (result == HRESULT_FROM_WIN32(ERROR_NOT_FOUND)) {
    return {{EncodableValue("status"), EncodableValue("missing")}};
  }
  if (FAILED(result)) {
    return {{EncodableValue("status"), EncodableValue("unavailable")}};
  }
  flutter::EncodableMap data{{EncodableValue("status"), EncodableValue("present")}};
  ComPtr<IPropertyStore> properties;
  if (SUCCEEDED(input->OpenPropertyStore(STGM_READ, &properties))) {
    PROPVARIANT name{};
    if (SUCCEEDED(properties->GetValue(PKEY_Device_FriendlyName, &name)) &&
        name.vt == VT_LPWSTR && name.pwszVal && *name.pwszVal) {
      data.emplace(EncodableValue("name"),
                   EncodableValue(CefString(name.pwszVal).ToString()));
    }
    PropVariantClear(&name);
  }
  return data;
}

class MicrophoneTestObserver final : public CefDevToolsMessageObserver {
 public:
  MicrophoneTestObserver(std::string origin, std::function<void(std::string)> done)
      : origin_(std::move(origin)), done_(std::move(done)) {}

  void Start(CefRefPtr<CefBrowserHost> host) {
    Send(host, "Page.getFrameTree", nullptr);
  }

  void OnDevToolsMethodResult(CefRefPtr<CefBrowser> browser, int id,
                              bool success, const void* data, size_t size) override {
    if (id != message_ || !done_) return;
    auto parsed = success && data ? CefParseJSON(
        std::string(static_cast<const char*>(data), size), JSON_PARSER_RFC) : nullptr;
    auto response = parsed ? parsed->GetDictionary() : nullptr;
    if (!response) {
      Finish("DiagnosticError");
      return;
    }
    const auto host = browser->GetHost();
    if (stage_ == 0) {
      const auto tree = response->GetDictionary("frameTree");
      const auto frame = tree ? tree->GetDictionary("frame") : nullptr;
      if (!frame || frame->GetString("id").empty()) {
        Finish("DiagnosticError");
        return;
      }
      auto args = CefDictionaryValue::Create();
      args->SetString("frameId", frame->GetString("id"));
      args->SetString("worldName", "ClearDownload.MicrophoneTest");
      stage_ = 1;
      Send(host, "Page.createIsolatedWorld", args);
    } else if (stage_ == 1) {
      const int context = response->GetInt("executionContextId");
      if (!context) {
        Finish("DiagnosticError");
        return;
      }
      auto origin = CefValue::Create();
      origin->SetString(origin_);
      const auto origin_json = CefWriteJSON(origin, JSON_WRITER_DEFAULT).ToString();
      auto args = CefDictionaryValue::Create();
      args->SetInt("contextId", context);
      args->SetBool("awaitPromise", true);
      args->SetBool("returnByValue", true);
      args->SetString("expression", "(async (expectedOrigin) => {" R"JS(
        if (location.origin !== expectedOrigin) return "OriginChanged";
        if (!navigator.mediaDevices?.getUserMedia) return "MediaUnavailable";
        let timer;
        try {
          return await Promise.race([
            navigator.mediaDevices.getUserMedia({audio: true, video: false})
                .then(stream => {
                  stream.getTracks().forEach(track => track.stop());
                  return "ok";
                }, error => String(error.name) + ": " + String(error.message)),
            new Promise(resolve => { timer = setTimeout(() => resolve("Timeout"), 8000); }),
          ]);
        } finally {
          clearTimeout(timer);
        }
      })JS" + std::string(")(") + origin_json + ")");
      stage_ = 2;
      Send(host, "Runtime.evaluate", args);
    } else {
      const auto value = response->GetDictionary("result");
      auto status = value ? value->GetString("value").ToString() : std::string();
      Finish(status.empty() ? "DiagnosticError" : status.substr(0, 180));
    }
  }

  void OnDevToolsAgentDetached(CefRefPtr<CefBrowser>) override {
    Finish("DiagnosticError");
  }

 private:
  void Send(CefRefPtr<CefBrowserHost> host, const char* method,
            CefRefPtr<CefDictionaryValue> args) {
    message_ = host->ExecuteDevToolsMethod(0, method, args);
    if (!message_) Finish("DiagnosticError");
  }

  void Finish(std::string status) {
    if (auto done = std::exchange(done_, {})) done(std::move(status));
  }

  const std::string origin_;
  std::function<void(std::string)> done_;
  int message_ = 0;
  int stage_ = 0;
  IMPLEMENT_REFCOUNTING(MicrophoneTestObserver);
};

SIZE ResizeFrameInsets(HWND window) {
  const UINT dpi = GetDpiForWindow(window);
  const int padding = GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
  return {
      GetSystemMetricsForDpi(SM_CXSIZEFRAME, dpi) + padding,
      GetSystemMetricsForDpi(SM_CYSIZEFRAME, dpi) + padding,
  };
}

LRESULT FrameHit(HWND window, LPARAM point) {
  if (!window || IsZoomed(window) ||
      !(GetWindowLongPtrW(window, GWL_STYLE) & WS_THICKFRAME)) {
    return HTCLIENT;
  }
  RECT bounds{};
  if (!GetWindowRect(window, &bounds)) return HTCLIENT;
  const int x = GET_X_LPARAM(point);
  const int y = GET_Y_LPARAM(point);
  const auto [horizontal, vertical] = ResizeFrameInsets(window);
  const bool left = x < bounds.left + horizontal;
  const bool right = x >= bounds.right - horizontal;
  if (y < bounds.top + vertical) {
    return left ? HTTOPLEFT : right ? HTTOPRIGHT : HTTOP;
  }
  if (y >= bounds.bottom - vertical) {
    return left ? HTBOTTOMLEFT : right ? HTBOTTOMRIGHT : HTBOTTOM;
  }
  if (left) return HTLEFT;
  if (right) return HTRIGHT;
  return HTCLIENT;
}

constexpr UINT_PTR kFlutterViewSubclass = 1;

LRESULT CALLBACK FlutterViewSubclass(HWND child, UINT message, WPARAM wparam,
                                     LPARAM lparam, UINT_PTR id,
                                     DWORD_PTR entering_view) {
  if (message == WM_NCHITTEST) {
    const auto hit = FrameHit(GetParent(child), lparam);
    if (hit == HTTOP || hit == HTTOPLEFT || hit == HTTOPRIGHT) {
      // The tab strip paints this area, but the top-level window resizes it.
      return HTTRANSPARENT;
    }
  } else if (message == WM_MOUSELEAVE) {
    SetWindowSubclass(child, FlutterViewSubclass, id, TRUE);
  } else if (message == WM_SETCURSOR && LOWORD(lparam) == HTCLIENT) {
    // The native pane can leave a null or transparent cursor behind. Seed
    // Flutter's cursor on entry, then let its controls choose their own shape.
    if (entering_view || !GetCursor()) {
      SetWindowSubclass(child, FlutterViewSubclass, id, FALSE);
      SetCursor(LoadCursorW(nullptr, IDC_ARROW));
      return TRUE;
    }
  } else if (message == WM_NCDESTROY) {
    RemoveWindowSubclass(child, FlutterViewSubclass, id);
  }
  return DefSubclassProc(child, message, wparam, lparam);
}
}  // namespace

class FlutterWindow::TabDragPreview {
 public:
  TabDragPreview(int32_t id, std::wstring title) : id(id), title_(std::move(title)) {
    Gdiplus::GdiplusStartupInput start;
    Gdiplus::GdiplusStartup(&gdiplus_, &start, nullptr);
    const auto instance = GetModuleHandleW(nullptr);
    WNDCLASSW type{};
    type.hInstance = instance;
    type.lpszClassName = L"Lightly_TabDragPreview";
    type.lpfnWndProc = WindowProc;
    RegisterClassW(&type);
    window_ = CreateWindowExW(WS_EX_TOPMOST | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW |
        WS_EX_TRANSPARENT | WS_EX_LAYERED, type.lpszClassName, nullptr, WS_POPUP,
        0, 0, 252, 166, nullptr, nullptr, instance, this);
    if (!window_) return;
    SetLayeredWindowAttributes(window_, 0, 245, LWA_ALPHA);
    if (const auto corners = CreateRoundRectRgn(0, 0, 253, 167, 16, 16)) {
      if (!SetWindowRgn(window_, corners, FALSE)) DeleteObject(corners);
    }
  }

  ~TabDragPreview() {
    if (thumbnail_) DwmUnregisterThumbnail(thumbnail_);
    if (window_) DestroyWindow(window_);
    image_.reset();
    if (gdiplus_) Gdiplus::GdiplusShutdown(gdiplus_);
  }

  void Move() const {
    POINT cursor{};
    if (window_ && GetCursorPos(&cursor)) {
      SetWindowPos(window_, HWND_TOPMOST, cursor.x + 15, cursor.y + 18,
                   0, 0, SWP_NOACTIVATE | SWP_NOSIZE | SWP_SHOWWINDOW);
    }
  }

  void SetLiveImage(HWND source, int top) {
    if (!window_ || !source || FAILED(DwmRegisterThumbnail(window_, source, &thumbnail_))) return;
    RECT client{};
    GetClientRect(source, &client);
    client.top = MulDiv(top, GetDpiForWindow(source), 96);
    const auto width = client.right;
    const auto height = client.bottom - client.top;
    if (width <= 0 || height <= 0) return;
    const auto fit = std::min(236.0 / width, 124.0 / height);
    const auto w = std::max(1L, static_cast<LONG>(width * fit));
    const auto h = std::max(1L, static_cast<LONG>(height * fit));
    const auto x = 8 + (236 - w) / 2;
    const auto y = 34 + (124 - h) / 2;
    DWM_THUMBNAIL_PROPERTIES properties{};
    properties.dwFlags = DWM_TNP_RECTDESTINATION | DWM_TNP_RECTSOURCE |
                         DWM_TNP_VISIBLE | DWM_TNP_SOURCECLIENTAREAONLY;
    properties.rcDestination = {x, y, x + w, y + h};
    properties.rcSource = client;
    properties.fVisible = TRUE;
    properties.fSourceClientAreaOnly = TRUE;
    DwmUpdateThumbnailProperties(thumbnail_, &properties);
  }

  void SetImage(const std::vector<uint8_t>& bytes) {
    if (!window_ || !gdiplus_ || bytes.empty() || bytes.size() > 4 * 1024 * 1024) return;
    Microsoft::WRL::ComPtr<IStream> next;
    if (FAILED(CreateStreamOnHGlobal(nullptr, TRUE, next.GetAddressOf()))) return;
    ULONG written = 0;
    LARGE_INTEGER start{};
    if (FAILED(next->Write(bytes.data(), static_cast<ULONG>(bytes.size()), &written)) ||
        written != bytes.size() || FAILED(next->Seek(start, STREAM_SEEK_SET, nullptr))) return;
    auto decoded = std::unique_ptr<Gdiplus::Image>(Gdiplus::Image::FromStream(next.Get()));
    if (!decoded || decoded->GetLastStatus() != Gdiplus::Ok ||
        !decoded->GetWidth() || !decoded->GetHeight()) return;
    image_ = std::move(decoded);
    stream_ = std::move(next);
    InvalidateRect(window_, nullptr, FALSE);
  }

  void SetBrowserImage(const std::string& encoded) {
    const auto decoded = CefBase64Decode(encoded);
    if (!decoded || decoded->GetSize() > 4 * 1024 * 1024) return;
    std::vector<uint8_t> bytes(decoded->GetSize());
    if (decoded->GetData(bytes.data(), bytes.size(), 0) == bytes.size()) SetImage(bytes);
  }

  const int32_t id;

 private:
  static LRESULT CALLBACK WindowProc(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
    if (message == WM_NCCREATE) {
      const auto* create = reinterpret_cast<const CREATESTRUCTW*>(lparam);
      SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    }
    if (message == WM_NCHITTEST) return HTTRANSPARENT;
    if (message == WM_PAINT) {
      auto* preview = reinterpret_cast<TabDragPreview*>(GetWindowLongPtrW(window, GWLP_USERDATA));
      PAINTSTRUCT paint{};
      const auto dc = BeginPaint(window, &paint);
      if (preview) preview->Paint(dc);
      EndPaint(window, &paint);
      return 0;
    }
    return DefWindowProcW(window, message, wparam, lparam);
  }

  void Paint(HDC dc) const {
    constexpr RECT background{0, 0, 252, 166};
    constexpr RECT body{8, 34, 244, 158};
    const auto brush = CreateSolidBrush(RGB(250, 245, 251));
    FillRect(dc, &background, brush);
    DeleteObject(brush);
    const auto paper = CreateSolidBrush(RGB(236, 228, 243));
    FillRect(dc, &body, paper);
    DeleteObject(paper);
    if (image_) {
      Gdiplus::Graphics graphics(dc);
      graphics.SetInterpolationMode(Gdiplus::InterpolationModeHighQualityBicubic);
      const auto fit = std::min(236.0 / image_->GetWidth(), 124.0 / image_->GetHeight());
      const auto width = std::max(1, static_cast<int>(image_->GetWidth() * fit));
      const auto height = std::max(1, static_cast<int>(image_->GetHeight() * fit));
      graphics.DrawImage(image_.get(), 8 + (236 - width) / 2, 34 + (124 - height) / 2,
                         width, height);
    }
    const auto old = SelectObject(dc, GetStockObject(DEFAULT_GUI_FONT));
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, RGB(63, 45, 77));
    RECT title{11, 0, 241, 34};
    DrawTextW(dc, title_.c_str(), -1, &title, DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS);
    SelectObject(dc, old);
  }

  std::wstring title_;
  HWND window_ = nullptr;
  HTHUMBNAIL thumbnail_ = nullptr;
  ULONG_PTR gdiplus_ = 0;
  Microsoft::WRL::ComPtr<IStream> stream_;
  std::unique_ptr<Gdiplus::Image> image_;
};

class FlutterWindow::DialogWindow final : public Win32Window {
 public:
  DialogWindow(FlutterWindow& owner, HWND parent, FlutterDesktopEngineRef engine,
               std::optional<int32_t> tab, bool dismiss_on_page_input)
      : owner_(owner), parent_(parent), engine_(engine), tab_(tab),
        dismiss_on_page_input_(dismiss_on_page_input) {}
  ~DialogWindow() override { Destroy(); }

  int64_t view_id() const {
    return FlutterDesktopViewControllerGetViewId(controller_);
  }
  HWND parent() const { return parent_; }
  std::optional<int32_t> tab() const { return tab_; }
  bool modal() const { return !tab_; }
  bool dismiss_on_page_input() const { return dismiss_on_page_input_; }

  void Activate() {
    SetActiveWindow(GetHandle());
    if (controller_) SetFocus(view_handle());
  }

  void RequestClose() {
    if (controller_ && owner_.dialog_channel_) {
      owner_.dialog_channel_->InvokeMethod(
          "closeRequested", std::make_unique<flutter::EncodableValue>(view_id()));
    }
  }

  void PresentWithTab(HWND parent, bool visible) {
    const auto bounds = owner_.DialogClientArea(parent, tab_);
    visible = visible && !IsRectEmpty(&bounds);
    if (!visible || parent != parent_) {
      if (barrier_) ShowWindow(barrier_, SW_HIDE);
      if (shadow_) ShowWindow(shadow_, SW_HIDE);
      if (IsWindowVisible(GetHandle())) ShowWindow(GetHandle(), SW_HIDE);
    }
    if (parent != parent_) {
      parent_ = parent;
      SetWindowLongPtrW(GetHandle(), GWLP_HWNDPARENT, reinterpret_cast<LONG_PTR>(parent_));
      if (barrier_) {
        SetWindowLongPtrW(barrier_, GWLP_HWNDPARENT, reinterpret_cast<LONG_PTR>(parent_));
      }
      if (shadow_) {
        SetWindowLongPtrW(shadow_, GWLP_HWNDPARENT, reinterpret_cast<LONG_PTR>(parent_));
      }
    }
    if (!visible || !ready_) return;
    Layout();
    // Autofocused fields must receive the first keystroke, but a background
    // download must never take focus from another application.
    if (!IsWindowVisible(GetHandle())) {
      const bool activate = !presented_ && GetForegroundWindow() == parent_;
      presented_ = true;
      ShowWindow(GetHandle(), SW_SHOWNOACTIVATE);
      if (activate) Activate();
    }
    if (barrier_) {
      RECT area{};
      GetWindowRect(GetHandle(), &area);
      SetWindowPos(barrier_, GetHandle(), area.left, area.top,
                   area.right - area.left, area.bottom - area.top,
                   SWP_NOACTIVATE | SWP_SHOWWINDOW);
    }
    UpdateCardShadow();
  }

  void Layout() {
    const HWND window = GetHandle();
    if (!window || IsIconic(parent_)) return;
    auto bounds = owner_.DialogClientArea(parent_, tab_);
    if (IsRectEmpty(&bounds)) return;
    MapWindowPoints(parent_, nullptr, reinterpret_cast<POINT*>(&bounds), 2);
    RECT current{};
    if (GetWindowRect(window, &current) && !EqualRect(&bounds, &current)) {
      SetWindowPos(window, nullptr, bounds.left, bounds.top,
                   bounds.right - bounds.left, bounds.bottom - bounds.top,
                   SWP_NOZORDER | SWP_NOACTIVATE);
      PositionShadow();
    }
  }

  bool ShowRegions(const flutter::EncodableList& regions, int64_t shadow_index) {
    const HWND window = GetHandle();
    if (!window || !IsWindow(parent_) || regions.empty() || regions.size() > 16) {
      return false;
    }
    HRGN clip = CreateRectRgn(0, 0, 0, 0);
    if (!clip) return false;
    RECT shadow_rect{};
    int shadow_radius = 0;
    for (size_t index = 0; index < regions.size(); ++index) {
      const auto* fields = std::get_if<flutter::EncodableList>(&regions[index]);
      if (!fields || fields->size() != 5) continue;
      int32_t rect[5]{};
      bool valid = true;
      for (size_t i = 0; i < fields->size(); ++i) {
        const auto* value = std::get_if<int32_t>(&(*fields)[i]);
        if (!value || *value < -32768 || *value > 32768) {
          valid = false;
          break;
        }
        rect[i] = *value;
      }
      if (!valid || rect[2] <= rect[0] || rect[3] <= rect[1]) continue;
      const auto diameter = std::clamp(rect[4], 0, 128) * 2;
      const HRGN part = diameter
          ? CreateRoundRectRgn(rect[0], rect[1], rect[2], rect[3], diameter, diameter)
          : CreateRectRgn(rect[0], rect[1], rect[2], rect[3]);
      if (part) {
        CombineRgn(clip, clip, part, RGN_OR);
        DeleteObject(part);
        if (static_cast<int64_t>(index) == shadow_index) {
          shadow_rect = {rect[0], rect[1], rect[2], rect[3]};
          shadow_radius = diameter / 2;
        }
      }
    }
    RECT bounds{};
    if (GetRgnBox(clip, &bounds) <= NULLREGION || !SetWindowRgn(window, clip, TRUE)) {
      DeleteObject(clip);
      return false;
    }
    card_bounds_ = shadow_rect;
    card_radius_ = shadow_radius;
    ready_ = true;
    if (!modal()) {
      owner_.SyncTabDialog(*this);
      return true;
    }
    if (!IsWindowVisible(window)) {
      disabled_parent_ = IsWindowEnabled(parent_) != FALSE;
      if (disabled_parent_) EnableWindow(parent_, FALSE);
      ShowWindow(window, SW_SHOW);
      Activate();
    }
    UpdateCardShadow();
    return true;
  }

 protected:
  bool OnCreate() override {
    const HWND window = GetHandle();
    SetWindowLongPtrW(window, GWLP_HWNDPARENT, reinterpret_cast<LONG_PTR>(parent_));
    SetWindowLongPtrW(window, GWL_STYLE, WS_POPUP | WS_CLIPCHILDREN);
    SetWindowLongPtrW(window, GWL_EXSTYLE, WS_EX_TOOLWINDOW);
    SetWindowPos(window, nullptr, 0, 0, 0, 0,
                 SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                     SWP_NOACTIVATE);
    Layout();
    const auto area = GetClientArea();
    const FlutterDesktopViewControllerProperties size{
        static_cast<int>(area.right), static_cast<int>(area.bottom)};
    controller_ = FlutterDesktopEngineCreateViewController(engine_, &size);
    if (!controller_) return false;
    SetChildContent(view_handle(), /*focus=*/false);
    if (tab_) {
      // CEF can dispatch a click outside the runner's message loop. Keep the
      // tab's hit-test surface below the card and above the live browser.
      // A layered window with alpha zero would also pass through mouse input.
      barrier_ = CreateWindowExW(
          WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED, L"STATIC", nullptr,
          WS_POPUP | SS_BLACKRECT | SS_NOTIFY, 0, 0, 0, 0, parent_, nullptr,
          GetModuleHandleW(nullptr), nullptr);
      if (!barrier_ || !SetLayeredWindowAttributes(barrier_, 0, 1, LWA_ALPHA) ||
          !SetWindowSubclass(barrier_, BarrierProc, 1, reinterpret_cast<DWORD_PTR>(this))) {
        return false;
      }
    }
    return true;
  }

  void OnDestroy() override {
    if (const HWND barrier = std::exchange(barrier_, nullptr)) {
      DestroyWindow(barrier);
    }
    if (const HWND shadow = std::exchange(shadow_, nullptr)) {
      DestroyWindow(shadow);
    }
    const auto controller = std::exchange(controller_, nullptr);
    if (!controller) return;
    const auto id = FlutterDesktopViewControllerGetViewId(controller);
    const bool restore_focus = GetForegroundWindow() == GetHandle();
    if (disabled_parent_ && IsWindow(parent_)) {
      EnableWindow(parent_, TRUE);
      if (restore_focus) SetActiveWindow(parent_);
    }
    FlutterDesktopViewControllerDestroy(controller);
    if (owner_.dialog_channel_) {
      owner_.dialog_channel_->InvokeMethod(
          "closed", std::make_unique<flutter::EncodableValue>(id));
    }
  }

  void OnDisplayMetricsChanged() override {
    if (tab_) owner_.SyncTabDialog(*this);
    else Layout();
    owner_.LayoutOwnedDialogs(GetHandle());
  }

  LRESULT MessageHandler(HWND window, UINT message, WPARAM wparam,
                         LPARAM lparam) noexcept override {
    if (message == WM_ACTIVATE && LOWORD(wparam) != WA_INACTIVE &&
        owner_.ActivateOwnedDialog(window)) return 0;
    if (message == WM_CLOSE) {
      RequestClose();
      return 0;
    }
    if (controller_ && message != WM_DESTROY) {
      LRESULT handled;
      if (FlutterDesktopViewControllerHandleTopLevelWindowProc(
              controller_, window, message, wparam, lparam, &handled)) return handled;
    }
    const auto result = Win32Window::MessageHandler(window, message, wparam, lparam);
    if (message == WM_WINDOWPOSCHANGED) owner_.LayoutOwnedDialogs(window);
    return result;
  }

 private:
  static LRESULT CALLBACK BarrierProc(HWND window, UINT message, WPARAM wparam,
                                      LPARAM lparam, UINT_PTR id, DWORD_PTR data) {
    auto* dialog = reinterpret_cast<DialogWindow*>(data);
    switch (message) {
      case WM_MOUSEACTIVATE:
        return MA_NOACTIVATE;
      case WM_LBUTTONDOWN:
      case WM_RBUTTONDOWN:
      case WM_MBUTTONDOWN:
        SetCapture(window);
        return 0;
      case WM_LBUTTONUP:
      case WM_RBUTTONUP:
      case WM_MBUTTONUP:
        if (GetCapture() == window) {
          ReleaseCapture();
          if (dialog->dismiss_on_page_input()) dialog->RequestClose();
          else dialog->Activate();
        }
        return 0;
      case WM_NCDESTROY:
        RemoveWindowSubclass(window, BarrierProc, id);
        break;
    }
    return DefSubclassProc(window, message, wparam, lparam);
  }

  void UpdateCardShadow() {
    if (IsRectEmpty(&card_bounds_)) {
      if (shadow_) ShowWindow(shadow_, SW_HIDE);
    } else {
      UpdateShadow(card_bounds_, card_radius_);
    }
  }

  void PositionShadow() {
    if (!shadow_ || shadow_size_.cx == 0 || !IsWindowVisible(shadow_)) return;
    POINT origin{shadow_rect_.left - shadow_padding_,
                 shadow_rect_.top - shadow_padding_};
    ClientToScreen(GetHandle(), &origin);
    SetWindowPos(shadow_, GetHandle(), origin.x, origin.y, 0, 0,
                 SWP_NOSIZE | SWP_NOACTIVATE);
  }

  void UpdateShadow(const RECT& rect, int radius) {
    // The Flutter view is clipped to the dialog and its menus. A layered
    // sibling lets the shadow extend over the owner without taking input.
    if (!shadow_) {
      shadow_ = CreateWindowExW(
          WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TRANSPARENT | WS_EX_LAYERED,
          L"STATIC", nullptr, WS_POPUP, 0, 0, 0, 0, parent_, nullptr,
          GetModuleHandleW(nullptr), nullptr);
      if (!shadow_) return;
    }
    shadow_rect_ = rect;
    const int padding = MulDiv(24, GetDpiForWindow(GetHandle()), 96);
    const SIZE size{rect.right - rect.left + padding * 2,
                    rect.bottom - rect.top + padding * 2};
    if (shadow_size_.cx != size.cx || shadow_size_.cy != size.cy ||
        shadow_padding_ != padding || shadow_radius_ != radius) {
      if (!RenderShadow(size, padding, radius)) {
        ShowWindow(shadow_, SW_HIDE);
        return;
      }
      shadow_size_ = size;
      shadow_padding_ = padding;
      shadow_radius_ = radius;
    }
    POINT origin{rect.left - padding, rect.top - padding};
    ClientToScreen(GetHandle(), &origin);
    SetWindowPos(shadow_, GetHandle(), origin.x, origin.y, 0, 0,
                 SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
  }

  bool RenderShadow(SIZE size, int padding, int radius) {
    if (padding <= 0) return false;
    const HDC dc = CreateCompatibleDC(nullptr);
    if (!dc) return false;
    BITMAPINFO info{};
    info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
    info.bmiHeader.biWidth = size.cx;
    info.bmiHeader.biHeight = -size.cy;
    info.bmiHeader.biPlanes = 1;
    info.bmiHeader.biBitCount = 32;
    info.bmiHeader.biCompression = BI_RGB;
    void* bits = nullptr;
    const HBITMAP bitmap = CreateDIBSection(dc, &info, DIB_RGB_COLORS,
                                            &bits, nullptr, 0);
    bool rendered = false;
    if (bitmap && bits) {
      const HGDIOBJ previous = SelectObject(dc, bitmap);
      auto* pixel = static_cast<uint32_t*>(bits);
      const double half_width = size.cx / 2.0;
      const double half_height = size.cy / 2.0;
      const double spread = padding * 0.75;
      for (int y = 0; y < size.cy; ++y) {
        const double dy = std::abs(y + 0.5 - half_height - padding / 4.0) -
                          (half_height - padding - radius);
        for (int x = 0; x < size.cx; ++x) {
          const double dx = std::abs(x + 0.5 - half_width) -
                            (half_width - padding - radius);
          const double distance =
              std::hypot(std::max(dx, 0.0), std::max(dy, 0.0)) +
              std::min(std::max(dx, dy), 0.0) - radius;
          const double fade = std::clamp(1.0 - distance / spread, 0.0, 1.0);
          *pixel++ = static_cast<uint32_t>(72 * fade * fade) << 24;
        }
      }
      POINT source{};
      BLENDFUNCTION blend{AC_SRC_OVER, 0, 255, AC_SRC_ALPHA};
      rendered = UpdateLayeredWindow(shadow_, nullptr, nullptr, &size, dc,
                                     &source, 0, &blend, ULW_ALPHA) != FALSE;
      SelectObject(dc, previous);
    }
    if (bitmap) DeleteObject(bitmap);
    DeleteDC(dc);
    return rendered;
  }

  HWND view_handle() const {
    return FlutterDesktopViewGetHWND(FlutterDesktopViewControllerGetView(controller_));
  }

  FlutterWindow& owner_;
  HWND parent_;
  FlutterDesktopEngineRef engine_;
  const std::optional<int32_t> tab_;
  const bool dismiss_on_page_input_;
  FlutterDesktopViewControllerRef controller_ = nullptr;
  bool disabled_parent_ = false;
  bool ready_ = false;
  bool presented_ = false;
  HWND barrier_ = nullptr;
  RECT card_bounds_{};
  int card_radius_ = 0;
  HWND shadow_ = nullptr;
  RECT shadow_rect_{};
  SIZE shadow_size_{};
  int shadow_padding_ = 0;
  int shadow_radius_ = 0;
};

class FlutterWindow::DetachedBrowserWindow final : public Win32Window {
 public:
  DetachedBrowserWindow(FlutterWindow& owner, FlutterDesktopEngineRef engine,
                        bool mini)
      : cast_mini(mini), owner_(owner), engine_(engine) {}
  ~DetachedBrowserWindow() override { Destroy(); }

  int64_t view_id() const { return FlutterDesktopViewControllerGetViewId(controller_); }
  HWND view_handle() const {
    return FlutterDesktopViewGetHWND(FlutterDesktopViewControllerGetView(controller_));
  }
  int32_t active_tab = -2;
  int browser_top = 88;
  int browser_right = 0;
  bool quick_transfer_drop = false;
  HWND menu_pane = nullptr;
  bool fullscreen = false;
  const bool cast_mini;
  bool hidden_for_cast = false;

  void SetFullscreen(bool enter) {
    const auto handle = GetHandle();
    if (!handle || enter == fullscreen) return;
    if (enter) {
      MONITORINFO monitor{sizeof(monitor)};
      if (!GetMonitorInfoW(MonitorFromWindow(handle, MONITOR_DEFAULTTONEAREST),
                           &monitor) ||
          !GetWindowPlacement(handle, &windowed_placement_)) return;
      windowed_style_ = GetWindowLongPtrW(handle, GWL_STYLE);
      fullscreen = true;
      SetWindowLongPtrW(handle, GWL_STYLE,
          (windowed_style_ & ~static_cast<LONG_PTR>(WS_OVERLAPPEDWINDOW | WS_MAXIMIZE)) |
          WS_POPUP);
      const auto& bounds = monitor.rcMonitor;
      if (!SetWindowPos(handle, HWND_TOP, bounds.left, bounds.top,
                       bounds.right - bounds.left, bounds.bottom - bounds.top,
                       SWP_FRAMECHANGED | SWP_NOACTIVATE)) {
        SetFullscreen(false);
      }
    } else {
      fullscreen = false;
      SetWindowLongPtrW(handle, GWL_STYLE, windowed_style_);
      SetWindowPlacement(handle, &windowed_placement_);
      SetWindowPos(handle, nullptr, 0, 0, 0, 0,
                   SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                   SWP_FRAMECHANGED | SWP_NOACTIVATE);
    }
    owner_.LayoutDetachedTab(active_tab);
    if (owner_.browser_channel_) {
      owner_.browser_channel_->InvokeMethod("detachedFullscreen",
          std::make_unique<flutter::EncodableValue>(flutter::EncodableMap{
              {flutter::EncodableValue("viewId"), flutter::EncodableValue(view_id())},
              {flutter::EncodableValue("enabled"), flutter::EncodableValue(fullscreen)},
          }));
    }
  }

 protected:
  bool OnCreate() override {
    const auto area = GetClientArea();
    const FlutterDesktopViewControllerProperties size{
        static_cast<int>(area.right), static_cast<int>(area.bottom)};
    controller_ = FlutterDesktopEngineCreateViewController(engine_, &size);
    if (!controller_) return false;
    SetChildContent(view_handle());
    DragAcceptFiles(GetHandle(), !cast_mini);
    SetPropW(GetHandle(), kDetachedBrowserWindow, reinterpret_cast<HANDLE>(this));
    SetWindowSubclass(view_handle(), FlutterViewSubclass, kFlutterViewSubclass, TRUE);
    SetWindowPos(GetHandle(), nullptr, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE |
                     SWP_FRAMECHANGED);
    return true;
  }

  void OnDestroy() override {
    RemovePropW(GetHandle(), kDetachedBrowserWindow);
    // Destroying the Flutter child can synchronously send messages to this host.
    // The controller's view has already been cleared when those messages arrive.
    if (const auto controller = std::exchange(controller_, nullptr)) {
      FlutterDesktopViewControllerDestroy(controller);
    }
  }

  void OnDisplayMetricsChanged() override {
    owner_.RefreshBrowserDisplay(GetHandle(), active_tab);
  }

  LRESULT MessageHandler(HWND hwnd, UINT message, WPARAM wparam,
                         LPARAM lparam) noexcept override {
    if (message == WM_ACTIVATE && LOWORD(wparam) != WA_INACTIVE &&
        owner_.ActivateOwnedDialog(hwnd)) return 0;
    if (message == WM_CLOSE) {
      if (controller_ && !closing_ && owner_.browser_channel_) {
        closing_ = true;
        owner_.browser_channel_->InvokeMethod("detachedWindowCloseRequested",
            std::make_unique<flutter::EncodableValue>(view_id()));
      }
      return 0;
    }
    if (message == WM_GETMINMAXINFO && cast_mini) {
      auto* limits = reinterpret_cast<MINMAXINFO*>(lparam);
      const auto dpi = GetDpiForWindow(hwnd);
      limits->ptMinTrackSize = {MulDiv(332, dpi, 96), MulDiv(300, dpi, 96)};
      return 0;
    }
    if (message == WM_NCCALCSIZE || message == WM_GETMINMAXINFO) {
      return owner_.MessageHandler(hwnd, message, wparam, lparam);
    }
    if (message == WM_NCHITTEST) return fullscreen ? HTCLIENT : FrameHit(hwnd, lparam);
    if (message == WM_DROPFILES) {
      return owner_.HandleDroppedFiles(hwnd, reinterpret_cast<HDROP>(wparam), this);
    }
    if (message == kBrowserShortcut && controller_ && owner_.browser_channel_) {
      if (wparam == 'L') SetFocus(view_handle());
      owner_.browser_channel_->InvokeMethod("shortcut",
          std::make_unique<flutter::EncodableValue>(flutter::EncodableMap{
              {flutter::EncodableValue("key"), flutter::EncodableValue(static_cast<int>(wparam))},
              {flutter::EncodableValue("newTab"), flutter::EncodableValue(lparam != 0)},
              {flutter::EncodableValue("viewId"), flutter::EncodableValue(view_id())},
          }));
      return 0;
    }
    if (controller_ && message != WM_DESTROY) {
      LRESULT handled;
      if (FlutterDesktopViewControllerHandleTopLevelWindowProc(
              controller_, hwnd, message, wparam, lparam, &handled)) return handled;
    }
    const auto value = Win32Window::MessageHandler(hwnd, message, wparam, lparam);
    if (message == WM_SIZE) owner_.LayoutDetachedTab(active_tab);
    if (message == WM_WINDOWPOSCHANGED) owner_.LayoutOwnedDialogs(hwnd);
    return value;
  }

 private:
  FlutterWindow& owner_;
  WINDOWPLACEMENT windowed_placement_{sizeof(WINDOWPLACEMENT)};
  LONG_PTR windowed_style_ = 0;
  FlutterDesktopEngineRef engine_;
  FlutterDesktopViewControllerRef controller_ = nullptr;
  bool closing_ = false;
};

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             bool start_maximized, bool private_window)
    : project_(project), start_maximized_(start_maximized),
      private_window_(private_window) {
  DWORD dock = 0;
  DWORD size = sizeof(dock);
  if (RegGetValueW(HKEY_CURRENT_USER, kBrowserSettingsKey, kDevToolsDockValue,
                   RRF_RT_REG_DWORD, nullptr, &dock, &size) == ERROR_SUCCESS &&
      size == sizeof(dock) && dock <= static_cast<DWORD>(DevToolsDock::window)) {
    devtools_dock_ = static_cast<DevToolsDock>(dock);
  }
}

FlutterWindow::~FlutterWindow() {}

void FlutterWindow::CaptureTabPreview(int32_t id, bool dragging) {
  const auto found = browser_tabs_.find(id);
  if (found == browser_tabs_.end()) return;
  auto& tab = found->second;
  const auto frame = GetLiveBrowserMainFrame(tab.browser);
  if (!frame) return;
  const auto url = frame->GetURL().ToString();
  if (url.empty() || url == "about:blank" ||
      (!dragging && tab.browser->IsLoading())) return;
  const auto now = GetTickCount64();
  if (!dragging && tab.preview_requested && now - tab.preview_requested < 1000) return;
  tab.preview_requested = now;
  auto host = tab.browser->GetHost();
  const auto browser_id = tab.browser->GetIdentifier();
  tab.preview_registration = lightly::TabScreenshotObserver::Capture(
      host, 45,
      [this, id, browser_id, url,
       lifetime = std::weak_ptr<int>(browser_lifetime_)](std::string image) {
        if (lifetime.expired() || image.empty()) return;
        const auto current = browser_tabs_.find(id);
        if (current == browser_tabs_.end() ||
            current->second.browser->GetIdentifier() != browser_id) return;
        const auto frame = GetLiveBrowserMainFrame(current->second.browser);
        if (!frame || frame->GetURL().ToString() != url) return;
        current->second.preview_url = url;
        current->second.preview_image = std::move(image);
        if (tab_drag_preview_ && tab_drag_preview_->id == id) {
          tab_drag_preview_->SetBrowserImage(current->second.preview_image);
        }
      });
}

void FlutterWindow::ClearTabPreviewRegion() {
  bookmark_menu_visible_ = false;
  const auto window = preview_clipped_window_;
  preview_clipped_window_ = nullptr;
  if (window && IsWindow(window)) SetWindowRgn(window, nullptr, TRUE);
  const auto tools = std::exchange(preview_clipped_tools_window_, nullptr);
  if (tools && IsWindow(tools)) SetWindowRgn(tools, nullptr, TRUE);
  const auto splitter = std::exchange(preview_clipped_splitter_, nullptr);
  if (splitter && IsWindow(splitter)) SetWindowRgn(splitter, nullptr, TRUE);
}

bool FlutterWindow::DismissBrowserPopupForInput(const MSG& message) {
  if (browser_channel_ &&
      (message.message == WM_LBUTTONDOWN || message.message == WM_RBUTTONDOWN ||
       message.message == WM_MBUTTONDOWN ||
       (message.message == WM_KEYDOWN && message.wParam == VK_ESCAPE))) {
    for (const auto& [view, dialog] : dialog_windows_) {
      if (!dialog->tab() || !IsWindowVisible(dialog->GetHandle())) continue;
      const auto tab = browser_tabs_.find(*dialog->tab());
      if (tab == browser_tabs_.end()) continue;
      const auto pane = tab->second.browser->GetHost()->GetWindowHandle();
      if (pane && (message.hwnd == pane || IsChild(pane, message.hwnd))) {
        // A non-dismissible dialog still blocks clicks on the page beneath it.
        if (dialog->dismiss_on_page_input()) dialog->RequestClose();
        else dialog->Activate();
        return true;
      }
    }
    for (const auto& [view, window] : detached_windows_) {
      if (!window->menu_pane ||
          (message.hwnd != window->menu_pane && !IsChild(window->menu_pane, message.hwnd))) continue;
      browser_channel_->InvokeMethod("dismissBookmarkMenus",
          std::make_unique<flutter::EncodableValue>(view));
      return true;
    }
  }
  if (!bookmark_menu_visible_ || !preview_clipped_window_ || !browser_channel_) return false;
  if (message.hwnd != preview_clipped_window_ &&
      !IsChild(preview_clipped_window_, message.hwnd) &&
      message.hwnd != preview_clipped_tools_window_ &&
      !IsChild(preview_clipped_tools_window_, message.hwnd) &&
      message.hwnd != preview_clipped_splitter_) return false;
  if (message.message != WM_LBUTTONDOWN && message.message != WM_RBUTTONDOWN &&
      message.message != WM_MBUTTONDOWN &&
      !(message.message == WM_KEYDOWN && message.wParam == VK_ESCAPE)) return false;
  // Flutter clears the cutout once the menu is removed.
  bookmark_menu_visible_ = false;
  browser_channel_->InvokeMethod("dismissBookmarkMenus", nullptr);
  return true;
}

bool FlutterWindow::ApplyBrowserCutouts(
    HWND window, HWND parent, const std::vector<BrowserCutout>& cutouts) {
  RECT area{};
  if (!GetWindowRect(window, &area)) return false;
  POINT origin{area.left, area.top};
  ScreenToClient(parent, &origin);
  const auto dpi = GetDpiForWindow(parent);
  auto region = CreateRectRgn(0, 0, area.right - area.left, area.bottom - area.top);
  bool valid = region != nullptr;
  for (const auto& [bounds, corner_diameter] : cutouts) {
    if (!valid) break;
    const int diameter = MulDiv(corner_diameter, dpi, 96);
    auto clip = CreateRoundRectRgn(
        MulDiv(bounds.left, dpi, 96) - origin.x,
        MulDiv(bounds.top, dpi, 96) - origin.y,
        MulDiv(bounds.right, dpi, 96) - origin.x,
        MulDiv(bounds.bottom, dpi, 96) - origin.y, diameter, diameter);
    valid = clip && CombineRgn(region, region, clip, RGN_DIFF) != ERROR;
    if (clip) DeleteObject(clip);
  }
  const bool had_cursor = valid && lightly::CursorOverWindow(window);
  const bool applied = valid && SetWindowRgn(window, region, TRUE);
  if (!applied && region) DeleteObject(region);
  if (applied && had_cursor) lightly::RestoreFlutterCursor(parent);
  return applied;
}

bool FlutterWindow::SetTabPreviewRegion(const std::vector<BrowserCutout>& cutouts) {
  const auto active = browser_tabs_.find(active_browser_tab_);
  if (cutouts.empty() || active == browser_tabs_.end() ||
      active->second.site_panel == SitePanel::parked || !active->second.failed_url.empty()) {
    ClearTabPreviewRegion();
    return true;
  }
  const HWND child = active->second.browser->GetHost()->GetWindowHandle();
  if (preview_clipped_window_ != child) ClearTabPreviewRegion();
  const auto apply = [&](HWND window, HWND& clipped) {
    if (!ApplyBrowserCutouts(window, GetHandle(), cutouts)) return false;
    clipped = window;
    return true;
  };
  const bool applied = apply(child, preview_clipped_window_);
  if (docked_devtools_ && docked_devtools_tab_ == active_browser_tab_ &&
      devtools_dock_ != DevToolsDock::window) {
    apply(docked_devtools_->GetHost()->GetWindowHandle(),
          preview_clipped_tools_window_);
    if (devtools_splitter_) apply(devtools_splitter_, preview_clipped_splitter_);
  }
  return applied;
}

void FlutterWindow::ConfigureDevToolsPopup(int32_t id, CefWindowInfo& info,
                                           CefRefPtr<CefClient>& client) {
  const auto generation = ++devtools_generation_;
  docked_devtools_tab_ = id;
  devtools_menu_installed_ = false;
  const auto lifetime = std::weak_ptr<int>(browser_lifetime_);
  const auto area = GetClientArea();
  info.SetAsChild(GetHandle(), CefRect(area.right, area.bottom, 1, 1));
  info.style &= ~WS_VISIBLE;
  client = new DockedDevToolsClient(
      [this, generation, lifetime](
          CefRefPtr<CefBrowser> tools) {
        if (lifetime.expired()) return;
        if (generation != devtools_generation_) {
          if (tools) tools->GetHost()->CloseBrowser(true);
          return;
        }
        docked_devtools_ = tools;
        if (!tools) {
          docked_devtools_tab_ = -1;
          SendDevToolsSplitter();
          if (devtools_floating_window_) ShowWindow(devtools_floating_window_, SW_HIDE);
          ClearTabPreviewRegion();
        } else if (devtools_dock_ == DevToolsDock::window &&
                   !SetDevToolsFloating(true)) {
          devtools_dock_ = DevToolsDock::right;
        }
        LayoutBrowserTab();
        SendDevToolsState();
      },
      [this, id, generation, lifetime](const std::string& command) {
        if (lifetime.expired() || generation != devtools_generation_ ||
            id != active_browser_tab_ || !docked_devtools_) return;
        if (command == "ready") {
          devtools_menu_installed_ = true;
          SendDevToolsState();
          return;
        }
        if (!devtools_menu_installed_) return;
        if (command == "close") {
          CloseDockedDevTools();
          LayoutBrowserTab();
          return;
        }
        if (command == "deviceToggle") {
          const auto current = browser_tabs_.find(id);
          if (current == browser_tabs_.end()) return;
          auto& tab = current->second;
          using Device = BrowserTab::Device;
          const auto device =
              tab.device == Device::desktop ? Device::portrait : Device::desktop;
          SetMobilePreview(id, tab, device);
          return;
        }
        if (command == "right") ChangeDevToolsDock(DevToolsDock::right);
        if (command == "left") ChangeDevToolsDock(DevToolsDock::left);
        if (command == "bottom") ChangeDevToolsDock(DevToolsDock::bottom);
        if (command == "window") ChangeDevToolsDock(DevToolsDock::window);
      });
}

void FlutterWindow::CloseDockedDevTools() {
  ++devtools_generation_;
  docked_devtools_tab_ = -1;
  devtools_menu_installed_ = false;
  SendDevToolsSplitter();
  if (auto tools = std::exchange(docked_devtools_, nullptr)) {
    ShowWindow(tools->GetHost()->GetWindowHandle(), SW_HIDE);
    tools->GetHost()->CloseBrowser(true);
    SendDevToolsState();
  }
  if (devtools_splitter_) {
    devtools_splitter_hovered_ = false;
    if (GetCapture() == devtools_splitter_) ReleaseCapture();
    ShowWindow(devtools_splitter_, SW_HIDE);
  }
  if (devtools_floating_window_) ShowWindow(devtools_floating_window_, SW_HIDE);
}

void FlutterWindow::SendDevToolsSplitter() {
  if (!browser_channel_ || !browser_lifetime_) return;
  using flutter::EncodableMap;
  using flutter::EncodableValue;
  const bool visible = docked_devtools_tab_ >= 0 && docked_devtools_ &&
      devtools_splitter_ && devtools_dock_ != DevToolsDock::window;
  const double scale = 96.0 / GetDpiForWindow(GetHandle());
  const auto& bounds = devtools_splitter_bounds_;
  browser_channel_->InvokeMethod("devtoolsSplitter",
      std::make_unique<EncodableValue>(EncodableMap{
          {EncodableValue("id"), EncodableValue(visible ? docked_devtools_tab_ : -1)},
          {EncodableValue("left"), EncodableValue(bounds.left * scale)},
          {EncodableValue("top"), EncodableValue(bounds.top * scale)},
          {EncodableValue("width"), EncodableValue((bounds.right - bounds.left) * scale)},
          {EncodableValue("height"), EncodableValue((bounds.bottom - bounds.top) * scale)},
          {EncodableValue("horizontal"), EncodableValue(devtools_dock_ == DevToolsDock::bottom)},
          {EncodableValue("active"), EncodableValue(devtools_splitter_hovered_ ||
                                                    GetCapture() == devtools_splitter_)},
      }));
}

void FlutterWindow::SendDevToolsState() {
  if (!browser_channel_ || !browser_lifetime_) return;
  using flutter::EncodableMap;
  using flutter::EncodableValue;
  const char* dock = devtools_dock_ == DevToolsDock::bottom ? "bottom" :
                     devtools_dock_ == DevToolsDock::left ? "left" :
                     devtools_dock_ == DevToolsDock::window ? "window" : "right";
  if (docked_devtools_ && devtools_menu_installed_) {
    const auto tab = browser_tabs_.find(docked_devtools_tab_);
    using Device = BrowserTab::Device;
    const auto device = tab == browser_tabs_.end() ? Device::desktop : tab->second.device;
    const char* mode = device == Device::portrait ? "portrait" :
                       device == Device::landscape ? "landscape" : "desktop";
    EvaluateDevToolsFrontend(
        docked_devtools_, std::string("globalThis.clearDownloadDockSide = '") + dock +
        "'; globalThis.clearDownloadDeviceMode = '" + mode +
        "'; globalThis.clearDownloadSyncDeviceToolbar?.();");
  }
  browser_channel_->InvokeMethod("devtoolsState",
      std::make_unique<EncodableValue>(EncodableMap{
          {EncodableValue("id"), EncodableValue(docked_devtools_tab_)},
      }));
}

bool FlutterWindow::ChangeDevToolsDock(DevToolsDock dock) {
  if (devtools_dock_ == dock) return true;
  const auto previous = devtools_dock_;
  devtools_dock_ = dock;
  ClearTabPreviewRegion();
  if (!SetDevToolsFloating(dock == DevToolsDock::window)) {
    devtools_dock_ = previous;
    return false;
  }
  const DWORD preference = static_cast<DWORD>(dock);
  RegSetKeyValueW(HKEY_CURRENT_USER, kBrowserSettingsKey, kDevToolsDockValue,
                  REG_DWORD, &preference, sizeof(preference));
  LayoutBrowserTab();
  if (docked_devtools_) SendDevToolsState();
  return true;
}

namespace {
int DevToolsSplitterHitSize(UINT dpi) {
  return MulDiv(6, dpi, 96);
}

int DevToolsPageExtent(int available, double fraction, UINT dpi) {
  const int minimum = std::min(available / 3, MulDiv(180, dpi, 96));
  return std::clamp(static_cast<int>(available * fraction), minimum,
                    available - minimum);
}

void PositionBrowserPane(HWND window, const RECT& bounds) {
  const bool had_cursor = lightly::CursorOverWindow(window);
  SetWindowPos(window, HWND_TOP, bounds.left, bounds.top,
               bounds.right - bounds.left, bounds.bottom - bounds.top,
               SWP_NOACTIVATE | SWP_SHOWWINDOW);
  if (had_cursor) lightly::RestoreFlutterCursor(GetParent(window));
}
}  // namespace

LRESULT CALLBACK FlutterWindow::DevToolsSplitterProc(
    HWND window, UINT message, WPARAM wparam, LPARAM lparam,
    UINT_PTR subclass_id, DWORD_PTR data) {
  auto* self = reinterpret_cast<FlutterWindow*>(data);
  const bool horizontal = self->devtools_dock_ == DevToolsDock::bottom;
  const bool left = self->devtools_dock_ == DevToolsDock::left;
  switch (message) {
    case WM_SETCURSOR:
      SetCursor(LoadCursorW(nullptr, horizontal ? IDC_SIZENS : IDC_SIZEWE));
      return TRUE;
    case WM_LBUTTONDOWN:
      self->devtools_drag_offset_ = horizontal ? GET_Y_LPARAM(lparam)
                                                : GET_X_LPARAM(lparam);
      SetCapture(window);
      InvalidateRect(window, nullptr, FALSE);
      self->SendDevToolsSplitter();
      return 0;
    case WM_MOUSEMOVE:
      if (!self->devtools_splitter_hovered_) {
        TRACKMOUSEEVENT track{sizeof(track), TME_LEAVE, window, 0};
        self->devtools_splitter_hovered_ = TrackMouseEvent(&track) != FALSE;
        InvalidateRect(window, nullptr, FALSE);
        self->SendDevToolsSplitter();
      }
      if (GetCapture() == window) {
        POINT cursor{};
        GetCursorPos(&cursor);
        ScreenToClient(self->GetHandle(), &cursor);
        const auto area = self->GetClientArea();
        const auto dpi = GetDpiForWindow(self->GetHandle());
        const int top = self->BrowserContentTop();
        const int extent = horizontal ? area.bottom - top :
            area.right - MulDiv(self->quick_transfer_right_, dpi, 96);
        const int available = extent - DevToolsSplitterHitSize(dpi);
        const int pointer = horizontal ? cursor.y - top : cursor.x;
        if (available > 0) {
          auto& split = horizontal ? self->devtools_bottom_split_ :
                        left ? self->devtools_left_split_ : self->devtools_right_split_;
          const int position = pointer - self->devtools_drag_offset_;
          split = std::clamp(
              (left ? available - position : position) /
                  static_cast<double>(available),
              0.0, 1.0);
          self->LayoutBrowserTab();
        }
        return 0;
      }
      break;
    case WM_MOUSELEAVE:
      self->devtools_splitter_hovered_ = false;
      InvalidateRect(window, nullptr, FALSE);
      self->SendDevToolsSplitter();
      return 0;
    case WM_CAPTURECHANGED:
      InvalidateRect(window, nullptr, FALSE);
      self->SendDevToolsSplitter();
      break;
    case WM_LBUTTONUP:
      if (GetCapture() == window) ReleaseCapture();
      return 0;
    case WM_PAINT: {
      PAINTSTRUCT paint{};
      const auto dc = BeginPaint(window, &paint);
      RECT bounds{};
      GetClientRect(window, &bounds);
      const bool active = self->devtools_splitter_hovered_ || GetCapture() == window;
      const auto background = CreateSolidBrush(
          active ? RGB(251, 224, 229) : RGB(247, 244, 248));
      FillRect(dc, &bounds, background);
      DeleteObject(background);
      const LONG x = bounds.right / 2;
      const LONG y = bounds.bottom / 2;
      const RECT line = horizontal ? RECT{0, y, bounds.right, y + 1}
                                   : RECT{x, 0, x + 1, bounds.bottom};
      const auto red = CreateSolidBrush(RGB(193, 31, 49));
      FillRect(dc, &line, red);
      if (active) {
        const LONG grip = MulDiv(14, GetDpiForWindow(window), 96);
        const RECT handle = horizontal ? RECT{x - grip, y - 1, x + grip, y + 2}
                                       : RECT{x - 1, y - grip, x + 2, y + grip};
        FillRect(dc, &handle, red);
      }
      DeleteObject(red);
      EndPaint(window, &paint);
      return 0;
    }
    case WM_NCDESTROY:
      RemoveWindowSubclass(window, DevToolsSplitterProc, subclass_id);
      if (self->devtools_splitter_ == window) self->devtools_splitter_ = nullptr;
      break;
  }
  return DefSubclassProc(window, message, wparam, lparam);
}

void FlutterWindow::LayoutDevTools(RECT& page) {
  const UINT dpi = GetDpiForWindow(GetHandle());
  const bool bottom = devtools_dock_ == DevToolsDock::bottom;
  const int extent = bottom ? page.bottom - page.top : page.right;
  const int gap = std::min(DevToolsSplitterHitSize(dpi), extent);
  const int available = extent - gap;
  RECT tools = page;
  RECT splitter = page;
  if (bottom) {
    page.bottom = splitter.top = page.top +
        DevToolsPageExtent(available, devtools_bottom_split_, dpi);
    tools.top = splitter.bottom = splitter.top + gap;
  } else if (devtools_dock_ == DevToolsDock::left) {
    tools.right = splitter.left = available -
        DevToolsPageExtent(available, devtools_left_split_, dpi);
    page.left = splitter.right = splitter.left + gap;
  } else {
    page.right = splitter.left = DevToolsPageExtent(available, devtools_right_split_, dpi);
    tools.left = splitter.right = splitter.left + gap;
  }
  PositionBrowserPane(docked_devtools_->GetHost()->GetWindowHandle(), tools);
  if (!devtools_splitter_) {
    devtools_splitter_ = CreateWindowExW(0, L"STATIC", nullptr,
        WS_CHILD | WS_CLIPSIBLINGS | SS_NOTIFY, 0, 0, 0, 0, GetHandle(),
        nullptr, GetModuleHandleW(nullptr), nullptr);
    if (devtools_splitter_) {
      if (!SetWindowSubclass(devtools_splitter_, DevToolsSplitterProc, 1,
                             reinterpret_cast<DWORD_PTR>(this))) {
        DestroyWindow(std::exchange(devtools_splitter_, nullptr));
      }
    }
  }
  if (devtools_splitter_) {
    devtools_splitter_bounds_ = splitter;
    PositionBrowserPane(devtools_splitter_, splitter);
    InvalidateRect(devtools_splitter_, nullptr, FALSE);
    SendDevToolsSplitter();
  }
}

LRESULT CALLBACK FlutterWindow::DevToolsFloatingProc(
    HWND window, UINT message, WPARAM wparam, LPARAM lparam,
    UINT_PTR subclass_id, DWORD_PTR data) {
  auto* self = reinterpret_cast<FlutterWindow*>(data);
  switch (message) {
    case WM_SIZE:
      if (wparam != SIZE_MINIMIZED && self->docked_devtools_ &&
          self->devtools_dock_ == DevToolsDock::window) {
        RECT area{};
        GetClientRect(window, &area);
        PositionBrowserPane(self->docked_devtools_->GetHost()->GetWindowHandle(), area);
      }
      break;
    case WM_CLOSE:
      self->CloseDockedDevTools();
      self->LayoutBrowserTab();
      return 0;
    case kBrowserShortcut:
      PostMessageW(self->GetHandle(), kBrowserShortcut, wparam, lparam);
      return 0;
    case WM_NCDESTROY:
      RemoveWindowSubclass(window, DevToolsFloatingProc, subclass_id);
      if (self->devtools_floating_window_ == window) {
        self->devtools_floating_window_ = nullptr;
      }
      break;
  }
  return DefSubclassProc(window, message, wparam, lparam);
}

bool FlutterWindow::SetDevToolsFloating(bool floating) {
  if (!docked_devtools_) return true;
  if (floating && !devtools_floating_window_) {
    const auto dpi = GetDpiForWindow(GetHandle());
    devtools_floating_window_ = CreateWindowExW(0, L"STATIC", L"DevTools",
        WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN, CW_USEDEFAULT, CW_USEDEFAULT,
        MulDiv(900, dpi, 96), MulDiv(650, dpi, 96), GetHandle(), nullptr,
        GetModuleHandleW(nullptr), nullptr);
    if (!devtools_floating_window_) return false;
    if (!SetWindowSubclass(devtools_floating_window_, DevToolsFloatingProc, 1,
                           reinterpret_cast<DWORD_PTR>(this))) {
      DestroyWindow(std::exchange(devtools_floating_window_, nullptr));
      return false;
    }
  }
  const HWND tools = docked_devtools_->GetHost()->GetWindowHandle();
  const HWND parent = floating ? devtools_floating_window_ : GetHandle();
  if (GetParent(tools) != parent && !SetParent(tools, parent)) return false;
  if (floating) {
    RECT area{};
    GetClientRect(parent, &area);
    PositionBrowserPane(tools, area);
    ShowWindow(parent, SW_RESTORE);
  } else if (devtools_floating_window_) {
    ShowWindow(devtools_floating_window_, SW_HIDE);
  }
  return true;
}

void FlutterWindow::SetMobilePreview(int32_t id, BrowserTab& tab, BrowserTab::Device device) {
  tab.device = device;
  tab.device_scale = 0;
  const bool enabled = device != BrowserTab::Device::desktop;
  const auto host = tab.browser->GetHost();
  if (!enabled) {
    host->ExecuteDevToolsMethod(0, "Emulation.clearDeviceMetricsOverride", nullptr);
    tab.device_zoom = 0;
    SetPreviewNetwork(tab, -1, -1, 0, false);
    SetPreviewSaveData(tab, 0);
  }
  auto touch = CefDictionaryValue::Create();
  touch->SetBool("enabled", enabled);
  host->ExecuteDevToolsMethod(0, "Emulation.setTouchEmulationEnabled", touch);
  auto mouse = CefDictionaryValue::Create();
  mouse->SetBool("enabled", enabled);
  mouse->SetString("configuration", "mobile");
  host->ExecuteDevToolsMethod(0, "Emulation.setEmitTouchEventsForMouse", mouse);
  LayoutBrowserTab();
  LayoutDetachedTab(id);
  if (browser_channel_) {
    using flutter::EncodableMap;
    using flutter::EncodableValue;
    browser_channel_->InvokeMethod("mobilePreviewState",
        std::make_unique<EncodableValue>(EncodableMap{
            {EncodableValue("id"), EncodableValue(id)},
            {EncodableValue("enabled"), EncodableValue(enabled)},
            {EncodableValue("width"), EncodableValue(tab.device_width)},
            {EncodableValue("height"), EncodableValue(tab.device_height)},
        }));
  }
  if (docked_devtools_) SendDevToolsState();
}

void FlutterWindow::SetPreviewNetwork(BrowserTab& tab, int download, int upload,
                                      int latency, bool offline) {
  auto parameters = CefDictionaryValue::Create();
  parameters->SetBool("offline", offline);
  parameters->SetDouble("latency", latency);
  parameters->SetDouble("downloadThroughput", download < 0 ? -1 : download * 125.0);
  parameters->SetDouble("uploadThroughput", upload < 0 ? -1 : upload * 125.0);
  tab.browser->GetHost()->ExecuteDevToolsMethod(
      0, "Network.emulateNetworkConditions", parameters);
}

void FlutterWindow::SetPreviewSaveData(BrowserTab& tab, int mode) {
  const auto host = tab.browser->GetHost();
  auto saver = CefDictionaryValue::Create();
  if (mode != 0) saver->SetBool("dataSaverEnabled", mode == 1);
  host->ExecuteDevToolsMethod(0, "Emulation.setDataSaverOverride", saver);
  auto headers = CefDictionaryValue::Create();
  if (mode == 1) headers->SetString("Save-Data", "on");
  auto parameters = CefDictionaryValue::Create();
  parameters->SetDictionary("headers", headers);
  host->ExecuteDevToolsMethod(0, "Network.setExtraHTTPHeaders", parameters);
}

void FlutterWindow::LayoutMobilePreview(BrowserTab& tab, RECT& page, UINT window_dpi) {
  if (tab.device == BrowserTab::Device::desktop) return;
  const bool landscape = tab.device == BrowserTab::Device::landscape;
  const int width = tab.device_width;
  const int height = tab.device_height;
  const double dpi = window_dpi / 96.0;
  const LONG available_width = page.right - page.left;
  const LONG available_height = page.bottom - page.top;
  if (available_width <= 0 || available_height <= 0) return;
  const double scale = tab.device_zoom == 0
      ? std::min({1.0, available_width / (width * dpi), available_height / (height * dpi)})
      : tab.device_zoom / 100.0;
  const LONG preview_width = std::clamp(static_cast<LONG>(width * dpi * scale), 1L, available_width);
  const LONG preview_height = std::clamp(static_cast<LONG>(height * dpi * scale), 1L, available_height);
  page.left += (available_width - preview_width) / 2;
  page.top += (available_height - preview_height) / 2;
  page.right = page.left + preview_width;
  page.bottom = page.top + preview_height;
  if (tab.device_scale == scale) return;
  auto metrics = CefDictionaryValue::Create();
  metrics->SetInt("width", width);
  metrics->SetInt("height", height);
  metrics->SetInt("screenWidth", width);
  metrics->SetInt("screenHeight", height);
  metrics->SetDouble("deviceScaleFactor", tab.device_pixel_ratio);
  metrics->SetBool("mobile", true);
  metrics->SetDouble("scale", scale);
  auto orientation = CefDictionaryValue::Create();
  orientation->SetString("type", landscape ? "landscapePrimary" : "portraitPrimary");
  orientation->SetInt("angle", landscape ? 90 : 0);
  metrics->SetDictionary("screenOrientation", orientation);
  if (tab.browser->GetHost()->ExecuteDevToolsMethod(
          0, "Emulation.setDeviceMetricsOverride", metrics)) {
    tab.device_scale = scale;
  }
}

int FlutterWindow::BrowserContentTop() {
  return MulDiv(bookmarks_bar_visible_ ? 120 : 88,
                GetDpiForWindow(GetHandle()), 96);
}

void FlutterWindow::OnDisplayMetricsChanged() {
  RefreshBrowserDisplay(GetHandle(), active_browser_tab_);
}

void FlutterWindow::RefreshBrowserDisplay(HWND window, int32_t active_tab) {
  // Both the player and CEF make the browser host borderless in fullscreen.
  // Keep normal window placement and the maximized restore bounds intact.
  const bool fullscreen = (GetWindowLongPtrW(window, GWL_STYLE) & WS_POPUP) != 0;
  MONITORINFO monitor{sizeof(monitor)};
  if ((fullscreen || IsZoomed(window)) &&
      GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST), &monitor)) {
    RECT bounds{};
    constexpr UINT flags = SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED;
    if (fullscreen) {
      const RECT& screen = monitor.rcMonitor;
      if (GetWindowRect(window, &bounds) && !EqualRect(&bounds, &screen)) {
        SetWindowPos(window, nullptr, screen.left, screen.top,
                     screen.right - screen.left, screen.bottom - screen.top, flags);
      }
    } else if (GetClientRect(window, &bounds)) {
      MapWindowPoints(window, nullptr, reinterpret_cast<POINT*>(&bounds), 2);
      if (!EqualRect(&bounds, &monitor.rcWork)) {
        // Re-run the custom WM_NCCALCSIZE handler with the new work area.
        SetWindowPos(window, nullptr, 0, 0, 0, 0, flags | SWP_NOMOVE | SWP_NOSIZE);
      }
    }
  }
  if (window == GetHandle()) LayoutBrowserTab();
  else LayoutDetachedTab(active_tab);
  LayoutOwnedDialogs(window);

  // CEF uses external parent HWNDs. Update background tabs on this display
  // as well, without reloading pages or overriding a site's zoom level.
  const auto notify = [window](const CefRefPtr<CefBrowser>& browser) {
    if (!browser || !browser->IsValid()) return;
    auto host = browser->GetHost();
    if (host && GetParent(host->GetWindowHandle()) == window) {
      host->NotifyScreenInfoChanged();
    }
  };
  for (const auto& [id, tab] : browser_tabs_) notify(tab.browser);
  notify(docked_devtools_);
}

void FlutterWindow::LayoutBrowserTab() {
  SyncTabDialogs(active_browser_tab_);
  const auto active = browser_tabs_.find(active_browser_tab_);
  if (active == browser_tabs_.end() || !active->second.has_navigation ||
      !GetHandle()) return;
  if (browser_fullscreen_) {
    const HWND pane = active->second.browser->GetHost()->GetWindowHandle();
    if (!IsWindow(pane)) return;
    SetWindowSubclass(pane, ConstrainBrowserPane, kBrowserPaneSubclass, 1);
    PositionBrowserPane(pane, GetClientArea());
    return;
  }
  const auto area = GetClientArea();
  const auto dpi = GetDpiForWindow(GetHandle());
  const LONG right = std::max<LONG>(0, area.right - MulDiv(quick_transfer_right_, dpi, 96));
  if (right == 0 || active->second.site_panel == SitePanel::parked || !active->second.failed_url.empty()) {
    ParkBrowserPane(active->second.browser->GetHost()->GetWindowHandle());
    if (docked_devtools_ && docked_devtools_tab_ == active_browser_tab_ &&
        devtools_dock_ != DevToolsDock::window) {
      ShowWindow(docked_devtools_->GetHost()->GetWindowHandle(), SW_HIDE);
      if (devtools_splitter_) ShowWindow(devtools_splitter_, SW_HIDE);
    }
    return;
  }
  const int top = BrowserContentTop();
  RECT page{0, top, right, std::max(static_cast<LONG>(top), area.bottom)};
  if (docked_devtools_ && docked_devtools_tab_ == active_browser_tab_ &&
      devtools_dock_ != DevToolsDock::window) {
    LayoutDevTools(page);
  } else if (devtools_splitter_) {
    ShowWindow(devtools_splitter_, SW_HIDE);
    SendDevToolsSplitter();
  }
  if (active->second.device != BrowserTab::Device::desktop) {
    const double left = page.left * 96.0 / dpi;
    const double width = (page.right - page.left) * 96.0 / dpi;
    if (browser_channel_ && (preview_bounds_tab_ != active_browser_tab_ ||
        preview_left_ != left || preview_width_ != width)) {
      preview_bounds_tab_ = active_browser_tab_;
      preview_left_ = left;
      preview_width_ = width;
      using flutter::EncodableMap;
      using flutter::EncodableValue;
      browser_channel_->InvokeMethod("mobilePreviewBounds",
          std::make_unique<EncodableValue>(EncodableMap{
              {EncodableValue("id"), EncodableValue(active_browser_tab_)},
              {EncodableValue("left"), EncodableValue(left)},
              {EncodableValue("width"), EncodableValue(width)},
          }));
    }
    page.top = std::min(page.bottom, page.top + MulDiv(36, dpi, 96));
    LayoutMobilePreview(active->second, page, dpi);
  } else {
    preview_bounds_tab_ = -1;
  }
  const auto pane = active->second.browser->GetHost()->GetWindowHandle();
  if (!IsWindow(pane)) return;
  SetWindowSubclass(pane, ConstrainBrowserPane, kBrowserPaneSubclass,
                    (static_cast<DWORD_PTR>(top) << 1) | 1);
  PositionBrowserPane(pane, page);
  if (devtools_splitter_ && IsWindowVisible(devtools_splitter_)) {
    SetWindowPos(devtools_splitter_, HWND_TOP, 0, 0, 0, 0,
                 SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOSIZE);
  }
}

void FlutterWindow::SetBrowserFullscreen(bool fullscreen) {
  const HWND window = GetHandle();
  if (!window || fullscreen == browser_fullscreen_) return;
  if (fullscreen) {
    MONITORINFO monitor{sizeof(monitor)};
    if (!GetMonitorInfoW(MonitorFromWindow(window, MONITOR_DEFAULTTONEAREST),
                         &monitor) ||
        !GetWindowPlacement(window, &browser_windowed_placement_)) return;
    browser_windowed_style_ = GetWindowLongPtrW(window, GWL_STYLE);
    ClearTabPreviewRegion();
    if (docked_devtools_ && devtools_dock_ != DevToolsDock::window) {
      ShowWindow(docked_devtools_->GetHost()->GetWindowHandle(), SW_HIDE);
    }
    if (devtools_splitter_) ShowWindow(devtools_splitter_, SW_HIDE);
    browser_fullscreen_ = true;
    SetWindowLongPtrW(window, GWL_STYLE,
                      (browser_windowed_style_ & ~static_cast<LONG_PTR>(
                          WS_OVERLAPPEDWINDOW | WS_MAXIMIZE)) | WS_POPUP);
    const RECT& bounds = monitor.rcMonitor;
    if (!SetWindowPos(window, HWND_TOP, bounds.left, bounds.top,
                      bounds.right - bounds.left, bounds.bottom - bounds.top,
                      SWP_FRAMECHANGED | SWP_NOACTIVATE)) {
      SetBrowserFullscreen(false);
    }
  } else {
    browser_fullscreen_ = false;
    SetWindowLongPtrW(window, GWL_STYLE, browser_windowed_style_);
    SetWindowPlacement(window, &browser_windowed_placement_);
    SetWindowPos(window, nullptr, 0, 0, 0, 0,
                 SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER |
                 SWP_FRAMECHANGED | SWP_NOACTIVATE);
  }
  LayoutBrowserTab();
}

namespace {
bool AllowBrowserTabUrl(const CefString& target) {
  CefURLParts parts;
  if (!CefParseURL(target, parts)) return false;
  const CefString scheme(&parts.scheme);
  return (scheme == "https" || scheme == "http") &&
         !CefString(&parts.host).empty();
}

bool AllowBrowserNavigation(const CefString& target) {
  constexpr std::string_view prefix = "view-source:";
  const auto address = target.ToString();
  return address.starts_with(prefix)
             ? AllowBrowserTabUrl(address.substr(prefix.size()))
             : AllowBrowserTabUrl(target);
}

// Use Chromium's URL parser for both the submitted address and the subsequent
// CEF navigation. Match the path only, so anchors work without widening access
// to the directory or to file: URLs in other tabs.
std::wstring LocalHtmlPath(const CefString& target) {
  if (!target.ToString().starts_with("file:///")) return {};
  CefURLParts parts;
  if (!CefParseURL(target, parts) || CefString(&parts.scheme) != "file" ||
      !CefString(&parts.host).empty() || !CefString(&parts.username).empty() ||
      !CefString(&parts.password).empty() || !CefString(&parts.port).empty()) return {};
  const auto path = CefString(&parts.path).ToString();
  if (path.size() < 8 || path[0] != '/' || path[2] != ':' || path[3] != '/' ||
      !((path[1] >= 'A' && path[1] <= 'Z') || (path[1] >= 'a' && path[1] <= 'z')) ||
      path.find("%2F") != std::string::npos || path.find("%2f") != std::string::npos ||
      path.find("%5C") != std::string::npos || path.find("%5c") != std::string::npos ||
      path.find("%00") != std::string::npos) return {};
  auto local = CefURIDecode(path.substr(1), true,
      static_cast<cef_uri_unescape_rule_t>(UU_NORMAL | UU_SPACES |
          UU_URL_SPECIAL_CHARS_EXCEPT_PATH_SEPARATORS)).ToWString();
  if (local.find_first_of(L":\\*?\"<>|", 2) != std::wstring::npos) return {};
  const auto dot = local.rfind(L'.');
  if (dot == std::wstring::npos ||
      (_wcsicmp(local.c_str() + dot, L".htm") != 0 &&
       _wcsicmp(local.c_str() + dot, L".html") != 0)) return {};
  std::replace(local.begin(), local.end(), L'/', L'\\');
  return local;
}
}  // namespace

CefRefPtr<CefRequestContext> FlutterWindow::GetBrowserContext() {
  if (!private_window_) return BrowserContext(true);
  if (!private_context_) private_context_ = BrowserContext(false);
  return private_context_;
}

bool FlutterWindow::IsApprovedHtmlUrl(int32_t id, const CefString& url) const {
  const auto it = local_html_paths_.find(id);
  return it != local_html_paths_.end() && it->second.contains(LocalHtmlPath(url));
}

bool FlutterWindow::IsDroppedPdfUrl(int32_t id, const CefString& url) const {
  const auto path = dropped_pdf_paths_.find(id);
  if (path == dropped_pdf_paths_.end()) return false;
  const auto address = url.ToString();
  constexpr std::string_view prefix = "file:///";
  if (!address.starts_with(prefix)) return false;
  const auto encoded = address.substr(prefix.size(),
                                      address.find_first_of("?#", prefix.size()) -
                                          prefix.size());
  auto decoded = CefURIDecode(
      encoded, true, static_cast<cef_uri_unescape_rule_t>(
                         UU_SPACES | UU_URL_SPECIAL_CHARS_EXCEPT_PATH_SEPARATORS))
                     .ToWString();
  std::replace(decoded.begin(), decoded.end(), L'/', L'\\');
  return decoded == path->second;
}

void FlutterWindow::PrepareInitialBrowserTab() {
  // BrowserHome starts with tab 0. Its native pane stays parked until the
  // first navigation, whether the address arrives before or after creation.
  CreateBrowserTab(0, {});
}

bool FlutterWindow::CreateBrowserTab(int32_t id, std::string url) {
  using flutter::EncodableMap;
  using flutter::EncodableValue;
  pending_browser_tabs_.emplace(id, std::move(url));
  const bool cold = !IsCefInitialized();
  if (cold) TraceBrowserStartup("cef_start", id);
  auto context = GetBrowserContext();
  if (cold) TraceBrowserStartup(context ? "cef_ready" : "cef_failed", id);
  TraceBrowserStartup("browser_create_requested", id);
  const auto route = std::make_shared<BrowserTabRoute>(
      BrowserTabRoute{this, id, browser_lifetime_});
  std::function<void(double)> on_first_paint;
  if (StartupTraceEnabled()) {
    on_first_paint = [route](double page_paint_ms) {
      if (auto* owner = route->Window()) {
        owner->TraceBrowserStartup("first_contentful_paint", route->id, nullptr, page_paint_ms);
      }
    };
  }
  const bool started = OpenCefTabAsync(
      GetHandle(), context,
      [route](const CefString& target) {
        auto* owner = route->Window();
        return AllowBrowserNavigation(target) ||
               (owner && ((!owner->private_window_ &&
                           lightly::IsExtensionManagementUrl(target.ToString())) ||
                          owner->IsDroppedPdfUrl(route->id, target) ||
                          owner->IsApprovedHtmlUrl(route->id, target)));
      },
      [route](
                 CefRefPtr<CefBrowser> source, const CefString* title,
                 const CefString* favicon, double progress,
                 const CefString& failed_url, int error_code) {
        auto* owner = route->Window();
        if (!owner || !owner->browser_channel_ || !source || !source->IsValid()) return;
        const auto id = route->id;
        auto tab = owner->browser_tabs_.find(id);
        if (tab == owner->browser_tabs_.end() ||
            !tab->second.has_navigation ||
            source->GetIdentifier() != tab->second.browser->GetIdentifier()) return;
        const auto frame = GetLiveBrowserMainFrame(source);
        if (!frame && failed_url.empty()) return;
        if (title) tab->second.title = title->ToString();
        const bool was_failed = !tab->second.failed_url.empty();
        tab->second.failed_url = failed_url.ToString();
        tab->second.failed_error = error_code;
        const bool failed = !tab->second.failed_url.empty();
        tab->second.https_upgrade_failed = false;
        if (failed && error_code == ERR_BLOCKED_BY_CLIENT &&
            tab->second.failed_url.starts_with("http://")) {
          const auto context = source->GetHost()->GetRequestContext();
          const auto https_only = context ? context->GetPreference(kHttpsOnly) : nullptr;
          const auto balanced = context ? context->GetPreference(kHttpsBalanced) : nullptr;
          tab->second.https_upgrade_failed =
              (https_only && https_only->GetBool()) || (balanced && balanced->GetBool());
        }
        if (was_failed != failed && id == owner->active_browser_tab_) {
          owner->ClearTabPreviewRegion();
          owner->LayoutBrowserTab();
        }
        if (was_failed != failed) owner->LayoutDetachedTab(id);
        auto url = failed ? tab->second.failed_url : frame->GetURL().ToString();
        if (!failed) {
          const auto entry = source->GetHost()->GetVisibleNavigationEntry();
          if (entry) {
            const auto display_url = entry->GetDisplayURL().ToString();
            if (display_url.starts_with("view-source:")) url = display_url;
          }
        }
        if (url != tab->second.url) {
          if (url.substr(0, url.find('#')) !=
              tab->second.url.substr(0, tab->second.url.find('#'))) {
            tab->second.translation_comparison = false;
          }
          tab->second.url = url;
          tab->second.favicon.clear();
        }
        if (favicon) tab->second.favicon = favicon->ToString();
        EncodableMap state{
                {EncodableValue("id"), EncodableValue(id)},
                {EncodableValue("url"), EncodableValue(url)},
                {EncodableValue("title"), EncodableValue(tab->second.title)},
                {EncodableValue("back"), EncodableValue(source->CanGoBack())},
                {EncodableValue("forward"), EncodableValue(source->CanGoForward())},
                {EncodableValue("loading"), EncodableValue(!failed && source->IsLoading())},
                {EncodableValue("failed"), EncodableValue(failed)},
                {EncodableValue("errorCode"), EncodableValue(error_code)},
                {EncodableValue("httpsUpgradeFailed"), EncodableValue(tab->second.https_upgrade_failed)},
        };
        if (const auto request = PendingCefCertificateRequest(source)) {
          state.emplace(EncodableValue("certificateRequest"), EncodableValue(request));
        }
        if (!failed && progress >= 0) state.emplace(EncodableValue("progress"), EncodableValue(progress));
        if (favicon) state.emplace(EncodableValue("favicon"), EncodableValue(favicon->ToString()));
        owner->browser_channel_->InvokeMethod("state", std::make_unique<EncodableValue>(std::move(state)));
      }, [route](
                 std::string url, std::string name) {
        auto* owner = route->Window();
        if (!owner || !download_window) return;
        const auto id = owner->GetHandle() == download_window ? route->id : -2;
        auto download = std::make_unique<std::tuple<int32_t, std::string, std::string>>(
            id, std::move(url), std::move(name));
        SendMessageW(download_window, kBrowserDownload, 0,
                     reinterpret_cast<LPARAM>(download.get()));
      }, [route](
                 std::string frame_id, std::string page_url,
                 std::string command) {
        auto* owner = route->Window();
        if (!owner) return;
        auto cast = std::make_unique<
            std::tuple<int32_t, std::string, std::string, std::string>>(
            route->id, std::move(frame_id), std::move(page_url), std::move(command));
        SendMessageW(owner->GetHandle(), kBrowserCastCommand, 0,
                     reinterpret_cast<LPARAM>(cast.get()));
      }, [route](
              CefWindowInfo& info, CefRefPtr<CefClient>& client,
              bool* use_default_window) {
        auto* owner = route->Window();
        const auto id = route->id;
        if (!owner || id != owner->active_browser_tab_) return;
        if (owner->docked_devtools_tab_ != id || info.parent_window != owner->GetHandle() ||
            !(info.style & WS_CHILD)) {
          owner->ConfigureDevToolsPopup(id, info, client);
        }
        *use_default_window = true;
      }, [route] {
        auto* owner = route->Window();
        if (!owner || !owner->browser_channel_ || !owner->IsPresentedTab(route->id)) return;
        owner->browser_channel_->InvokeMethod("openPasswords",
            std::make_unique<EncodableValue>(route->id));
      }, [route](
             CefRefPtr<CefBrowser> source, const std::string& username,
             const std::string& password) {
        auto* owner = route->Window();
        if (!owner || owner->private_window_ || !owner->browser_channel_ || !source) return;
        const auto frame = GetLiveBrowserMainFrame(source);
        if (!frame) return;
        CefURLParts parts;
        if (!CefParseURL(frame->GetURL(), parts)) return;
        const CefString scheme(&parts.scheme);
        if ((scheme != "http" && scheme != "https") ||
            CefString(&parts.host).empty()) return;
        auto site = CefString(&parts.origin).ToString();
        if (!site.empty() && site.back() == '/') site.pop_back();
        if (site.empty() || site.size() > 256) return;
        owner->browser_channel_->InvokeMethod("loginCaptured",
            std::make_unique<EncodableValue>(EncodableMap{
                {EncodableValue("id"), EncodableValue(route->id)},
                {EncodableValue("site"), EncodableValue(site)},
                {EncodableValue("username"), EncodableValue(username)},
                {EncodableValue("password"), EncodableValue(password)},
            }));
      }, [this, id, route](
              CefRefPtr<CefBrowser> browser) {
        if (!route->Window()) {
          browser->GetHost()->CloseBrowser(true);
          return;
        }
        const auto pending = pending_browser_tabs_.find(id);
        if (pending == pending_browser_tabs_.end()) {
          route->owner = nullptr;
          browser->GetHost()->CloseBrowser(true);
          return;
        }
        auto target = std::move(pending->second);
        pending_browser_tabs_.erase(pending);
        BrowserTab tab;
        tab.browser = browser;
        tab.route = route;
        tab.has_navigation = !target.empty();
        browser_tabs_.emplace(id, std::move(tab));
        TraceBrowserStartup("browser_ready", id);
        if (id == 0 && browser_channel_) {
          browser_channel_->InvokeMethod("startupBrowserReady",
              std::make_unique<EncodableValue>(true));
        }
        const auto pane = browser->GetHost()->GetWindowHandle();
        ParkBrowserPane(pane);
        if (!target.empty() && (active_browser_tab_ == id || detached_tabs_.contains(id))) {
          // Let Chromium finish its creation callback before presenting the pane.
          PostMessageW(GetHandle(), kRefreshBrowserPane, id, browser->GetIdentifier());
        }
        if (!target.empty()) {
          if (auto frame = GetLiveBrowserMainFrame(browser)) {
            TraceBrowserStartup("navigation_started", id);
            frame->LoadURL(target);
          } else {
            browser->GetHost()->CloseBrowser(true);
          }
        }
      }, std::move(on_first_paint),
      [route](
          CefRefPtr<CefBrowser> browser, bool playing) {
        auto* owner = route->Window();
        if (!owner || !owner->browser_channel_) return;
        const auto id = route->id;
        const auto tab = owner->browser_tabs_.find(id);
        if (tab == owner->browser_tabs_.end() ||
            tab->second.browser->GetIdentifier() != browser->GetIdentifier()) return;
        owner->browser_channel_->InvokeMethod("tabAudio", std::make_unique<EncodableValue>(
            EncodableMap{{EncodableValue("id"), EncodableValue(id)},
                         {EncodableValue("playing"), EncodableValue(playing)}}));
      },
      [route](const CefString& url) {
        auto* owner = route->Window();
        if (!owner || !owner->browser_channel_ ||
            !owner->IsPresentedTab(route->id) || !AllowBrowserTabUrl(url)) return;
        owner->browser_channel_->InvokeMethod("viewSource",
            std::make_unique<EncodableValue>(EncodableMap{
                {EncodableValue("id"), EncodableValue(route->id)},
                {EncodableValue("url"), EncodableValue("view-source:" + url.ToString())},
            }));
      },
      [route](
          CefRefPtr<CefBrowser> browser, bool fullscreen) {
        auto* owner = route->Window();
        const auto id = route->id;
        if (!owner || !owner->IsPresentedTab(id)) return;
        const auto tab = owner->browser_tabs_.find(id);
        if (tab == owner->browser_tabs_.end() ||
            tab->second.browser->GetIdentifier() != browser->GetIdentifier()) return;
        if (const auto detached = owner->WindowForTab(id)) {
          detached->SetFullscreen(fullscreen);
        } else {
          owner->SetBrowserFullscreen(fullscreen);
        }
      },
      [route](
          const CefString& url, cef_window_open_disposition_t disposition) {
        auto* owner = route->Window();
        if (!owner || !owner->browser_channel_ || !AllowBrowserTabUrl(url)) return;
        if (disposition == CEF_WOD_NEW_WINDOW ||
            disposition == CEF_WOD_NEW_POPUP ||
            disposition == CEF_WOD_OFF_THE_RECORD) {
          auto address = std::make_unique<std::string>(url.ToString());
          const bool private_window = owner->private_window_ || disposition == CEF_WOD_OFF_THE_RECORD;
          if (PostThreadMessageW(GetCurrentThreadId(), kNewWindow, private_window,
                                 reinterpret_cast<LPARAM>(address.get()))) {
            address.release();
          }
          return;
        }
        owner->browser_channel_->InvokeMethod("openWebLink", std::make_unique<EncodableValue>(
            EncodableMap{{EncodableValue("url"), EncodableValue(url.ToString())},
                         {EncodableValue("id"), EncodableValue(route->id)},
                         {EncodableValue("background"),
                          EncodableValue(disposition == CEF_WOD_NEW_BACKGROUND_TAB)}}));
      }, [route](int browser_id) {
        auto* owner = route->Window();
        if (!owner) return;
        const auto id = route->id;
        const auto tab = owner->browser_tabs_.find(id);
        if (tab == owner->browser_tabs_.end() ||
            tab->second.browser->GetIdentifier() != browser_id) return;
        route->owner = nullptr;
        owner->browser_tabs_.erase(tab);
        if (id == owner->docked_devtools_tab_) owner->CloseDockedDevTools();
        if (id == owner->active_browser_tab_) {
          owner->ClearTabPreviewRegion();
          owner->SetBrowserFullscreen(false);
        }
        if (owner->browser_channel_) {
          owner->browser_channel_->InvokeMethod("tabClosed",
              std::make_unique<EncodableValue>(id));
        }
      }, [route](CefRefPtr<CefBrowser> browser, const CefString& url) {
        auto* owner = route->Window();
        if (!owner || !owner->browser_channel_) return;
        const auto id = route->id;
        const auto tab = owner->browser_tabs_.find(id);
        if (tab == owner->browser_tabs_.end() || !tab->second.has_navigation ||
            tab->second.browser->GetIdentifier() != browser->GetIdentifier()) return;
        tab->second.translation_comparison = false;
        owner->browser_channel_->InvokeMethod("tabDocumentChanged",
            std::make_unique<EncodableValue>(EncodableMap{
                {EncodableValue("id"), EncodableValue(id)},
                {EncodableValue("url"), EncodableValue(url.ToString())},
            }));
      }, [route](CefRefPtr<CefBrowser> browser, bool execute) {
        auto* owner = route->Window();
        if (!owner || !owner->browser_channel_) return false;
        const auto id = route->id;
        const auto tab = owner->browser_tabs_.find(id);
        if (tab == owner->browser_tabs_.end() ||
            tab->second.browser->GetIdentifier() != browser->GetIdentifier() ||
            !tab->second.translation_comparison || !owner->IsPresentedTab(id)) return false;
        if (execute) {
          owner->browser_channel_->InvokeMethod("showTranslationComparison",
              std::make_unique<EncodableValue>(id));
        }
        return true;
      }, [route](CefRefPtr<CefBrowser> browser, const std::string& origin,
                 CefRefPtr<CefAuthCallback> callback) {
        auto* owner = route->Window();
        if (!owner || !owner->browser_channel_) return false;
        const auto tab = owner->browser_tabs_.find(route->id);
        if (tab == owner->browser_tabs_.end() ||
            tab->second.browser->GetIdentifier() != browser->GetIdentifier()) return false;
        const auto cancel = [callback](auto&&...) { callback->Cancel(); };
        owner->browser_channel_->InvokeMethod("httpAuthentication",
            std::make_unique<EncodableValue>(EncodableMap{
                {EncodableValue("id"), EncodableValue(route->id)},
                {EncodableValue("origin"), EncodableValue(origin)},
            }),
            std::make_unique<flutter::MethodResultFunctions<EncodableValue>>(
                [callback](const EncodableValue* value) {
                  const auto* fields = value ? std::get_if<flutter::EncodableList>(value) : nullptr;
                  if (fields && fields->size() == 2) {
                    const auto* user = std::get_if<std::string>(&(*fields)[0]);
                    const auto* password = std::get_if<std::string>(&(*fields)[1]);
                    if (user && password) {
                      callback->Continue(*user, *password);
                      return;
                    }
                  }
                  callback->Cancel();
                },
                cancel, cancel));
        return true;
      }, [route, is_private = private_window_](const BrowserNativeDownloadUpdate& update) {
        if (update.status != "active" && update.status != "paused") {
          if (auto* owner = route->Window(); owner && owner->browser_channel_) {
            owner->browser_channel_->InvokeMethod("browserFileDownload",
                std::make_unique<EncodableValue>(EncodableMap{
                    {EncodableValue("id"), EncodableValue(route->id)},
                    {EncodableValue("status"), EncodableValue(update.status)},
                    {EncodableValue("path"), EncodableValue(update.path)},
                }));
          }
        }
        if (is_private || update.path.empty()) return;
        const auto primary = browser_windows_.find(download_window);
        if (primary == browser_windows_.end() || !primary->second->browser_channel_) return;
        primary->second->browser_channel_->InvokeMethod("browserFileTransfer",
            std::make_unique<EncodableValue>(EncodableMap{
                {EncodableValue("id"), EncodableValue(update.id)},
                {EncodableValue("status"), EncodableValue(update.status)},
                {EncodableValue("path"), EncodableValue(update.path)},
                {EncodableValue("url"), EncodableValue(update.address)},
                {EncodableValue("name"), EncodableValue(update.name)},
                {EncodableValue("received"), EncodableValue(update.received)},
                {EncodableValue("total"), EncodableValue(update.total)},
                {EncodableValue("speed"), EncodableValue(update.speed)},
            }));
      }, !private_window_);
  if (!started) pending_browser_tabs_.erase(id);
  return started;
}

std::pair<FlutterWindow*, double> FlutterWindow::TabDropTarget(double x, double y, HWND view) {
  if (private_window_ || browser_fullscreen_ || !view ||
      !std::isfinite(x) || !std::isfinite(y) ||
      std::abs(x) > 100000 || std::abs(y) > 100000) return {};
  const double scale = GetDpiForWindow(view) / 96.0;
  POINT point{std::lround(x * scale), std::lround(y * scale)};
  if (!ClientToScreen(view, &point)) return {};
  const auto found = browser_windows_.find(GetAncestor(WindowFromPoint(point), GA_ROOT));
  if (found == browser_windows_.end() || found->second == this) return {};
  auto* target = found->second;
  if (target->private_window_ || target->browser_fullscreen_ ||
      !target->browser_channel_ || IsIconic(target->GetHandle())) return {};
  const HWND target_view = target->flutter_controller_->view()->GetNativeWindow();
  const UINT dpi = GetDpiForWindow(target_view);
  if (!dpi || !ScreenToClient(target_view, &point)) return {};
  const double target_x = point.x * 96.0 / dpi;
  const double target_y = point.y * 96.0 / dpi;
  const auto bounds = target->tab_strip_bounds_;
  if (target_x < bounds.left || target_x >= bounds.right ||
      target_y < bounds.top || target_y >= bounds.bottom) return {};
  return {target, target_x};
}

flutter::EncodableValue FlutterWindow::DetachTab(int32_t id, double x, double y,
                                                int64_t engine_id, HWND source_view,
                                                std::optional<bool> mini_topmost) {
  using flutter::EncodableMap;
  using flutter::EncodableValue;
  if (id == -2 || id < -7 || !source_view ||
      browser_fullscreen_ || !std::isfinite(x) || !std::isfinite(y) ||
      std::abs(x) > 100000 || std::abs(y) > 100000) return EncodableValue(false);
  const auto scale = GetDpiForWindow(source_view) / 96.0;
  POINT point{std::lround(x * scale), std::lround(y * scale)};
  if (!ClientToScreen(source_view, &point)) return EncodableValue(false);
  const bool mini = mini_topmost.has_value();
  const auto display = mini ? MonitorFromWindow(GetHandle(), MONITOR_DEFAULTTONEAREST)
                            : MonitorFromPoint(point, MONITOR_DEFAULTTONEAREST);
  MONITORINFO monitor{sizeof(monitor)};
  if (!GetMonitorInfoW(display, &monitor)) {
    return EncodableValue(false);
  }
  const auto& work = monitor.rcWork;
  const auto engine = FlutterDesktopEngineForId(engine_id);
  if (!engine) return EncodableValue(false);
  auto window = std::make_unique<DetachedBrowserWindow>(*this, engine, mini);
  const auto title = mini ? L"\u8F7B - \u6295\u5C4F\u9065\u63A7" :
      private_window_ ? L"\u8F7B - \u9690\u8EAB\u7A97\u53E3" : L"\u8F7B";
  const Size logical_size = mini ? Size(394, 680) : Size(1000, 700);
  if (!window->Create(title, {0, 0}, logical_size)) return EncodableValue(false);
  const auto handle = window->GetHandle();
  const auto view_id = window->view_id();
  const auto dpi = FlutterDesktopGetDpiForMonitor(display);
  const auto padding = GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
  const auto sides = mini ? 2 * (GetSystemMetricsForDpi(SM_CXSIZEFRAME, dpi) + padding) : 0;
  const auto bottom = mini ? GetSystemMetricsForDpi(SM_CYSIZEFRAME, dpi) + padding : 0;
  const auto width = std::min<LONG>(MulDiv(logical_size.width, dpi, 96) + sides,
                                    work.right - work.left);
  const auto height = std::min<LONG>(MulDiv(logical_size.height, dpi, 96) + bottom,
                                     work.bottom - work.top);
  const LONG left = mini ? work.right - width - MulDiv(16, dpi, 96) : point.x - 100;
  const LONG top = mini ? work.top + (work.bottom - work.top - height) / 2 : point.y - 16;
  if (!SetWindowPos(handle, mini_topmost.value_or(false) ? HWND_TOPMOST : HWND_TOP,
                    std::clamp(left, work.left, work.right - width),
                    std::clamp(top, work.top, work.bottom - height),
                    width, height, SWP_NOACTIVATE)) return EncodableValue(false);
  window->active_tab = id;
  detached_windows_.emplace(view_id, std::move(window));
  if (!AssignDetachedTab(id, view_id)) {
    detached_windows_.erase(view_id);
    return EncodableValue(false);
  }
  LayoutDetachedTab(id);
  return EncodableValue(EncodableMap{
      {EncodableValue("viewId"), EncodableValue(view_id)},
      {EncodableValue("window"), EncodableValue(static_cast<int64_t>(reinterpret_cast<intptr_t>(handle)))},
  });
}

FlutterWindow::DetachedBrowserWindow* FlutterWindow::WindowForTab(int32_t id) const {
  const auto assignment = detached_tabs_.find(id);
  if (assignment == detached_tabs_.end()) return nullptr;
  const auto window = detached_windows_.find(assignment->second);
  return window == detached_windows_.end() ? nullptr : window->second.get();
}

bool FlutterWindow::IsPresentedTab(int32_t id) const {
  const auto detached = WindowForTab(id);
  return detached ? detached->active_tab == id : active_browser_tab_ == id;
}

HWND FlutterWindow::DragSourceView(int64_t view) const {
  if (view == 0) {
    return flutter_controller_ ? flutter_controller_->view()->GetNativeWindow() : nullptr;
  }
  const auto window = detached_windows_.find(view);
  return window == detached_windows_.end() ? nullptr : window->second->view_handle();
}

bool FlutterWindow::AssignDetachedTab(int32_t id, int64_t view) {
  const auto target = detached_windows_.find(view);
  if (view != 0 && target == detached_windows_.end()) return false;
  auto* previous = WindowForTab(id);
  auto* next = target == detached_windows_.end() ? nullptr : target->second.get();
  if (next && next->cast_mini && id != kCastRemoteTab) return false;
  if (previous == next) return true;
  if (const auto browser = browser_tabs_.find(id); browser != browser_tabs_.end()) {
    const auto pane = browser->second.browser->GetHost()->GetWindowHandle();
    if (IsWindow(pane)) {
      const auto parent = next ? next->GetHandle() : GetHandle();
      if (GetParent(pane) != parent) {
        ParkBrowserPane(pane);
        if (!SetParent(pane, parent)) {
          LayoutDetachedTab(id);
          if (!previous) LayoutBrowserTab();
          return false;
        }
      }
    }
  }
  if (id == active_browser_tab_) active_browser_tab_ = -2;
  if (previous && previous->active_tab == id) {
    previous->SetFullscreen(false);
    if (previous->menu_pane) {
      SetWindowRgn(std::exchange(previous->menu_pane, nullptr), nullptr, TRUE);
    }
  }
  if (id == docked_devtools_tab_) CloseDockedDevTools();
  ClearTabPreviewRegion();
  if (previous && previous->active_tab == id) previous->active_tab = -2;
  if (next) detached_tabs_[id] = view;
  else detached_tabs_.erase(id);
  LayoutDetachedTab(id);
  return true;
}

void FlutterWindow::LayoutDetachedTab(int32_t id) {
  SyncTabDialogs(id);
  auto* detached = WindowForTab(id);
  const auto browser = browser_tabs_.find(id);
  if (!detached || browser == browser_tabs_.end()) return;
  const auto handle = detached->GetHandle();
  const auto pane = browser->second.browser->GetHost()->GetWindowHandle();
  if (!IsWindow(pane) || !handle) return;
  if (GetParent(pane) != handle) {
    ParkBrowserPane(pane);
    if (!SetParent(pane, handle)) return;
  }
  if (detached->active_tab != id || !browser->second.has_navigation ||
      browser->second.site_panel == SitePanel::parked || !browser->second.failed_url.empty()) {
    ParkBrowserPane(pane);
    return;
  }
  auto area = detached->GetClientArea();
  const auto dpi = GetDpiForWindow(handle);
  if (!detached->fullscreen) {
    area.top = std::min<LONG>(area.bottom, MulDiv(detached->browser_top, dpi, 96));
    area.right = std::max<LONG>(0, area.right - MulDiv(detached->browser_right, dpi, 96));
  }
  if (area.right == 0 || area.top == area.bottom) {
    ParkBrowserPane(pane);
    return;
  }
  if (browser->second.device != BrowserTab::Device::desktop) {
    LayoutMobilePreview(browser->second, area, dpi);
  }
  SetWindowSubclass(pane, ConstrainBrowserPane, kBrowserPaneSubclass,
                    (static_cast<DWORD_PTR>(area.top) << 1) | 1);
  PositionBrowserPane(pane, area);
}

bool FlutterWindow::CloseDetachedWindow(int64_t view) {
  const auto detached = detached_windows_.find(view);
  if (detached == detached_windows_.end()) return false;
  for (auto tab = detached_tabs_.begin(); tab != detached_tabs_.end();) {
    const auto [id, assigned] = *tab++;
    if (assigned == view && !AssignDetachedTab(id, 0)) {
      detached_tabs_.erase(id);
    }
  }
  CloseOwnedDialogs(detached->second->GetHandle());
  detached_windows_.erase(detached);
  if (!HasDetachedTabs() && hidden_for_detached_tabs_ && !IsWindowVisible(GetHandle())) {
    hidden_for_detached_tabs_ = false;
    PostMessageW(GetHandle(), WM_CLOSE, 0, 0);
  }
  return true;
}

void FlutterWindow::ClearTabDragTarget() {
  const auto found = browser_windows_.find(tab_drag_target_);
  tab_drag_target_ = nullptr;
  if (found != browser_windows_.end() && found->second->browser_channel_) {
    found->second->browser_channel_->InvokeMethod("tabDragHover", nullptr);
  }
}

bool FlutterWindow::MoveBrowserTab(int32_t id, FlutterWindow& target, double x,
                                   const flutter::EncodableMap& snapshot) {
  using flutter::EncodableMap;
  using flutter::EncodableValue;
  if (id < 0 || pending_browser_tabs_.contains(id) || queued_navigations_.contains(id)) {
    return false;
  }
  const auto requested = snapshot.find(EncodableValue("requestedPage"));
  const auto* requested_page = requested == snapshot.end() ? nullptr :
      std::get_if<bool>(&requested->second);
  const auto active = browser_tabs_.find(id);
  if (!requested_page || (*requested_page &&
      (active == browser_tabs_.end() || !active->second.has_navigation))) return false;
  const int32_t target_id = next_moved_tab_--;
  auto* detached = WindowForTab(id);
  if (active != browser_tabs_.end()) {
    const auto pane = active->second.browser->GetHost()->GetWindowHandle();
    if (!IsWindow(pane) || GetParent(pane) != (detached ? detached->GetHandle() : GetHandle())) return false;
    ClearTabPreviewRegion();
    ParkBrowserPane(pane);
    if (!SetParent(pane, target.GetHandle())) {
      if (detached) LayoutDetachedTab(id);
      else LayoutBrowserTab();
      return false;
    }
    if (id == docked_devtools_tab_) CloseDockedDevTools();
    ParkBrowserPane(pane);
    auto tab = browser_tabs_.extract(active);
    tab.key() = target_id;
    auto& state = tab.mapped();
    state.site_panel = SitePanel::closed;
    *state.route = BrowserTabRoute{&target, target_id, target.browser_lifetime_};
    target.browser_tabs_.insert(std::move(tab));
  }
  if (auto pdf = dropped_pdf_paths_.extract(id); !pdf.empty()) {
    pdf.key() = target_id;
    target.dropped_pdf_paths_.insert(std::move(pdf));
  }
  if (auto html = local_html_paths_.extract(id); !html.empty()) {
    html.key() = target_id;
    target.local_html_paths_.insert(std::move(html));
  }
  CloseTabDialogs(id);
  if (id == active_browser_tab_) active_browser_tab_ = -2;
  if (detached && detached->active_tab == id) detached->active_tab = -2;
  detached_tabs_.erase(id);
  auto payload = snapshot;
  payload[EncodableValue("id")] = EncodableValue(target_id);
  payload[EncodableValue("x")] = EncodableValue(x);
  target.browser_channel_->InvokeMethod("tabReceived",
      std::make_unique<EncodableValue>(std::move(payload)));
  SetForegroundWindow(target.GetHandle());
  return true;
}

void FlutterWindow::TraceBrowserStartup(const char* stage, int32_t tab,
                                        const char* source, double paint_ms,
                                        std::optional<ULONGLONG> tick) {
  if (!StartupTraceEnabled() || !browser_channel_) return;
  using flutter::EncodableMap;
  using flutter::EncodableValue;
  const auto elapsed = tick.value_or(GetTickCount64()) - kStartupTick;
  EncodableMap entry{
      {EncodableValue("stage"), EncodableValue(stage)},
      {EncodableValue("ms"), EncodableValue(static_cast<int64_t>(elapsed))},
      {EncodableValue("process_ms"), EncodableValue(static_cast<int64_t>(
          kProcessAgeAtStartupTick + elapsed))},
      {EncodableValue("pid"), EncodableValue(static_cast<int64_t>(GetCurrentProcessId()))},
      {EncodableValue("window"), EncodableValue(static_cast<int64_t>(reinterpret_cast<intptr_t>(GetHandle())))},
      {EncodableValue("tab"), EncodableValue(tab)},
  };
  if (source) entry.emplace(EncodableValue("source"), EncodableValue(source));
  if (paint_ms >= 0) {
    entry.emplace(EncodableValue("page_paint_ms"), EncodableValue(paint_ms));
  }
  browser_channel_->InvokeMethod("startupTrace",
      std::make_unique<EncodableValue>(std::move(entry)));
}

void FlutterWindow::TraceCefInitializationResources(const CefInitializationTiming& timing) {
  if (!StartupTraceEnabled() || !browser_channel_ || !timing.engine_end) return;
  using flutter::EncodableMap;
  using flutter::EncodableValue;
  EncodableMap entry{
      {EncodableValue("stage"), EncodableValue("cef_initialize_resources")},
      {EncodableValue("pid"), EncodableValue(static_cast<int64_t>(GetCurrentProcessId()))},
      {EncodableValue("wall_ms"), EncodableValue(static_cast<int64_t>(timing.engine_end - timing.engine_start))},
      {EncodableValue("thread_cpu_ms"), EncodableValue(timing.main_thread_cpu_ms)},
      {EncodableValue("process_cpu_ms"), EncodableValue(timing.process_cpu_ms)},
  };
  if (timing.io_measured) {
    entry.emplace(EncodableValue("read_operations"), EncodableValue(static_cast<int64_t>(timing.read_operations)));
    entry.emplace(EncodableValue("read_bytes"), EncodableValue(static_cast<int64_t>(timing.read_bytes)));
    entry.emplace(EncodableValue("write_operations"), EncodableValue(static_cast<int64_t>(timing.write_operations)));
    entry.emplace(EncodableValue("write_bytes"), EncodableValue(static_cast<int64_t>(timing.write_bytes)));
  }
  browser_channel_->InvokeMethod("startupTrace",
      std::make_unique<EncodableValue>(std::move(entry)));
}

void FlutterWindow::ConfigureDialogWindows() {
  using flutter::EncodableList;
  using flutter::EncodableMap;
  using flutter::EncodableValue;
  dialog_channel_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      flutter_controller_->engine()->messenger(), "clear_download/dialog_window",
      &flutter::StandardMethodCodec::GetInstance());
  dialog_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    const auto& method = call.method_name();
    const auto* data = std::get_if<EncodableMap>(call.arguments());
    const auto field = [data](const char* key) -> const EncodableValue* {
      if (!data) return nullptr;
      const auto found = data->find(EncodableValue(key));
      return found == data->end() ? nullptr : &found->second;
    };
    if (method == "create") {
      const auto* value = field("owner");
      const auto owner_view = value ? value->TryGetLongValue().value_or(-1) : -1;
      HWND parent = nullptr;
      if (owner_view == flutter_controller_->view_id()) {
        parent = GetHandle();
      } else if (const auto detached = detached_windows_.find(owner_view);
                 detached != detached_windows_.end()) {
        parent = detached->second->GetHandle();
      } else if (const auto dialog = dialog_windows_.find(owner_view);
                 dialog != dialog_windows_.end()) {
        parent = dialog->second->GetHandle();
      }
      const auto* engine_value = field("engine");
      const auto engine_id = engine_value ? engine_value->TryGetLongValue() : std::nullopt;
      const auto engine = engine_id ? FlutterDesktopEngineForId(*engine_id) : nullptr;
      std::optional<int32_t> tab;
      if (const auto* tab_value = field("tab")) {
        const auto tab_id = tab_value->TryGetLongValue();
        if (!tab_id || *tab_id < 0 || *tab_id > INT32_MAX ||
            !browser_tabs_.contains(static_cast<int32_t>(*tab_id))) {
          result->Success();
          return;
        }
        tab = static_cast<int32_t>(*tab_id);
      }
      if (!parent || !IsWindow(parent) || !engine) {
        result->Success();
        return;
      }
      // A second modal request for the same owner belongs above the current one.
      if (!tab) {
        for (const auto& [id, dialog] : dialog_windows_) {
          if (dialog->modal() && dialog->parent() == parent && dialog->GetHandle()) {
            parent = dialog->GetHandle();
          }
        }
      }
      const auto* dismiss = field("dismissOnPageInput");
      auto dialog = std::make_unique<DialogWindow>(
          *this, parent, engine, tab, dismiss && *dismiss == EncodableValue(true));
      if (!dialog->Create(L"\u8F7B", {0, 0}, {320, 200})) {
        result->Success();
        return;
      }
      const auto id = dialog->view_id();
      dialog_windows_.emplace(id, std::move(dialog));
      result->Success(EncodableValue(id));
      return;
    }
    if (method == "layout") {
      const auto* value = field("id");
      const auto id = value ? value->TryGetLongValue().value_or(-1) : -1;
      const auto dialog = dialog_windows_.find(id);
      const auto* bounds = std::get_if<EncodableList>(field("bounds"));
      const auto* shadow = field("shadow");
      const bool shown = dialog != dialog_windows_.end() && bounds &&
          dialog->second->ShowRegions(
              *bounds, shadow ? shadow->TryGetLongValue().value_or(-1) : -1);
      result->Success(EncodableValue(shown));
      return;
    }
    if (method == "close") {
      if (call.arguments()) {
        CloseDialogWindow(call.arguments()->TryGetLongValue().value_or(-1));
      }
      result->Success();
      return;
    }
    result->NotImplemented();
  });
}

RECT FlutterWindow::DialogClientArea(HWND parent, std::optional<int32_t> tab) {
  RECT area{};
  if (!GetClientRect(parent, &area) || !tab) return area;
  auto* detached = WindowForTab(*tab);
  const UINT dpi = GetDpiForWindow(parent);
  if (detached && parent == detached->GetHandle()) {
    if (!detached->fullscreen) {
      area.top = MulDiv(detached->browser_top, dpi, 96);
      area.right -= MulDiv(detached->browser_right, dpi, 96);
    }
  } else if (!browser_fullscreen_) {
    area.top = BrowserContentTop();
    area.right -= MulDiv(quick_transfer_right_, dpi, 96);
  }
  return area;
}

void FlutterWindow::SyncTabDialog(DialogWindow& dialog) {
  const auto id = *dialog.tab();
  auto* detached = WindowForTab(id);
  const HWND parent = detached ? detached->GetHandle() : GetHandle();
  const bool show = IsPresentedTab(id) && IsWindowVisible(parent) && !IsIconic(parent);
  dialog.PresentWithTab(parent, show);
}

void FlutterWindow::SyncTabDialogs(int32_t tab) {
  for (const auto& [id, dialog] : dialog_windows_) {
    if (dialog->tab() == tab) SyncTabDialog(*dialog);
  }
}

void FlutterWindow::CloseTabDialogs(int32_t tab) {
  std::vector<int64_t> views;
  for (const auto& [id, dialog] : dialog_windows_) {
    if (dialog->tab() == tab) views.push_back(id);
  }
  for (const auto view : views) CloseDialogWindow(view);
}

void FlutterWindow::CloseDialogWindow(int64_t view) {
  const auto found = dialog_windows_.find(view);
  if (found == dialog_windows_.end()) return;
  auto dialog = std::move(found->second);
  dialog_windows_.erase(found);
  CloseOwnedDialogs(dialog->GetHandle());
}

void FlutterWindow::CloseOwnedDialogs(HWND owner) {
  if (!owner) return;
  for (auto it = dialog_windows_.begin(); it != dialog_windows_.end();) {
    const auto& [id, dialog] = *it;
    if (dialog->parent() == owner) {
      CloseDialogWindow(id);
      it = dialog_windows_.begin();
    } else {
      ++it;
    }
  }
}

void FlutterWindow::LayoutOwnedDialogs(HWND owner) {
  for (const auto& [id, dialog] : dialog_windows_) {
    if (dialog->parent() != owner) continue;
    if (dialog->modal()) dialog->Layout();
    else SyncTabDialog(*dialog);
  }
}

bool FlutterWindow::ActivateOwnedDialog(HWND owner) {
  DialogWindow* active = nullptr;
  for (const auto& [id, dialog] : dialog_windows_) {
    if (dialog->modal() && dialog->parent() == owner &&
        IsWindowVisible(dialog->GetHandle())) {
      active = dialog.get();
      owner = active->GetHandle();
    }
  }
  if (!active || !IsWindowEnabled(active->GetHandle())) return false;
  active->Activate();
  return true;
}

void FlutterWindow::SendCastWindowCommand(const std::string& command) {
  if (!browser_channel_) return;
  if (command == "open" || command == "remote") cast_window_.Show();
  browser_channel_->InvokeMethod("castWindowCommand",
      std::make_unique<flutter::EncodableValue>(command));
}

void FlutterWindow::ConfigureBrowserTabs() {
  using flutter::EncodableMap;
  using flutter::EncodableValue;
  browser_channel_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      flutter_controller_->engine()->messenger(), "clear_download/browser",
      &flutter::StandardMethodCodec::GetInstance());
  browser_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    const auto* args = call.arguments() ? std::get_if<EncodableMap>(call.arguments()) : nullptr;
    const auto& method = call.method_name();
    if (method == "castWindowState") {
      if (!args || !args->contains(EncodableValue("active")) ||
          !std::holds_alternative<bool>(args->at(EncodableValue("active")))) {
        result->Error("invalid_cast_state");
        return;
      }
      const auto flag = [&](const char* name) {
        const auto found = args->find(EncodableValue(name));
        return found != args->end() && found->second == EncodableValue(true);
      };
      const auto text = [&](const char* name) {
        const auto found = args->find(EncodableValue(name));
        const auto* value = found == args->end() ? nullptr :
            std::get_if<std::string>(&found->second);
        return value && !private_window_ ? WideTabTitle(*value) : std::wstring{};
      };
      result->Success(EncodableValue(cast_window_.Update(
          GetHandle(), flag("active"), flag("preventSleep"), flag("playing"),
          flag("playlist"), text("device"), text("title"))));
      return;
    }
    if (method == "castHide") {
      const bool hidden = cast_window_.Hide();
      if (hidden) {
        hidden_for_detached_tabs_ = false;
        if (auto* mini = WindowForTab(kCastRemoteTab); mini && mini->cast_mini) {
          mini->hidden_for_cast = true;
          ShowWindow(mini->GetHandle(), SW_HIDE);
        }
      }
      result->Success(EncodableValue(hidden));
      return;
    }
    if (method == "castShow") {
      if (cast_window_.active()) {
        cast_window_.Show();
      } else {
        ShowWindow(GetHandle(), IsIconic(GetHandle()) ? SW_RESTORE : SW_SHOW);
        SetForegroundWindow(GetHandle());
      }
      result->Success(EncodableValue(IsWindowVisible(GetHandle()) != FALSE));
      return;
    }
    if (method == "castExit") {
      cast_window_.Reset();
      if (auto* mini = WindowForTab(kCastRemoteTab); mini && mini->cast_mini) {
        CloseDetachedWindow(mini->view_id());
      }
      cast_exit_pending_ = PostMessageW(GetHandle(), WM_CLOSE, 0, 0) != FALSE;
      result->Success(EncodableValue(cast_exit_pending_));
      return;
    }
    if (method == "openDefaultBrowserSettings") {
      if (const auto error = OpenDefaultBrowserSettings(GetHandle())) {
        result->Error(error);
      } else {
        result->Success();
      }
      return;
    }
    if (method == "pickQuickTransferPaths" || method == "pickPlaybackFile") {
      if (!args) {
        result->Error("invalid_picker_options");
        return;
      }
      const auto mode = args->find(EncodableValue("folder"));
      const auto* folder = mode == args->end() ? nullptr : std::get_if<bool>(&mode->second);
      if (!folder) {
        result->Error("invalid_picker_options");
        return;
      }
      const auto start = args->find(EncodableValue("initial"));
      const auto* initial = start == args->end() ? nullptr : std::get_if<std::string>(&start->second);
      flutter::EncodableList paths;
      if (FAILED(PickLocalPaths(GetHandle(), *folder, method == "pickPlaybackFile",
                                initial, paths))) {
        result->Error("picker_failed");
        return;
      }
      result->Success(EncodableValue(std::move(paths)));
      return;
    }
    if (method == "evaluateBergamot") {
      if (!args) {
        result->Success();
        return;
      }
      const auto entry = args->find(EncodableValue("script"));
      const auto* script = entry == args->end() ? nullptr :
          std::get_if<std::string>(&entry->second);
      const auto directory = args->find(EncodableValue("modelDirectory"));
      const auto* model_path = directory == args->end() ? nullptr :
          std::get_if<std::string>(&directory->second);
      if (!script || script->empty() || bergamot_opening_ ||
          script->size() > lightly::PageTranslationObserver::kMaxScriptBytes) {
        result->Success();
        return;
      }
      auto reply = std::shared_ptr<flutter::MethodResult<EncodableValue>>(std::move(result));
      auto evaluate = [this, script = *script, reply,
                       lifetime = std::weak_ptr<int>(browser_lifetime_)](
                          CefRefPtr<CefBrowser> browser) {
        if (lifetime.expired()) {
          if (browser && browser->IsValid()) browser->GetHost()->CloseBrowser(true);
          return;
        }
        bergamot_opening_ = false;
        bergamot_browser_ = browser;
        if (!GetLiveBrowserMainFrame(browser)) {
          reply->Success();
          return;
        }
        bergamot_registration_ = lightly::PageTranslationObserver::Evaluate(
            browser->GetHost(), std::move(script), [reply, lifetime](std::string value) {
              if (lifetime.expired()) return;
              if (value.empty()) reply->Success();
              else reply->Success(EncodableValue(std::move(value)));
            }, true, false);
        if (!bergamot_registration_) reply->Success();
      };
      if (model_path) {
        bergamot_registration_ = nullptr;
        if (bergamot_browser_ && bergamot_browser_->IsValid()) {
          bergamot_browser_->GetHost()->CloseBrowser(true);
        }
        bergamot_opening_ = true;
        OpenBergamotBrowser(CefString(*model_path).ToWString(),
                            std::move(evaluate));
      } else {
        evaluate(bergamot_browser_);
      }
      return;
    }
    const auto id_key = EncodableValue("id");
    if (!args || !args->contains(id_key) || !std::holds_alternative<int32_t>(args->at(id_key))) {
      result->Error("invalid_tab");
      return;
    }
    const auto id = std::get<int32_t>(args->at(id_key));
    if (method == "controlBrowserFileDownload") {
      const auto download = args->find(EncodableValue("downloadId"));
      const auto download_id = download == args->end() ? 0 :
          download->second.TryGetLongValue().value_or(0);
      const auto entry = args->find(EncodableValue("action"));
      const auto* action = entry == args->end() ? nullptr :
          std::get_if<std::string>(&entry->second);
      result->Success(EncodableValue(
          id == -1 && !private_window_ && GetHandle() == download_window &&
          download_id > 0 && action && ControlCefBrowserDownload(download_id, *action)));
      return;
    }
    const auto view_arg = args->find(EncodableValue("viewId"));
    const auto view_id = view_arg == args->end() ? 0 :
        view_arg->second.TryGetLongValue().value_or(0);
    if (method == "castMini") {
      const auto create = args->find(EncodableValue("create"));
      const auto topmost = args->find(EncodableValue("topmost"));
      if (id != kCastRemoteTab || create == args->end() ||
          !std::holds_alternative<bool>(create->second) || topmost == args->end() ||
          !std::holds_alternative<bool>(topmost->second)) {
        result->Error("invalid_cast_mini");
        return;
      }
      const bool pinned = std::get<bool>(topmost->second);
      auto* current = WindowForTab(kCastRemoteTab);
      if (std::get<bool>(create->second)) {
        const auto engine = args->find(EncodableValue("engineId"));
        if ((current && current->cast_mini) || engine == args->end() ||
            !engine->second.TryGetLongValue()) {
          result->Success();
          return;
        }
        auto mini = DetachTab(id, 0, 0, engine->second.LongValue(), DragSourceView(0), pinned);
        if (std::holds_alternative<EncodableMap>(mini)) result->Success(mini);
        else result->Success();
        return;
      }
      result->Success(EncodableValue(
          current && current->cast_mini && current->view_id() == view_id &&
          SetWindowPos(current->GetHandle(), pinned ? HWND_TOPMOST : HWND_NOTOPMOST,
                       0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE)));
      return;
    }
    if (method == "windowHandle") {
      result->Success(EncodableValue(static_cast<int64_t>(
          reinterpret_cast<intptr_t>(GetHandle()))));
      return;
    }
    if (method == "assignDetachedTab") {
      result->Success(EncodableValue(AssignDetachedTab(id, view_id)));
      return;
    }
    if (method == "closeDetachedWindow") {
      result->Success(EncodableValue(CloseDetachedWindow(view_id)));
      return;
    }
    if (method == "focusDetachedTab" || method == "selectDetachedTab" ||
        method == "detachedWindowCommand" || method == "setDetachedPageVisible") {
      const auto window = detached_windows_.find(view_id);
      auto* tab = window != detached_windows_.end() ? window->second.get() : WindowForTab(id);
      if (!tab) {
        result->Success(EncodableValue(false));
        return;
      }
      const auto handle = tab->GetHandle();
      if (method == "selectDetachedTab" || method == "setDetachedPageVisible") {
        const auto previous = tab->active_tab;
        const auto value = [&](const char* key, int fallback) {
          const auto entry = args->find(EncodableValue(key));
          const auto* integer = entry == args->end() ? nullptr : std::get_if<int32_t>(&entry->second);
          return integer ? std::clamp(*integer, 0, 2000) : fallback;
        };
        if (method == "setDetachedPageVisible") {
          const auto visible = args->find(EncodableValue("visible"));
          if (visible == args->end() || !std::holds_alternative<bool>(visible->second)) {
            result->Success(EncodableValue(false));
            return;
          }
          if (previous == id || previous == -2) {
            tab->active_tab = std::get<bool>(visible->second) ? id : -2;
          }
        } else {
          if (previous != id) {
            CaptureTabPreview(previous);
            tab->SetFullscreen(false);
            if (tab->menu_pane) {
              SetWindowRgn(std::exchange(tab->menu_pane, nullptr), nullptr, TRUE);
            }
          }
          tab->active_tab = id;
          tab->browser_top = value("top", tab->browser_top);
          tab->browser_right = value("right", tab->browser_right);
          if (const auto drop = args->find(EncodableValue("drop")); drop != args->end()) {
            tab->quick_transfer_drop = drop->second == EncodableValue(true);
          }
        }
        LayoutDetachedTab(previous);
        LayoutDetachedTab(tab->active_tab);
        if (tab->active_tab == -2 && previous != -2) {
          lightly::RestoreFlutterCursor(handle);
        }
      } else if (method == "detachedWindowCommand") {
        const auto entry = args->find(EncodableValue("command"));
        const auto* command = entry == args->end() ? nullptr : std::get_if<std::string>(&entry->second);
        if (command && *command == "drag") {
          POINT cursor{};
          if (GetCursorPos(&cursor) && (GetAsyncKeyState(VK_LBUTTON) & 0x8000)) {
            ReleaseCapture();
            PostMessageW(handle, WM_NCLBUTTONDOWN, HTCAPTION, MAKELPARAM(cursor.x, cursor.y));
          }
        } else if (command && *command == "exit") {
          PostMessageW(handle, WM_CLOSE, 0, 0);
        } else if (command) {
          const auto action = *command == "minimize" ? SC_MINIMIZE :
              IsZoomed(handle) ? SC_RESTORE : SC_MAXIMIZE;
          PostMessageW(handle, WM_SYSCOMMAND, action, 0);
        }
      } else {
        if (const auto label = args->find(EncodableValue("title")); label != args->end()) {
          if (const auto* title = std::get_if<std::string>(&label->second)) {
            const auto wide = WideTabTitle(*title);
            if (!wide.empty()) SetWindowTextW(handle, wide.c_str());
          }
        }
        ShowWindow(handle, IsIconic(handle) ? SW_RESTORE : SW_SHOW);
        SetForegroundWindow(handle);
      }
      result->Success(EncodableValue(true));
      return;
    }
    if (method == "quickTransferClipboardFiles") {
      if (!OpenClipboard(GetHandle())) {
        result->Error("clipboard_unavailable");
        return;
      }
      auto paths = TransferPathsFromDrop(
          reinterpret_cast<HDROP>(GetClipboardData(CF_HDROP)));
      CloseClipboard();
      result->Success(EncodableValue(std::move(paths)));
      return;
    }
    if (method == "setQuickTransferLayout") {
      const auto integer = [&](const char* key) {
        const auto entry = args->find(EncodableValue(key));
        const auto* value = entry == args->end() ? nullptr : std::get_if<int32_t>(&entry->second);
        return value ? std::clamp(*value, 0, 32768) : 0;
      };
      const auto entry = args->find(EncodableValue("drop"));
      const auto* drop = entry == args->end() ? nullptr : std::get_if<bool>(&entry->second);
      quick_transfer_right_ = integer("right");
      quick_transfer_top_ = integer("top");
      quick_transfer_drop_ = drop && *drop;
      LayoutBrowserTab();
      result->Success(EncodableValue(true));
      return;
    }
    if (method == "tabDragStart" || method == "tabDragImage") {
      if (method == "tabDragStart") {
        const auto label = args->find(EncodableValue("title"));
        const auto* title = label == args->end() ? nullptr : std::get_if<std::string>(&label->second);
        tab_drag_preview_ = std::make_unique<TabDragPreview>(
            id, title ? WideTabTitle(*title) : std::wstring{});
        if (const auto tab = browser_tabs_.find(id); tab != browser_tabs_.end()) {
          const auto frame = GetLiveBrowserMainFrame(tab->second.browser);
          if (frame && !tab->second.preview_image.empty() &&
              tab->second.preview_url == frame->GetURL().ToString()) {
            tab_drag_preview_->SetBrowserImage(tab->second.preview_image);
          }
          CaptureTabPreview(id, true);
        }
        const auto live = args->find(EncodableValue("liveVideo"));
        if (live != args->end() && live->second == EncodableValue(true)) {
          const auto source = DragSourceView(view_id);
          const auto detached = WindowForTab(id);
          tab_drag_preview_->SetLiveImage(source ? GetAncestor(source, GA_ROOT) : nullptr,
                                        detached ? detached->browser_top :
                                            MulDiv(BrowserContentTop(), 96, GetDpiForWindow(GetHandle())));
        }
        tab_drag_preview_->Move();
      } else if (tab_drag_preview_ && tab_drag_preview_->id == id) {
        const auto entry = args->find(EncodableValue("image"));
        if (entry != args->end()) {
          if (const auto* bytes = std::get_if<std::vector<uint8_t>>(&entry->second)) {
            tab_drag_preview_->SetImage(*bytes);
          }
        }
      }
      result->Success();
      return;
    }
    if (method == "tabStripBounds" || method == "tabDragUpdate" ||
        method == "tabDragDrop" || method == "tabDragCancel") {
      const auto number = [&](const char* key) {
        const auto entry = args->find(EncodableValue(key));
        const auto* value = entry == args->end() ? nullptr : std::get_if<double>(&entry->second);
        return value && std::isfinite(*value) ? *value : 0.0;
      };
      if (method == "tabStripBounds") {
        tab_strip_bounds_ = {number("left"), number("top"), number("right"), number("bottom")};
      } else if (method == "tabDragCancel") {
        tab_drag_preview_.reset();
        ClearTabDragTarget();
      } else {
        const auto source = DragSourceView(view_id);
        const auto [target, x] = TabDropTarget(number("x"), number("y"), source);
        if (method == "tabDragDrop") {
          tab_drag_preview_.reset();
          ClearTabDragTarget();
          std::optional<int64_t> same_engine;
          if (source && std::abs(number("x")) <= 100000 && std::abs(number("y")) <= 100000) {
            const auto scale = GetDpiForWindow(source) / 96.0;
            POINT point{std::lround(number("x") * scale), std::lround(number("y") * scale)};
            if (ClientToScreen(source, &point)) {
              const auto root = GetAncestor(WindowFromPoint(point), GA_ROOT);
              if (root == GetHandle() && view_id != 0) {
                auto local = point;
                const auto home = DragSourceView(0);
                const auto dpi = GetDpiForWindow(home);
                if (dpi && ScreenToClient(home, &local) &&
                    local.x * 96.0 / dpi >= tab_strip_bounds_.left &&
                    local.x * 96.0 / dpi < tab_strip_bounds_.right &&
                    local.y * 96.0 / dpi >= tab_strip_bounds_.top &&
                    local.y * 96.0 / dpi < tab_strip_bounds_.bottom) same_engine = 0;
              }
              for (const auto& [view, window] : detached_windows_) {
                if (view == view_id || window->cast_mini || root != window->GetHandle()) continue;
                auto local = point;
                if (ScreenToClient(window->view_handle(), &local) && local.y >= 0 &&
                    local.y < MulDiv(42, GetDpiForWindow(window->view_handle()), 96)) {
                  same_engine = view;
                }
                break;
              }
            }
          }
          if (same_engine && AssignDetachedTab(id, *same_engine)) {
            result->Success(EncodableValue(EncodableMap{
                {EncodableValue("targetViewId"), EncodableValue(*same_engine)}}));
            return;
          }
          if (target && id >= 0) {
            result->Success(EncodableValue(MoveBrowserTab(id, *target, x, *args)));
          } else if (const auto engine = args->find(EncodableValue("engineId"));
                     engine != args->end() &&
                     (std::holds_alternative<int64_t>(engine->second) ||
                      std::holds_alternative<int32_t>(engine->second))) {
            result->Success(DetachTab(id, number("x"), number("y"), engine->second.LongValue(), source));
          } else {
            result->Success(EncodableValue(false));
          }
          return;
        }
        if (tab_drag_preview_ && tab_drag_preview_->id == id) tab_drag_preview_->Move();
        const auto target_window = target ? target->GetHandle() : nullptr;
        if (tab_drag_target_ != target_window) ClearTabDragTarget();
        if (target && id >= 0) {
          tab_drag_target_ = target_window;
          const auto pinned = args->find(EncodableValue("pinned"));
          target->browser_channel_->InvokeMethod("tabDragHover", std::make_unique<EncodableValue>(
              EncodableMap{{EncodableValue("x"), EncodableValue(x)},
                           {EncodableValue("pinned"), pinned == args->end() ? EncodableValue(false) : pinned->second}}));
        }
      }
      result->Success();
      return;
    }
    if (method == "showBookmarksBar" || method == "hideBookmarksBar") {
      bookmarks_bar_visible_ = method == "showBookmarksBar";
      LayoutBrowserTab();
      result->Success();
      return;
    }
    if (method == "privacyPreferences" || method == "setPrivacyPreference" ||
        method == "setCookieException" || method == "removeCookieException") {
      constexpr char kCookieMode[] = "profile.cookie_controls_mode";
      constexpr char kCookieExceptions[] = "profile.content_settings.exceptions.cookies";
      auto context = GetBrowserContext();
      if (!context) {
        result->Error("runtime_unavailable");
        return;
      }
      const auto argument = [&](const char* key) -> const EncodableValue* {
        const auto found = args->find(EncodableValue(key));
        return found == args->end() ? nullptr : &found->second;
      };
      auto exception_pref = context->GetPreference(kCookieExceptions);
      auto exceptions = exception_pref && exception_pref->GetType() == VTYPE_DICTIONARY
          ? exception_pref->GetDictionary() : nullptr;
      if (method == "privacyPreferences") {
        EncodableMap state;
        auto cookie_mode = context->GetPreference(kCookieMode);
        auto https_only = context->GetPreference(kHttpsOnly);
        auto https_balanced = context->GetPreference(kHttpsBalanced);
        if (cookie_mode && cookie_mode->GetType() == VTYPE_INT) {
          state.emplace(EncodableValue("blockThirdParty"), EncodableValue(cookie_mode->GetInt() == 1));
          state.emplace(EncodableValue("cookieWritable"), EncodableValue(context->CanSetPreference(kCookieMode)));
        }
        if (https_only && https_only->GetType() == VTYPE_BOOL) {
          state.emplace(EncodableValue("httpsOnly"), EncodableValue(https_only->GetBool()));
          state.emplace(EncodableValue("httpsWritable"), EncodableValue(context->CanSetPreference(kHttpsOnly)));
        }
        if (https_balanced && https_balanced->GetType() == VTYPE_BOOL) {
          state.emplace(EncodableValue("httpsBalanced"), EncodableValue(https_balanced->GetBool()));
          state.emplace(EncodableValue("httpsBalancedWritable"), EncodableValue(context->CanSetPreference(kHttpsBalanced)));
        }
        if (exceptions) {
          CefDictionaryValue::KeyList keys;
          exceptions->GetKeys(keys);
          flutter::EncodableList sites;
          for (const auto& key : keys) {
            const auto pattern = key.ToString();
            auto rule = exceptions->GetDictionary(key);
            if (pattern.starts_with("*,") && pattern != "*,*" && rule &&
                rule->GetInt("setting") == 1) {
              sites.emplace_back(pattern.substr(2));
            }
          }
          state.emplace(EncodableValue("cookieExceptions"), EncodableValue(std::move(sites)));
          state.emplace(EncodableValue("exceptionsWritable"),
                        EncodableValue(context->CanSetPreference(kCookieExceptions)));
        }
        result->Success(EncodableValue(std::move(state)));
        return;
      }
      const char* preference = nullptr;
      auto value = CefValue::Create();
      if (method == "setPrivacyPreference") {
        const auto* key = std::get_if<std::string>(argument("key"));
        const auto* enabled = std::get_if<bool>(argument("enabled"));
        if (key && enabled) {
          if (*key == "blockThirdParty") {
            preference = kCookieMode;
            value->SetInt(*enabled ? 1 : 0);
          } else if (*key == "httpsOnly") {
            preference = kHttpsOnly;
            value->SetBool(*enabled);
          } else if (*key == "httpsBalanced") {
            preference = kHttpsBalanced;
            value->SetBool(*enabled);
          }
        }
      } else if (exceptions) {
        const auto* site = std::get_if<std::string>(argument("site"));
        if (site && method == "removeCookieException") {
          const auto key = "*," + *site;
          const auto rule = exceptions->GetDictionary(key);
          if (key != "*,*" && rule && rule->GetInt("setting") == 1 &&
              exceptions->Remove(key)) {
            preference = kCookieExceptions;
          }
        } else if (site) {
          CefURLParts parts;
          if (AllowBrowserTabUrl(*site) && CefParseURL(*site, parts) &&
              CefString(&parts.username).empty() && CefString(&parts.password).empty()) {
            const auto scheme = CefString(&parts.scheme).ToString();
            const auto host = CefString(&parts.host).ToString();
            auto port = CefString(&parts.port).ToString();
            if (port.empty()) port = scheme == "https" ? "443" : "80";
            const auto key = "*," + scheme + "://" + host + ":" + port;
            auto rule = CefDictionaryValue::Create();
            rule->SetInt("setting", 1);
            if (exceptions->SetDictionary(key, rule)) preference = kCookieExceptions;
          }
        }
        if (preference) value->SetDictionary(exceptions->Copy(false));
      }
      CefString error;
      if (!preference || !context->CanSetPreference(preference) ||
          !context->SetPreference(preference, value, error)) {
        result->Error("privacy_setting_unavailable");
        return;
      }
      result->Success();
      return;
    }
    if (method == "defaultAudioInput") {
      result->Success(EncodableValue(DefaultAudioInput()));
      return;
    }
    if (method == "openWindowsSoundSettings") {
      const auto opened = ShellExecuteW(GetHandle(), L"open", L"ms-settings:sound",
                                        nullptr, nullptr, SW_SHOWNORMAL);
      if (reinterpret_cast<INT_PTR>(opened) > 32) result->Success();
      else result->Error("sound_settings_unavailable");
      return;
    }
    if (method == "testSiteMicrophone") {
      const auto found = browser_tabs_.find(id);
      const auto entry = args->find(EncodableValue("origin"));
      const auto* expected = entry == args->end() ? nullptr :
          std::get_if<std::string>(&entry->second);
      if (!WindowForTab(id) && id != active_browser_tab_) {
        result->Error("page_unavailable");
        return;
      }
      if (found == browser_tabs_.end() || found->second.site_panel == SitePanel::closed || !expected) {
        result->Error("page_unavailable");
        return;
      }
      auto& tab = found->second;
      const auto frame = GetLiveBrowserMainFrame(tab.browser);
      CefURLParts page, requested;
      if (!frame || !CefParseURL(frame->GetURL(), page) ||
          !CefParseURL(*expected, requested) ||
          CefString(&page.origin) != CefString(&requested.origin) ||
          CefString(&page.scheme) != "https") {
        result->Success(EncodableValue("OriginChanged"));
        return;
      }
      const auto host = tab.browser->GetHost();
      const auto context = host->GetRequestContext();
      const CefString origin(&page.origin);
      if (!context || context->GetContentSetting(origin, origin,
            CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_MIC) != CEF_CONTENT_SETTING_VALUE_ALLOW) {
        result->Success(EncodableValue("PermissionRequired"));
        return;
      }
      std::shared_ptr<flutter::MethodResult<EncodableValue>> reply(std::move(result));
      const auto observer = CefRefPtr<MicrophoneTestObserver>(new MicrophoneTestObserver(
          *expected, [reply, lifetime = std::weak_ptr<int>(browser_lifetime_)](std::string status) {
            if (!lifetime.expired()) reply->Success(EncodableValue(std::move(status)));
          }));
      tab.microphone_test_registration = host->AddDevToolsMessageObserver(observer);
      if (tab.microphone_test_registration) observer->Start(host);
      else reply->Error("diagnostic_unavailable");
      return;
    }
    if (method == "openCurrentSitePanel" || method == "closeCurrentSitePanel" ||
        method == "parkCurrentSitePanel") {
      const auto found = browser_tabs_.find(id);
      if (found == browser_tabs_.end()) {
        result->Success();
        return;
      }
      auto& tab = found->second;
      if (method == "closeCurrentSitePanel") {
        tab.site_panel = SitePanel::closed;
        tab.microphone_test_registration = nullptr;
        if (id == active_browser_tab_) LayoutBrowserTab();
        LayoutDetachedTab(id);
        result->Success();
        return;
      }
      if (method == "parkCurrentSitePanel") {
        if (tab.site_panel == SitePanel::live) {
          tab.site_panel = SitePanel::parked;
          if (id == active_browser_tab_) LayoutBrowserTab();
          LayoutDetachedTab(id);
        }
        result->Success();
        return;
      }
      if (!IsPresentedTab(id)) {
        result->Success();
        return;
      }
      const auto expected = args->find(EncodableValue("origin"));
      const auto* origin = expected == args->end() ? nullptr :
          std::get_if<std::string>(&expected->second);
      const auto host = tab.browser->GetHost();
      const auto entry = host->GetVisibleNavigationEntry();
      CefURLParts location;
      CefURLParts requested;
      std::string connection = "unknown";
      if (origin && entry && tab.failed_url.empty() &&
          CefParseURL(entry->GetURL(), location) && CefParseURL(*origin, requested) &&
          CefString(&location.origin) == CefString(&requested.origin)) {
        const CefString scheme(&location.scheme);
        if (scheme == "http") {
          connection = "unencrypted";
        } else if (scheme == "https") {
          const auto ssl = entry->GetSSLStatus();
          if (ssl && ssl->IsSecureConnection()) {
            constexpr unsigned certificate_errors = 0xffff | CERT_STATUS_CT_COMPLIANCE_FAILED;
            connection = (ssl->GetCertStatus() & certificate_errors) != 0 ||
                    ssl->GetContentStatus() != SSL_CONTENT_NORMAL_CONTENT
                ? "warning" : "encrypted";
          }
        }
      }
      // The tab-owned dialog stays above CEF. Only the fallback route needs
      // the page parked, with the tab still selected for site diagnostics.
      tab.site_panel = SitePanel::live;
      result->Success(EncodableValue(connection));
      return;
    }
    if (method == "sitePermissionRules" || method == "removeSitePermissionRule") {
      auto context = GetBrowserContext();
      if (!context) {
        result->Error("runtime_unavailable");
        return;
      }
      const auto argument = [&](const char* name) -> const std::string* {
        const auto it = args->find(EncodableValue(name));
        return it == args->end() ? nullptr : std::get_if<std::string>(&it->second);
      };
      const auto* permission = argument("permission");
      const auto* pattern = argument("pattern");
      const auto* decision = argument("decision");
      const bool remove = method == "removeSitePermissionRule";
      const std::pair<const char*, const char*> preferences[] = {
          {"camera", "profile.content_settings.exceptions.media_stream_camera"},
          {"microphone", "profile.content_settings.exceptions.media_stream_mic"},
          {"location", "profile.content_settings.exceptions.geolocation"},
          {"popups", "profile.content_settings.exceptions.popups"},
      };
      flutter::EncodableList rules;
      for (const auto& [name, preference] : preferences) {
        if (remove && (!permission || *permission != name)) continue;
        const auto value = context->GetPreference(preference);
        const auto entries = value ? value->GetDictionary() : nullptr;
        if (!entries) continue;
        const bool writable = context->CanSetPreference(preference);
        CefDictionaryValue::KeyList keys;
        entries->GetKeys(keys);
        for (const auto& key : keys) {
          const auto rule_pattern = key.ToString();
          if (rule_pattern == "*,*" || (remove && (!pattern || *pattern != rule_pattern))) continue;
          const auto rule = entries->GetDictionary(key);
          const int setting = rule ? rule->GetInt("setting") : 0;
          if (setting != 1 && setting != 2) continue;
          const std::string rule_decision = setting == 1 ? "allow" : "block";
          if (remove) {
            if (writable && decision && *decision == rule_decision && entries->Remove(key)) {
              auto updated = CefValue::Create();
              updated->SetDictionary(entries->Copy(false));
              CefString error;
              if (context->SetPreference(preference, updated, error)) {
                result->Success();
                return;
              }
            }
            result->Error("permission_rule_not_removed");
            return;
          }
          rules.emplace_back(EncodableMap{
              {EncodableValue("permission"), EncodableValue(name)},
              {EncodableValue("pattern"), EncodableValue(rule_pattern)},
              {EncodableValue("decision"), EncodableValue(rule_decision)},
              {EncodableValue("writable"), EncodableValue(writable)},
          });
        }
      }
      if (remove) result->Error("permission_rule_not_found");
      else result->Success(EncodableValue(std::move(rules)));
      return;
    }
    if (method == "siteCookieHosts" || method == "sitePermissions" ||
        method == "resetSitePermissions" || method == "setSitePermission" ||
        method == "clearSiteStorage" ||
        method == "clearSiteCookies") {
      const bool list_hosts = method == "siteCookieHosts";
      const auto origin_entry = args->find(EncodableValue("origin"));
      const auto* input = origin_entry == args->end() ? nullptr :
          std::get_if<std::string>(&origin_entry->second);
      CefURLParts parts;
      if (!list_hosts &&
          (!input || !AllowBrowserTabUrl(*input) || !CefParseURL(*input, parts) ||
           !CefString(&parts.username).empty() || !CefString(&parts.password).empty())) {
        result->Error("invalid_site_origin");
        return;
      }
      auto context = GetBrowserContext();
      if (!context) {
        result->Error("runtime_unavailable");
        return;
      }
      const CefString origin(&parts.origin);
      if (method == "sitePermissions" || method == "resetSitePermissions" ||
          method == "setSitePermission") {
        const std::pair<const char*, cef_content_setting_types_t> permissions[] = {
            {"camera", CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_CAMERA},
            {"microphone", CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_MIC},
            {"location", CEF_CONTENT_SETTING_TYPE_GEOLOCATION},
            {"popups", CEF_CONTENT_SETTING_TYPE_POPUPS},
        };
        if (method == "setSitePermission") {
          const auto key_entry = args->find(EncodableValue("permission"));
          const auto value_entry = args->find(EncodableValue("value"));
          const auto* key = key_entry == args->end() ? nullptr :
              std::get_if<std::string>(&key_entry->second);
          const auto* value = value_entry == args->end() ? nullptr :
              std::get_if<std::string>(&value_entry->second);
          if (key && value && (*value == "allow" || *value == "block" || *value == "default")) {
            for (const auto& [name, type] : permissions) {
              if (*key != name) continue;
              context->SetContentSetting(origin, origin, type,
                  *value == "allow" ? CEF_CONTENT_SETTING_VALUE_ALLOW :
                  *value == "block" ? CEF_CONTENT_SETTING_VALUE_BLOCK :
                                      CEF_CONTENT_SETTING_VALUE_DEFAULT);
              result->Success();
              return;
            }
          }
          result->Error("invalid_site_permission");
          return;
        }
        EncodableMap state;
        for (const auto& [name, type] : permissions) {
          if (method == "resetSitePermissions") {
            context->SetContentSetting(origin, origin, type, CEF_CONTENT_SETTING_VALUE_DEFAULT);
          } else {
            const auto setting = context->GetContentSetting(origin, origin, type);
            const char* value = setting == CEF_CONTENT_SETTING_VALUE_ALLOW ? "allow" :
                setting == CEF_CONTENT_SETTING_VALUE_BLOCK ? "block" :
                setting == CEF_CONTENT_SETTING_VALUE_ASK ? "ask" : "default";
            state.emplace(EncodableValue(name), EncodableValue(value));
          }
        }
        result->Success(EncodableValue(state));
        return;
      }

      std::shared_ptr<flutter::MethodResult<EncodableValue>> reply(std::move(result));
      const std::weak_ptr<int> lifetime = browser_lifetime_;
      auto complete = [reply, lifetime](bool ok) {
        if (lifetime.expired()) return;
        if (ok) reply->Success();
        else reply->Error("site_data_operation_failed");
      };
      if (method == "clearSiteStorage") {
        ClearCefSiteStorage(GetHandle(), context, origin.ToString(), std::move(complete));
        return;
      }
      auto manager = context->GetCookieManager(nullptr);
      if (!manager) {
        complete(false);
        return;
      }
      // A visitor can be destroyed on a failed start or for an empty store.
      const auto started = std::make_shared<bool>(false);
      if (list_hosts) {
        *started = manager->VisitAllCookies(new SiteCookieVisitor({},
            [reply, lifetime, started](std::set<std::string> hosts) {
              if (!*started || lifetime.expired()) return;
              flutter::EncodableList sites;
              for (const auto& host : hosts) sites.emplace_back(host);
              reply->Success(EncodableValue(std::move(sites)));
            }));
      } else {
        *started = manager->VisitAllCookies(new SiteCookieVisitor(
            CefString(&parts.host).ToString(),
            [manager, complete, started](std::set<std::string>) {
              if (*started && !manager->FlushStore(
                    new CacheClearedCallback([complete] { complete(true); }))) {
                complete(false);
              }
            }));
      }
      if (!*started) complete(false);
      return;
    }
    if (method == "clearBrowsingData") {
      const auto entry = args->find(EncodableValue("type"));
      const auto* type = entry == args->end() ? nullptr :
          std::get_if<std::string>(&entry->second);
      if (!type || (*type != "cookies" && *type != "cache")) {
        result->Error("invalid_data_type");
        return;
      }
      auto context = GetBrowserContext();
      if (!context) {
        result->Error("runtime_unavailable");
        return;
      }
      std::shared_ptr<flutter::MethodResult<EncodableValue>> reply(std::move(result));
      auto done = [reply, lifetime = std::weak_ptr<int>(browser_lifetime_)](bool ok) {
        if (lifetime.expired()) return;
        if (ok) {
          reply->Success();
        } else {
          reply->Error("clear_browsing_data_failed");
        }
      };
      if (*type == "cache") {
        context->ClearHttpCache(new CacheClearedCallback([done] { done(true); }));
      } else {
        auto cookies = context->GetCookieManager(nullptr);
        if (!cookies || !cookies->DeleteCookies({}, {}, new CookiesClearedCallback(done))) {
          done(false);
        }
      }
      return;
    }
    if (method == "bilibiliBrowserSession") {
      if (private_window_) result->Success();
      else ReadBilibiliBrowserSession(std::move(result));
      return;
    }
    if (method == "takeDownloads") {
      flutter::EncodableList items;
      for (const auto& [tab, url, name] : pending_downloads_) {
        items.emplace_back(EncodableMap{
            {EncodableValue("id"), EncodableValue(tab)},
            {EncodableValue("url"), EncodableValue(url)},
            {EncodableValue("name"), EncodableValue(name)},
        });
      }
      pending_downloads_.clear();
      result->Success(EncodableValue(items));
      return;
    }
    if (method == "castState") {
      const auto json_key = EncodableValue("json");
      const auto frame_key = EncodableValue("frameId");
      if (!args->contains(json_key) || !args->contains(frame_key) ||
          !std::holds_alternative<std::string>(args->at(json_key)) ||
          !std::holds_alternative<std::string>(args->at(frame_key))) {
        result->Error("invalid_cast_state");
        return;
      }
      const auto tab = browser_tabs_.find(id);
      const auto frame = tab != browser_tabs_.end() && tab->second.browser
          ? tab->second.browser->GetFrameByIdentifier(
                std::get<std::string>(args->at(frame_key)))
          : nullptr;
      if (!frame || !frame->IsValid()) {
        result->Error("cast_frame_closed");
        return;
      }
      const auto parsed = CefParseJSON(
          std::get<std::string>(args->at(json_key)), JSON_PARSER_RFC);
      if (!parsed || parsed->GetType() != VTYPE_DICTIONARY) {
        result->Error("invalid_cast_state");
        return;
      }
      const auto state = CefWriteJSON(parsed, JSON_WRITER_DEFAULT).ToString();
      frame->ExecuteJavaScript(
          "document.dispatchEvent(new CustomEvent('clear-download-cast-state', "
          "{detail:" + state + "}));", frame->GetURL(), 1);
      result->Success();
      return;
    }
    if (method == "windowsCast") {
      const auto opened = ShellExecuteW(GetHandle(), L"open", L"ms-settings:display",
                                        nullptr, nullptr, SW_SHOWNORMAL);
      if (reinterpret_cast<INT_PTR>(opened) > 32) result->Success();
      else result->Error("windows_cast_unavailable");
      return;
    }
    if (method == "newWindow" || method == "showDownloads") {
      PostThreadMessageW(GetCurrentThreadId(),
          method == "newWindow" ? kNewWindow : kShowDownloads,
          method == "newWindow" && private_window_, 0);
      result->Success();
      return;
    }
    if (method == "windowState") {
      result->Success(EncodableValue(IsZoomed(GetHandle()) != FALSE));
      return;
    }
    if (method == "dragWindow") {
      POINT cursor{};
      if (GetCursorPos(&cursor) && (GetAsyncKeyState(VK_LBUTTON) & 0x8000)) {
        ReleaseCapture();
        PostMessageW(GetHandle(), WM_NCLBUTTONDOWN, HTCAPTION,
                     MAKELPARAM(cursor.x, cursor.y));
      }
      result->Success();
      return;
    }
    if (method == "minimize" || method == "maximize" || method == "exit") {
      const auto command = method == "minimize" ? SC_MINIMIZE :
          method == "exit" ? SC_CLOSE : IsZoomed(GetHandle()) ? SC_RESTORE : SC_MAXIMIZE;
      PostMessageW(GetHandle(), method == "exit" ? WM_CLOSE : WM_SYSCOMMAND, command, 0);
      result->Success();
      return;
    }
    auto existing = browser_tabs_.find(id);
    if (method == "continueCertificateRequest") {
      const auto entry = args->find(EncodableValue("request"));
      const auto request = entry == args->end() ? 0 :
          entry->second.TryGetLongValue().value_or(0);
      result->Success(EncodableValue(
          request > 0 && IsPresentedTab(id) && existing != browser_tabs_.end() &&
          ContinueCefCertificateRequest(existing->second.browser, request)));
      return;
    }
    if (method == "setTranslationComparison") {
      const auto entry = args->find(EncodableValue("enabled"));
      const auto* enabled = entry == args->end() ? nullptr :
          std::get_if<bool>(&entry->second);
      const auto url_entry = args->find(EncodableValue("url"));
      const auto* expected_url = url_entry == args->end() ? nullptr :
          std::get_if<std::string>(&url_entry->second);
      const auto frame = existing == browser_tabs_.end() ? nullptr :
          GetLiveBrowserMainFrame(existing->second.browser);
      if (enabled && expected_url && frame) {
        const auto url = frame->GetURL().ToString();
        if (url.substr(0, url.find('#')) == *expected_url) {
          existing->second.translation_comparison = *enabled;
        }
      }
      result->Success();
      return;
    }
    const bool wait_for_translation = method == "waitPageTranslation";
    const bool compare_translation = method == "comparePageTranslation";
    if (method == "evaluatePageTranslation" || wait_for_translation || compare_translation) {
      const auto entry = args->find(EncodableValue("script"));
      const auto* script = entry == args->end() ? nullptr :
          std::get_if<std::string>(&entry->second);
      if (existing == browser_tabs_.end() || !script || script->empty() ||
          script->size() > lightly::PageTranslationObserver::kMaxScriptBytes ||
          !GetLiveBrowserMainFrame(existing->second.browser) ||
          (compare_translation && !existing->second.translation_comparison)) {
        result->Success();
        return;
      }
      auto& tab = existing->second;
      auto& registration = wait_for_translation ? tab.translation_wait_registration
          : compare_translation ? tab.translation_comparison_registration
                                : tab.translation_registration;
      auto reply = std::shared_ptr<flutter::MethodResult<EncodableValue>>(std::move(result));
      registration = lightly::PageTranslationObserver::Evaluate(
          tab.browser->GetHost(), *script,
          [reply, lifetime = std::weak_ptr<int>(browser_lifetime_)](std::string value) {
            if (lifetime.expired()) return;
            if (value.empty()) reply->Success();
            else reply->Success(EncodableValue(std::move(value)));
          }, wait_for_translation);
      if (!registration) reply->Success();
      return;
    }
    if (method == "fillSavedLogin") {
      const auto entry = args->find(EncodableValue("loginId"));
      const auto* login = entry == args->end() ? nullptr :
          std::get_if<std::string>(&entry->second);
      if (!IsPresentedTab(id) || existing == browser_tabs_.end() || !login) {
        result->Error("invalid_login_target");
        return;
      }
      FillBrowserPassword(existing->second.browser, *login, browser_lifetime_,
                          std::move(result));
      return;
    }
    if (method == "captureBookmarkBackground") {
      if (!IsPresentedTab(id) || existing == browser_tabs_.end()) {
        result->Success();
        return;
      }
      auto& tab = existing->second;
      const auto frame = GetLiveBrowserMainFrame(tab.browser);
      if (!frame || !tab.failed_url.empty() || tab.site_panel == SitePanel::parked ||
          !IsWindowVisible(tab.browser->GetHost()->GetWindowHandle())) {
        result->Success();
        return;
      }
      const auto url = frame->GetURL().ToString();
      const auto browser_id = tab.browser->GetIdentifier();
      auto reply = std::shared_ptr<flutter::MethodResult<EncodableValue>>(std::move(result));
      // Use the visible view because waiting on the compositor surface can
      // outlast the dialog snapshot deadline on video pages.
      tab.bookmark_background_registration = lightly::TabScreenshotObserver::Capture(
          tab.browser->GetHost(), 65,
          [this, id, url, browser_id, reply,
           lifetime = std::weak_ptr<int>(browser_lifetime_)](std::string image) {
            if (lifetime.expired()) return;
            const auto current = browser_tabs_.find(id);
            if (!IsPresentedTab(id) || current == browser_tabs_.end() ||
                current->second.browser->GetIdentifier() != browser_id) {
              reply->Success();
              return;
            }
            const auto frame = GetLiveBrowserMainFrame(current->second.browser);
            if (!frame || frame->GetURL().ToString() != url || image.empty()) {
              reply->Success();
              return;
            }
            reply->Success(EncodableValue(std::move(image)));
          }, /*from_surface=*/false);
      if (!tab.bookmark_background_registration) reply->Success();
      return;
    }
    if (method == "tabPreviewImage") {
      if (existing == browser_tabs_.end()) {
        result->Success();
        return;
      }
      auto& tab = existing->second;
      const auto frame = GetLiveBrowserMainFrame(tab.browser);
      CaptureTabPreview(id);
      if (frame && tab.preview_url == frame->GetURL().ToString()) {
        result->Success(EncodableValue(tab.preview_image));
      } else {
        result->Success();
      }
      return;
    }
    if (method == "setBookmarkMenuRegions") {
      const auto entry = args->find(EncodableValue("rectangles"));
      const auto* list = entry == args->end() ? nullptr :
          std::get_if<flutter::EncodableList>(&entry->second);
      if (!list || list->size() > 64) {
        result->Error("invalid_menu_regions");
        return;
      }
      std::vector<BrowserCutout> cutouts;
      for (const auto& value : *list) {
        const auto* rect = std::get_if<flutter::EncodableList>(&value);
        if (!rect || (rect->size() != 4 && rect->size() != 5)) continue;
        int32_t coordinates[4]{};
        bool valid = true;
        for (size_t i = 0; i < 4; ++i) {
          const auto* coordinate = std::get_if<int32_t>(&(*rect)[i]);
          if (!coordinate) { valid = false; break; }
          coordinates[i] = *coordinate;
        }
        if (valid && coordinates[2] > coordinates[0] &&
            coordinates[3] > coordinates[1]) {
          const auto* diameter = rect->size() == 5
              ? std::get_if<int32_t>(&(*rect)[4]) : nullptr;
          cutouts.push_back({{coordinates[0], coordinates[1],
                              coordinates[2], coordinates[3]},
                             diameter && *diameter >= 0 && *diameter <= 46
                                 ? *diameter : 46});
        }
      }
      if (const auto window = detached_windows_.find(view_id);
          window != detached_windows_.end()) {
        auto& detached = *window->second;
        const auto tab = browser_tabs_.find(detached.active_tab);
        const auto pane = tab == browser_tabs_.end() ? nullptr :
            tab->second.browser->GetHost()->GetWindowHandle();
        if (detached.menu_pane && (pane != detached.menu_pane || cutouts.empty())) {
          SetWindowRgn(std::exchange(detached.menu_pane, nullptr), nullptr, TRUE);
        }
        const bool applied = cutouts.empty() || (pane &&
            ApplyBrowserCutouts(pane, detached.GetHandle(), cutouts));
        if (applied && !cutouts.empty()) detached.menu_pane = pane;
        result->Success(EncodableValue(applied));
        return;
      }
      const bool applied = SetTabPreviewRegion(cutouts);
      bookmark_menu_visible_ = applied && !cutouts.empty();
      result->Success(EncodableValue(applied));
      return;
    }
    if (method == "clearTabPreviewRegion" || method == "setTabPreviewRegion") {
      if (method == "clearTabPreviewRegion") {
        ClearTabPreviewRegion();
        result->Success();
        return;
      }
      const auto read = [&](const char* name) -> LONG {
        const auto it = args->find(EncodableValue(name));
        const auto* value = it == args->end() ? nullptr : std::get_if<int32_t>(&it->second);
        return value ? *value : 0;
      };
      const RECT bounds{read("left"), read("top"), read("right"), read("bottom")};
      bookmark_menu_visible_ = false;
      result->Success(EncodableValue(SetTabPreviewRegion({{bounds, 28}})));
      return;
    }
    if (method == "toggleTabMute") {
      if (existing == browser_tabs_.end()) {
        result->Success();
        return;
      }
      const auto host = existing->second.browser->GetHost();
      const bool muted = !host->IsAudioMuted();
      host->SetAudioMuted(muted);
      result->Success(EncodableValue(muted));
      return;
    }
    if (method == "tabState") {
      if (existing == browser_tabs_.end() || !existing->second.has_navigation) {
        result->Success();
        return;
      }
      auto& tab = existing->second;
      auto browser = tab.browser;
      const bool failed = !tab.failed_url.empty();
      const auto frame = GetLiveBrowserMainFrame(browser);
      if (!browser->IsValid() || (!frame && !failed)) {
        result->Success();
        return;
      }
      const auto url = failed ? tab.failed_url : frame->GetURL().ToString();
      if (!tab.preview_requested && id == active_browser_tab_) {
        CaptureTabPreview(id);
      }
      CefURLParts parts;
      if (!failed && !browser->IsLoading() && tab.favicon.empty() && CefParseURL(url, parts)) {
        const auto origin = CefString(&parts.origin).ToString();
        if ((origin.starts_with("https://") || origin.starts_with("http://")) &&
            tab.fallback_origin != origin) {
          tab.fallback_origin = origin;
          const auto browser_id = browser->GetIdentifier();
          DownloadSiteIcon(browser, origin + (origin.back() == '/' ? "" : "/") + "favicon.ico",
              [this, id, browser_id, url, lifetime = std::weak_ptr<int>(browser_lifetime_)](CefString png) {
                if (lifetime.expired()) return;
                auto found = browser_tabs_.find(id);
                if (found == browser_tabs_.end()) return;
                auto& current = found->second;
                const auto frame = GetLiveBrowserMainFrame(current.browser);
                if (current.browser->GetIdentifier() == browser_id && frame &&
                    frame->GetURL().ToString() == url &&
                    current.favicon.empty()) {
                  current.url = url;
                  current.favicon = png.ToString();
                }
              });
        }
      }
      auto entry = browser->GetHost()->GetVisibleNavigationEntry();
      auto title = entry ? entry->GetTitle().ToString() : tab.title;
      result->Success(EncodableValue(EncodableMap{
          {EncodableValue("id"), EncodableValue(id)},
          {EncodableValue("url"), EncodableValue(url)},
          {EncodableValue("title"), EncodableValue(title)},
          {EncodableValue("favicon"), EncodableValue(url == tab.url ? tab.favicon : std::string())},
          {EncodableValue("back"), EncodableValue(browser->CanGoBack())},
          {EncodableValue("forward"), EncodableValue(browser->CanGoForward())},
          {EncodableValue("loading"), EncodableValue(!failed && browser->IsLoading())},
          {EncodableValue("failed"), EncodableValue(failed)},
          {EncodableValue("errorCode"), EncodableValue(tab.failed_error)},
          {EncodableValue("httpsUpgradeFailed"), EncodableValue(tab.https_upgrade_failed)},
          {EncodableValue("certificateRequest"), EncodableValue(PendingCefCertificateRequest(browser))},
      }));
      return;
    }
    if (method == "select") {
      ClearTabPreviewRegion();
      if (id != active_browser_tab_) CloseDockedDevTools();
      const auto source_entry = args->find(EncodableValue("source"));
      const auto* source = source_entry == args->end() ? nullptr :
          std::get_if<std::string>(&source_entry->second);
      const bool showing_tab_dialog = id == -2 && source && *source == "tab_dialog";
      const auto previous_id = active_browser_tab_;
      const auto previous = browser_tabs_.find(previous_id);
      if (previous != browser_tabs_.end() && active_browser_tab_ != id) {
        if (browser_fullscreen_) {
          previous->second.browser->GetHost()->ExitFullscreen(true);
          SetBrowserFullscreen(false);
        }
        CaptureTabPreview(active_browser_tab_);
        const HWND pane = previous->second.browser->GetHost()->GetWindowHandle();
        ParkBrowserPane(pane);
      }
      active_browser_tab_ = id;
      if (previous_id != id) SyncTabDialogs(previous_id);
      LayoutBrowserTab();
      if (showing_tab_dialog) lightly::RestoreFlutterCursor(GetHandle());
    } else if (method == "close") {
      CloseTabDialogs(id);
      dropped_pdf_paths_.erase(id);
      local_html_paths_.erase(id);
      pending_browser_tabs_.erase(id);
      if (const auto queued = queued_navigations_.find(id);
          queued != queued_navigations_.end()) {
        queued->second.result->Success();
        queued_navigations_.erase(queued);
      }
      if (existing != browser_tabs_.end()) {
        if (id == active_browser_tab_) SetBrowserFullscreen(false);
        if (id == docked_devtools_tab_) CloseDockedDevTools();
        if (id == active_browser_tab_) ClearTabPreviewRegion();
        auto browser = existing->second.browser;
        existing->second.route->owner = nullptr;
        browser_tabs_.erase(existing);
        ParkBrowserPane(browser->GetHost()->GetWindowHandle());
        browser->GetHost()->CloseBrowser(true);
      }
    } else if (method == "navigate") {
      const auto entry = args->find(EncodableValue("url"));
      const auto* address = entry == args->end() ? nullptr :
          std::get_if<std::string>(&entry->second);
      const auto source_entry = args->find(EncodableValue("source"));
      const auto* source = source_entry == args->end() ? nullptr :
          std::get_if<std::string>(&source_entry->second);
      const bool background = source && (*source == "bookmark_batch" ||
                                         *source == "link_background");
      if (id < 0 || (!background && id != active_browser_tab_ &&
                     !detached_tabs_.contains(id)) || !address) {
        result->Error("invalid_address");
        return;
      }
      if (source && *source == "local_html") {
        auto path = LocalHtmlPath(*address);
        const auto drive = path.empty() ? DRIVE_UNKNOWN : GetDriveTypeW(path.substr(0, 3).c_str());
        if (drive != DRIVE_FIXED && drive != DRIVE_REMOVABLE &&
            drive != DRIVE_CDROM && drive != DRIVE_RAMDISK) {
          result->Error("invalid_local_html");
          return;
        }
        local_html_paths_[id].insert(std::move(path));
      } else if (!AllowBrowserNavigation(*address) &&
                 (private_window_ || !lightly::IsExtensionManagementUrl(*address)) &&
                 !IsDroppedPdfUrl(id, *address)) {
        result->Error("invalid_address");
        return;
      }
      std::string url = *address;
      const auto pending = pending_browser_tabs_.find(id);
      TraceBrowserStartup("navigation_requested", id,
                          source ? source->c_str() : "manual");
      if (existing != browser_tabs_.end()) {
        const auto frame = GetLiveBrowserMainFrame(existing->second.browser);
        if (!frame) {
          result->Error("page_unavailable");
          return;
        }
        existing->second.preview_requested = 0;
        existing->second.preview_image.clear();
        existing->second.preview_url.clear();
        existing->second.preview_registration = nullptr;
        if (!existing->second.has_navigation) {
          existing->second.has_navigation = true;
          LayoutBrowserTab();
          LayoutDetachedTab(id);
        }
        TraceBrowserStartup("navigation_started", id);
        frame->LoadURL(url);
      } else {
        if (pending != pending_browser_tabs_.end()) {
          pending->second = url;
        } else if (background || !IsCefInitialized() || queued_navigations_.contains(id)) {
          // Paint the tab strip first and space out native child creation.
          if (queued_navigations_.empty()) {
            if (!SetTimer(GetHandle(), kCefNavigationTimer, kCefNavigationPaintMs, nullptr)) {
              result->Error("runtime_unavailable");
              return;
            }
            queued_navigation_tick_ = GetTickCount64() + kCefNavigationPaintMs;
          }
          if (const auto previous = queued_navigations_.find(id);
              previous != queued_navigations_.end()) {
            previous->second.result->Success();
          }
          queued_navigations_.insert_or_assign(id,
              QueuedNavigation{std::move(url), std::move(result)});
          return;
        } else if (!CreateBrowserTab(id, std::move(url))) {
          result->Error("runtime_unavailable");
          return;
        }
      }
    } else if (method == "devtoolsRight" || method == "devtoolsBottom" ||
               method == "devtoolsLeft" || method == "devtoolsWindow" ||
               method == "devtoolsToggle" || method == "devtoolsClose") {
      if (!IsPresentedTab(id) || existing == browser_tabs_.end()) {
        result->Error("page_unavailable");
        return;
      }
      const auto host = existing->second.browser->GetHost();
      if (const auto detached = WindowForTab(id)) {
        if (method == "devtoolsClose" ||
            (method == "devtoolsToggle" && host->HasDevTools())) {
          host->CloseDevTools();
        } else {
          CefWindowInfo info;
          info.SetAsPopup(detached->GetHandle(), L"DevTools");
          host->ShowDevTools(info, nullptr, CefBrowserSettings(), CefPoint());
        }
        result->Success();
        return;
      }
      if (method == "devtoolsClose" ||
          (method == "devtoolsToggle" && docked_devtools_tab_ == id)) {
        CloseDockedDevTools();
        host->CloseDevTools();
        LayoutBrowserTab();
      } else {
        if (method != "devtoolsToggle") {
          const auto dock = method == "devtoolsBottom" ? DevToolsDock::bottom :
                            method == "devtoolsLeft" ? DevToolsDock::left :
                            method == "devtoolsWindow" ? DevToolsDock::window :
                                                        DevToolsDock::right;
          if (!ChangeDevToolsDock(dock)) {
            result->Error("devtools_window_unavailable");
            return;
          }
        }
        if (docked_devtools_tab_ != id) {
          CefWindowInfo info;
          CefRefPtr<CefClient> client;
          ConfigureDevToolsPopup(id, info, client);
          host->ShowDevTools(info, client, CefBrowserSettings(), CefPoint());
        }
      }
    } else if (method == "mobileZoom" || method == "mobileNetwork" ||
               method == "mobileSaveData") {
      if (!IsPresentedTab(id) || existing == browser_tabs_.end() ||
          existing->second.device == BrowserTab::Device::desktop) {
        result->Error("page_unavailable");
        return;
      }
      auto& tab = existing->second;
      const auto read = [&](const char* key, int fallback) {
        const auto entry = args->find(EncodableValue(key));
        const auto* value = entry == args->end() ? nullptr : std::get_if<int32_t>(&entry->second);
        return value ? *value : fallback;
      };
      if (method == "mobileZoom") {
        tab.device_zoom = std::clamp(read("zoom", 0), 0, 200);
        LayoutBrowserTab();
        LayoutDetachedTab(id);
      } else if (method == "mobileNetwork") {
        SetPreviewNetwork(tab, std::clamp(read("download", -1), -1, 1000000),
                          std::clamp(read("upload", -1), -1, 1000000),
                          std::clamp(read("latency", 0), 0, 60000),
                          read("offline", 0) == 1);
      } else {
        SetPreviewSaveData(tab, std::clamp(read("mode", 0), 0, 2));
      }
    } else if (method == "mobilePortrait" || method == "mobileLandscape" ||
               method == "mobileDesktop" || method == "mobileResize" ||
               method == "mobileRotate") {
      if (!IsPresentedTab(id) || existing == browser_tabs_.end()) {
        result->Error("page_unavailable");
        return;
      }
      auto& tab = existing->second;
      using Device = BrowserTab::Device;
      if (method == "mobileResize") {
        const auto width = args->find(EncodableValue("width"));
        const auto height = args->find(EncodableValue("height"));
        const auto* w = width == args->end() ? nullptr : std::get_if<int32_t>(&width->second);
        const auto* h = height == args->end() ? nullptr : std::get_if<int32_t>(&height->second);
        if (!w || !h || *w < 1 || *h < 1 || *w > 4000 || *h > 4000) {
          result->Error("invalid_device_size");
          return;
        }
        tab.device_width = *w;
        tab.device_height = *h;
        const auto ratio = args->find(EncodableValue("dpr"));
        if (ratio != args->end()) {
          if (const auto* dpr = std::get_if<int32_t>(&ratio->second)) {
            tab.device_pixel_ratio = std::clamp(*dpr / 100.0, 1.0, 4.0);
          }
        }
      } else if (method == "mobileRotate") {
        std::swap(tab.device_width, tab.device_height);
      } else if (method != "mobileDesktop") {
        tab.device_width = method == "mobileLandscape" ? 844 : 390;
        tab.device_height = method == "mobileLandscape" ? 390 : 844;
      }
      SetMobilePreview(id, tab, method == "mobileDesktop" ? Device::desktop :
          tab.device_width > tab.device_height ? Device::landscape : Device::portrait);
    } else if (method == "back" || method == "forward" || method == "reload") {
      if (existing != browser_tabs_.end()) {
        auto browser = existing->second.browser;
        if (method == "back") browser->GoBack();
        if (method == "forward") browser->GoForward();
        if (method == "reload") {
          const auto& failed_url = existing->second.failed_url;
          if (failed_url.empty()) browser->Reload();
          else if (auto frame = GetLiveBrowserMainFrame(browser)) frame->LoadURL(failed_url);
        }
      }
    } else {
      result->NotImplemented();
      return;
    }
    result->Success();
  });
}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }
  browser_lifetime_ = std::make_shared<int>(0);
  // DWM suppresses the rounded corners when the window is maximized.
  constexpr DWORD kCornerPreference = 33;
  constexpr int kRound = 2;
  constexpr COLORREF kNoBorder = DWMWA_COLOR_NONE;
  DwmSetWindowAttribute(GetHandle(), kCornerPreference, &kRound, sizeof(kRound));
  DwmSetWindowAttribute(GetHandle(), DWMWA_BORDER_COLOR, &kNoBorder, sizeof(kNoBorder));

  // Lay out the first frame at the maximized size while the window is hidden.
  // Retain the original normal bounds for the Windows Restore command.
  WINDOWPLACEMENT normal_placement{sizeof(WINDOWPLACEMENT)};
  if (start_maximized_) {
    MONITORINFO monitor{sizeof(MONITORINFO)};
    if (GetWindowPlacement(GetHandle(), &normal_placement) &&
        GetMonitorInfoW(MonitorFromWindow(GetHandle(), MONITOR_DEFAULTTONEAREST),
                        &monitor)) {
      const auto& work = monitor.rcWork;
      SetWindowPos(GetHandle(), nullptr, work.left, work.top,
                   work.right - work.left, work.bottom - work.top,
                   SWP_NOZORDER | SWP_NOACTIVATE);
    }
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_start_tick_ = GetTickCount64();
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  flutter_controller_ready_tick_ = GetTickCount64();
  RegisterPlugins(flutter_controller_->engine());
  RegisterBrowserPasswords(flutter_controller_->engine()->messenger());
  ConfigureBrowserTabs();
  ConfigureDialogWindows();
  flutter::MethodChannel<flutter::EncodableValue> process_channel(
      flutter_controller_->engine()->messenger(), "clear_download/ed2k_process",
      &flutter::StandardMethodCodec::GetInstance());
  process_channel.SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() != "attach") {
      result->NotImplemented();
      return;
    }
    const auto* pid = call.arguments() ? std::get_if<int32_t>(call.arguments()) : nullptr;
    if (!pid || *pid <= 0) {
      result->Error("invalid_process");
      return;
    }
    if (!ed2k_job_) {
      ed2k_job_ = CreateJobObjectW(nullptr, nullptr);
      JOBOBJECT_EXTENDED_LIMIT_INFORMATION limits{};
      limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
      if (ed2k_job_ && !SetInformationJobObject(
              ed2k_job_, JobObjectExtendedLimitInformation, &limits, sizeof(limits))) {
        CloseHandle(ed2k_job_);
        ed2k_job_ = nullptr;
      }
    }
    const HANDLE process = OpenProcess(PROCESS_SET_QUOTA | PROCESS_TERMINATE,
                                       FALSE, static_cast<DWORD>(*pid));
    const bool attached = ed2k_job_ && process &&
                          AssignProcessToJobObject(ed2k_job_, process);
    if (process) CloseHandle(process);
    if (attached) result->Success();
    else result->Error("process_assignment_failed");
  });
  flutter::MethodChannel<flutter::EncodableValue> completed_files(
      flutter_controller_->engine()->messenger(), "clear_download/completed_files",
      &flutter::StandardMethodCodec::GetInstance());
  completed_files.SetMethodCallHandler([this](const auto& call, auto result) {
    const auto* args = call.arguments()
        ? std::get_if<flutter::EncodableList>(call.arguments()) : nullptr;
    const auto* path = args && !args->empty()
        ? std::get_if<std::string>(&args->at(0)) : nullptr;
    if (!path || path->empty() || path->find('\0') != std::string::npos) {
      result->Error("invalid_path");
      return;
    }
    const auto wide = CefString(*path).ToWString();
    if (call.method_name() == "identity") {
      result->Success(flutter::EncodableValue(DownloadFileIdentity(wide)));
    } else if (call.method_name() == "recycle") {
      const auto* expected = args->size() == 2
          ? std::get_if<std::string>(&args->at(1)) : nullptr;
      result->Success(flutter::EncodableValue(
          expected && RecycleDownload(GetHandle(), wide, *expected)));
    } else {
      result->NotImplemented();
    }
  });

  flutter::MethodChannel<flutter::EncodableValue> explorer_channel(
      flutter_controller_->engine()->messenger(), "clear_download/explorer",
      &flutter::StandardMethodCodec::GetInstance());
  explorer_channel.SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() == "openXunleiShare") {
      const auto* args = call.arguments()
          ? std::get_if<flutter::EncodableMap>(call.arguments()) : nullptr;
      const auto argument = [args](const char* key) -> const std::string* {
        if (!args) return nullptr;
        const auto entry = args->find(flutter::EncodableValue(key));
        return entry == args->end()
            ? nullptr : std::get_if<std::string>(&entry->second);
      };
      constexpr auto alphanumeric =
          "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789";
      const auto* id = argument("id");
      const auto* passcode = argument("passcode");
      if (!id || id->empty() ||
          id->find_first_not_of(std::string(alphanumeric) + "_-") != std::string::npos ||
          !passcode || passcode->find_first_not_of(alphanumeric) != std::string::npos) {
        result->Error("invalid_xunlei_share");
        return;
      }
      auto url = L"https://pan.xunlei.com/s/" + std::wstring(id->begin(), id->end());
      if (!passcode->empty()) {
        url += L"?pass_code=" + std::wstring(passcode->begin(), passcode->end());
      }
      const auto opened = ShellExecuteW(GetHandle(), L"open", url.c_str(),
                                        nullptr, nullptr, SW_SHOWNORMAL);
      if (reinterpret_cast<INT_PTR>(opened) > 32) result->Success();
      else result->Error("xunlei_browser_unavailable");
      return;
    }
    if (call.method_name() == "openDirectory") {
      const auto* path = call.arguments()
                             ? std::get_if<std::string>(call.arguments())
                             : nullptr;
      if (!path || path->empty()) {
        result->Error("invalid_directory");
        return;
      }
      const auto directory = CefString(*path).ToWString();
      const auto attributes = GetFileAttributesW(directory.c_str());
      if (attributes == INVALID_FILE_ATTRIBUTES ||
          !(attributes & FILE_ATTRIBUTE_DIRECTORY)) {
        result->Error("directory_unavailable");
        return;
      }
      const auto opened = ShellExecuteW(GetHandle(), L"open", directory.c_str(),
                                        nullptr, nullptr, SW_SHOWNORMAL);
      if (reinterpret_cast<INT_PTR>(opened) > 32) {
        result->Success(flutter::EncodableValue(true));
      } else {
        result->Error("directory_unavailable");
      }
      return;
    }
    if (call.method_name() != "select") {
      result->NotImplemented();
      return;
    }
    const auto* path = call.arguments()
                           ? std::get_if<std::string>(call.arguments())
                           : nullptr;
    bool selected = false;
    if (path && !path->empty()) {
      try {
        const std::filesystem::path native_path(
            std::u8string(path->begin(), path->end()));
        PIDLIST_ABSOLUTE item = nullptr;
        if (SUCCEEDED(SHParseDisplayName(native_path.c_str(), nullptr, &item, 0,
                                         nullptr)) && item) {
          selected = SUCCEEDED(SHOpenFolderAndSelectItems(item, 0, nullptr, 0));
        }
        CoTaskMemFree(item);
      } catch (const std::exception&) {
        // Dart opens the containing directory if Explorer cannot select it.
      }
    }
    result->Success(flutter::EncodableValue(selected));
  });
  flutter::MethodChannel<flutter::EncodableValue> login_channel(
      flutter_controller_->engine()->messenger(), "clear_download/quark_login",
      &flutter::StandardMethodCodec::GetInstance());
  login_channel.SetMethodCallHandler([this](const auto& call, auto result) {
    const auto& method = call.method_name();
    if (method == "hasDouyinSession") {
      ReadDouyinBrowserSession(std::move(result));
    } else if (method != "open" && method != "openBilibili" &&
               method != "openDouyin" && method != "openUc") {
      result->NotImplemented();
    } else if (quark_login_ && quark_login_->IsOpen()) {
      result->Error("already_open");
    } else {
      quark_login_ = QuarkLoginWindow::Open(
          GetHandle(), std::move(result),
          method == "openDouyin" ? LoginSite::Douyin :
          method == "openUc" ? LoginSite::Uc :
          method == "openBilibili" ? LoginSite::Bilibili : LoginSite::Quark);
    }
  });
  flutter::MethodChannel<flutter::EncodableValue> douyin_channel(
      flutter_controller_->engine()->messenger(), "clear_download/douyin",
      &flutter::StandardMethodCodec::GetInstance());
  douyin_channel.SetMethodCallHandler([this](const auto& call, auto result) {
    using Value = flutter::EncodableValue;
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    const std::string* request_id = nullptr;
    if (args) {
      const auto entry = args->find(Value("requestId"));
      if (entry != args->end()) request_id = std::get_if<std::string>(&entry->second);
    }
    if (call.method_name() == "cancel") {
      if (douyin_ && request_id && *request_id == douyin_request_id_) {
        douyin_request_id_.clear();
        douyin_->Close();
      }
      result->Success();
      return;
    }
    if (call.method_name() != "resolve") {
      result->NotImplemented();
      return;
    }
    if (douyin_ && douyin_->IsOpen()) {
      result->Error("already_open");
      return;
    }
    if (!request_id || request_id->empty()) {
      result->Error("invalid_work");
      return;
    }
    const auto url = args->find(Value("url"));
    const auto script = args->find(Value("script"));
    if (url == args->end() || script == args->end() ||
        !std::holds_alternative<std::string>(url->second) ||
        !std::holds_alternative<std::string>(script->second)) {
      result->Error("invalid_work");
      return;
    }
    douyin_request_id_ = *request_id;
    douyin_ = DouyinWebView::Start(GetHandle(), std::get<std::string>(url->second),
                                 std::get<std::string>(script->second),
                                 std::move(result));
  });
  const HWND flutter_view = flutter_controller_->view()->GetNativeWindow();
  SetChildContent(flutter_view);
  browser_windows_[GetHandle()] = this;
  SetWindowSubclass(flutter_view, FlutterViewSubclass, kFlutterViewSubclass, TRUE);
  DragAcceptFiles(GetHandle(), TRUE);
  SetWindowPos(GetHandle(), nullptr, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);

  flutter_controller_->engine()->SetNextFrameCallback([this, normal_placement]() {
    if (start_maximized_) {
      ShowWindow(GetHandle(), SW_SHOWMAXIMIZED);
      WINDOWPLACEMENT maximized_placement{sizeof(WINDOWPLACEMENT)};
      if (normal_placement.rcNormalPosition.right >
              normal_placement.rcNormalPosition.left &&
          GetWindowPlacement(GetHandle(), &maximized_placement)) {
        maximized_placement.rcNormalPosition = normal_placement.rcNormalPosition;
        SetWindowPlacement(GetHandle(), &maximized_placement);
      }
    } else {
      Show();
    }
    TraceBrowserStartup("window_shown");
    TraceBrowserStartup("flutter_controller_start", -1, nullptr, -1,
                        flutter_controller_start_tick_);
    TraceBrowserStartup("flutter_controller_ready", -1, nullptr, -1,
                        flutter_controller_ready_tick_);
    TraceBrowserStartup("flutter_ready");
    flutter_first_frame_ready_ = true;
    if (browser_channel_) {
      browser_channel_->InvokeMethod("startupBrowserReady",
          std::make_unique<flutter::EncodableValue>(browser_tabs_.contains(0)));
      for (const auto& path : pending_partial_files_) {
        browser_channel_->InvokeMethod("openPartial",
            std::make_unique<flutter::EncodableValue>(path));
      }
      pending_partial_files_.clear();
      for (const auto& url : pending_external_urls_) {
        browser_channel_->InvokeMethod("openExternalUrl",
            std::make_unique<flutter::EncodableValue>(url));
      }
    }
    pending_external_urls_.clear();
  });

  // Request another frame if Flutter rendered before the callback was set.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  cast_window_.Reset();
  while (!dialog_windows_.empty()) CloseDialogWindow(dialog_windows_.begin()->first);
  dialog_channel_.reset();
  ClearTabDragTarget();
  tab_drag_preview_.reset();
  hidden_for_detached_tabs_ = false;
  while (!detached_windows_.empty()) CloseDetachedWindow(detached_windows_.begin()->first);
  std::erase_if(browser_windows_, [this](const auto& entry) { return entry.second == this; });
  if (const auto hwnd = GetHandle()) {
    DragAcceptFiles(hwnd, FALSE);
    KillTimer(hwnd, kCefNavigationTimer);
  }
  if (last_active_window == GetHandle()) last_active_window = nullptr;
  ClearTabPreviewRegion();
  browser_lifetime_.reset();
  bergamot_registration_ = nullptr;
  if (auto engine = std::exchange(bergamot_browser_, nullptr); engine && engine->IsValid()) {
    engine->GetHost()->CloseBrowser(true);
  }
  pending_browser_tabs_.clear();
  queued_navigations_.clear();
  CloseDockedDevTools();
  if (devtools_splitter_) DestroyWindow(devtools_splitter_);
  if (devtools_floating_window_) DestroyWindow(devtools_floating_window_);
  browser_channel_.reset();
  auto tabs = std::move(browser_tabs_);
  browser_tabs_.clear();
  for (auto& [id, tab] : tabs) {
    tab.browser->GetHost()->CloseBrowser(true);
  }
  private_context_ = nullptr;
  if (douyin_) {
    douyin_->Close();
    douyin_.reset();
  }
  if (quark_login_) {
    quark_login_->Close();
    quark_login_.reset();
  }
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }
  if (ed2k_job_) {
    CloseHandle(ed2k_job_);
    ed2k_job_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT FlutterWindow::HandleDroppedFiles(HWND hwnd, HANDLE files,
                                         DetachedBrowserWindow* detached) {
  const auto drop = reinterpret_cast<HDROP>(files);
  POINT point{};
  const auto dpi = GetDpiForWindow(hwnd);
  const auto area = detached ? detached->GetClientArea() : GetClientArea();
  const auto inset = detached ? detached->browser_right : quick_transfer_right_;
  const auto top = detached ? detached->browser_top : quick_transfer_top_;
  const bool accepts_transfer = detached
      ? detached->quick_transfer_drop && !detached->fullscreen
      : quick_transfer_drop_ && !browser_fullscreen_;
  if (accepts_transfer && browser_channel_ &&
      DragQueryPoint(drop, &point) &&
      point.x >= area.right - MulDiv(inset, dpi, 96) &&
      point.y >= MulDiv(top, dpi, 96)) {
    auto paths = TransferPathsFromDrop(drop);
    DragFinish(drop);
    browser_channel_->InvokeMethod("quickTransferDrop",
        std::make_unique<flutter::EncodableValue>(std::move(paths)));
    return 0;
  }
  const auto id = detached ? detached->active_tab : active_browser_tab_;
  const auto tab = browser_tabs_.find(id);
  const bool empty = id >= 0 && browser_channel_ &&
                     (tab == browser_tabs_.end() || !tab->second.has_navigation) &&
                     !pending_browser_tabs_.contains(id) &&
                     !queued_navigations_.contains(id) &&
                     !dropped_pdf_paths_.contains(id);
  flutter::EncodableList partials;
  const UINT count = browser_channel_ ? DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0) : 0;
  for (UINT index = 0; index < count; ++index) {
    const UINT length = DragQueryFileW(drop, index, nullptr, 0);
    if (!length) continue;
    std::wstring path(length + 1, L'\0');
    if (DragQueryFileW(drop, index, path.data(), length + 1) != length) continue;
    path.resize(length);
    const auto extension = path.find_last_of(L'.');
    if (extension != std::wstring::npos &&
        _wcsicmp(path.c_str() + extension, L".clear-part") == 0) {
      // Do not probe network paths while dispatching a drop on the UI thread.
      if (path.size() < 3 || path[1] != L':' || path[2] != L'\\' ||
          GetDriveTypeW(path.substr(0, 3).c_str()) == DRIVE_REMOTE) continue;
      const DWORD attributes = GetFileAttributesW(path.c_str());
      if (attributes == INVALID_FILE_ATTRIBUTES ||
          (attributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT))) continue;
      auto utf8 = Utf8FromUtf16(path.c_str());
      if (!utf8.empty()) partials.emplace_back(std::move(utf8));
      continue;
    }
    // Keep the existing first-supported-file behavior for mixed media drops.
    if (!partials.empty()) continue;
    if (IsLocalVideoFile(path)) {
      const auto utf8_path = Utf8FromUtf16(path.c_str());
      if (utf8_path.empty()) continue;
      using flutter::EncodableMap;
      using flutter::EncodableValue;
      const auto data = detached ? EncodableValue(EncodableMap{
          {EncodableValue("viewId"), EncodableValue(detached->view_id())},
          {EncodableValue("path"), EncodableValue(utf8_path)},
      }) : EncodableValue(utf8_path);
      browser_channel_->InvokeMethod("openLocalVideo",
          std::make_unique<EncodableValue>(data));
      break;
    }
    if (!empty || extension == std::wstring::npos) continue;
    const auto* suffix = path.c_str() + extension;
    const bool html = _wcsicmp(suffix, L".html") == 0 || _wcsicmp(suffix, L".htm") == 0;
    if (!html && _wcsicmp(suffix, L".pdf") != 0) continue;
    if (html && (path.size() < 3 || path[1] != L':' || path[2] != L'\\' ||
                 GetDriveTypeW(path.substr(0, 3).c_str()) == DRIVE_REMOTE)) {
      continue;
    }
    const DWORD attributes = GetFileAttributesW(path.c_str());
    if (attributes == INVALID_FILE_ATTRIBUTES ||
        (attributes & FILE_ATTRIBUTE_DIRECTORY)) continue;
    using flutter::EncodableMap;
    using flutter::EncodableValue;
    const auto utf8_path = Utf8FromUtf16(path.c_str());
    if (utf8_path.empty()) continue;
    if (!html) dropped_pdf_paths_.emplace(id, std::move(path));
    browser_channel_->InvokeMethod(html ? "openDroppedHtml" : "openDroppedPdf",
        std::make_unique<EncodableValue>(
        EncodableMap{{EncodableValue("id"), EncodableValue(id)},
                     {EncodableValue("path"), EncodableValue(utf8_path)}}));
    break;
  }
  DragFinish(drop);
  if (!partials.empty()) {
    // Secondary browser engines do not own a download task list.
    const auto primary = browser_windows_.find(download_window);
    if (primary == browser_windows_.end() || !primary->second->browser_channel_) return 0;
    const auto owner = primary->second;
    if (owner != this) PostThreadMessageW(GetCurrentThreadId(), kShowDownloads, 0, 0);
    using flutter::EncodableMap;
    using flutter::EncodableValue;
    EncodableMap data{{EncodableValue("paths"), EncodableValue(std::move(partials))}};
    if (owner == this && detached) {
      data.emplace(EncodableValue("viewId"), EncodableValue(detached->view_id()));
    }
    owner->browser_channel_->InvokeMethod("openDroppedPartials",
        std::make_unique<EncodableValue>(std::move(data)));
  }
  return 0;
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == WM_WINDOWPOSCHANGED) LayoutOwnedDialogs(hwnd);
  if (message == WM_ACTIVATE && LOWORD(wparam) != WA_INACTIVE &&
      ActivateOwnedDialog(hwnd)) return 0;
  if (message == WM_CLOSE && HasActiveCast() && browser_channel_) {
    if (!cast_window_.hidden()) {
      if (!IsWindowVisible(hwnd)) cast_window_.Show();
      SendCastWindowCommand("close");
    }
    return 0;
  }
  if (message == WM_CLOSE && hwnd == download_window && browser_windows_.size() > 1) {
    // System menu closes can be sent directly, skipping main.cpp's queue.
    // Repost so closing the primary won't destroy a casting secondary engine.
    PostMessageW(hwnd, WM_CLOSE, 0, 0);
    return 0;
  }
  if (message == CastWindow::kTrayMessage) {
    if (const auto* command = cast_window_.TrayCommand(lparam)) {
      SendCastWindowCommand(command);
    }
    return 0;
  }
  if (message == WM_SHOWWINDOW && wparam) {
    // A file association, a downloads request or an Explorer restart can
    // reveal the owner without going through the tray's Open action. The
    // primary window also stays alive while other browser windows are open.
    if (cast_window_.hidden() || cast_exit_pending_) {
      cast_exit_pending_ = false;
      SendCastWindowCommand("shown");
    }
    hidden_for_detached_tabs_ = false;
    if (auto* mini = WindowForTab(kCastRemoteTab);
        mini && std::exchange(mini->hidden_for_cast, false)) {
      ShowWindow(mini->GetHandle(), SW_SHOWNA);
    }
  }
  cast_window_.OnMessage(message, wparam);
  if (message == WM_CLOSE && HasDetachedTabs()) {
    hidden_for_detached_tabs_ = true;
    ShowWindow(hwnd, SW_HIDE);
    return 0;
  }
  if (message == WM_COPYDATA) {
    const auto* data = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
    if (!browser_channel_ || !data ||
        (data->dwData != kOpenUrlCopyData && data->dwData != kOpenVideoCopyData &&
         data->dwData != kOpenPartCopyData) ||
        !data->lpData || data->cbData < sizeof(wchar_t) ||
        data->cbData > 32768 * sizeof(wchar_t) ||
        data->cbData % sizeof(wchar_t) != 0) return FALSE;
    const auto* text = static_cast<const wchar_t*>(data->lpData);
    const auto length = data->cbData / sizeof(wchar_t) - 1;
    if (text[length] != L'\0') return FALSE;
    const std::wstring path(text, length);
    if (path.find(L'\0') != std::wstring::npos) return FALSE;
    const auto utf8_path = Utf8FromUtf16(path.c_str());
    if (utf8_path.empty()) return FALSE;
    if (data->dwData == kOpenPartCopyData) {
      if (!flutter_first_frame_ready_) {
        pending_partial_files_.push_back(utf8_path);
      } else {
        browser_channel_->InvokeMethod("openPartial",
            std::make_unique<flutter::EncodableValue>(utf8_path));
      }
      return TRUE;
    }
    if (data->dwData == kOpenUrlCopyData) {
      if (!flutter_first_frame_ready_) {
        pending_external_urls_.push_back(utf8_path);
      } else {
        browser_channel_->InvokeMethod("openExternalUrl",
            std::make_unique<flutter::EncodableValue>(utf8_path));
      }
      return TRUE;
    }
    if (!IsLocalVideoFile(path)) return FALSE;
    browser_channel_->InvokeMethod("openLocalVideo",
        std::make_unique<flutter::EncodableValue>(utf8_path));
    return TRUE;
  }
  if (message == WM_DROPFILES) {
    return HandleDroppedFiles(hwnd, reinterpret_cast<HDROP>(wparam), nullptr);
  }
  if (message == kActivateWindow) {
    // Opening a specific file/URL is a separate action. Only a plain launch
    // should focus the casting engine, which can belong to another window.
    if (wparam == 0) {
      auto* owner = HasActiveCast() && !private_window_ ? this : nullptr;
      for (const auto& [window, candidate] : browser_windows_) {
        // A normal launch must never reveal a hidden private window.
        if (!candidate->HasActiveCast() || candidate->private_window_) continue;
        if (!owner || candidate->cast_window_.hidden()) owner = candidate;
        if (owner->cast_window_.hidden()) break;
      }
      if (owner) {
        owner->SendCastWindowCommand("remote");
        return 0;
      }
    }
    if (IsIconic(hwnd)) ShowWindow(hwnd, SW_RESTORE);
    else if (!IsWindowVisible(hwnd)) ShowWindow(hwnd, SW_SHOW);
    SetForegroundWindow(hwnd);
    return 0;
  }
  if (message == kRefreshBrowserPane) {
    const auto id = static_cast<int32_t>(wparam);
    const auto tab = browser_tabs_.find(id);
    if (id == active_browser_tab_ && tab != browser_tabs_.end() &&
        tab->second.browser->GetIdentifier() == static_cast<int>(lparam)) {
      LayoutBrowserTab();
      if (flutter_controller_) flutter_controller_->ForceRedraw();
    }
    LayoutDetachedTab(id);
    return 0;
  }
  if (message == WM_TIMER && wparam == kCefNavigationTimer) {
    KillTimer(hwnd, kCefNavigationTimer);
    if (!queued_navigations_.empty()) {
      const auto now = GetTickCount64();
      if (now < queued_navigation_tick_ &&
          SetTimer(hwnd, kCefNavigationTimer,
                   static_cast<UINT>(queued_navigation_tick_ - now), nullptr)) {
        return 0;
      }
      if (pending_browser_tabs_.empty()) {
        auto next = queued_navigations_.find(active_browser_tab_);
        if (next == queued_navigations_.end()) next = queued_navigations_.begin();
        const int32_t id = next->first;
        auto request = std::move(next->second);
        queued_navigations_.erase(next);
        if (CreateBrowserTab(id, std::move(request.url))) {
          request.result->Success();
        } else {
          request.result->Error("runtime_unavailable");
        }
      }
      if (!queued_navigations_.empty()) {
        queued_navigation_tick_ = GetTickCount64() + kBookmarkTabIntervalMs;
        if (!SetTimer(hwnd, kCefNavigationTimer, kBookmarkTabIntervalMs, nullptr)) {
          auto failed = std::move(queued_navigations_);
          queued_navigations_.clear();
          for (auto& [id, request] : failed) request.result->Error("runtime_unavailable");
        }
      }
    }
    return 0;
  }
  if (message == WM_ACTIVATE && LOWORD(wparam) != WA_INACTIVE) {
    last_active_window = hwnd;
  }
  if (message == kOpenPasswords && browser_channel_) {
    if (IsIconic(hwnd)) ShowWindow(hwnd, SW_RESTORE);
    SetForegroundWindow(hwnd);
    browser_channel_->InvokeMethod("openPasswords", nullptr);
    return 0;
  }
  if (message == WM_CLOSE && IsWindowVisible(hwnd)) {
    // Remove the window before Flutter saves history and tears down CEF.
    ShowWindow(hwnd, SW_HIDE);
  }
  if (message == kBrowserShortcut && browser_channel_) {
    browser_channel_->InvokeMethod(
        "shortcut", std::make_unique<flutter::EncodableValue>(static_cast<int>(wparam)));
    return 0;
  }
  if (message == kShowDownloads && browser_channel_) {
    browser_channel_->InvokeMethod("showDownloads", nullptr);
    return 0;
  }
  if (message == kBrowserDownload && browser_channel_) {
    const auto& download =
        *reinterpret_cast<const std::tuple<int32_t, std::string, std::string>*>(lparam);
    pending_downloads_.push_back(download);
    auto* detached = WindowForTab(std::get<0>(download));
    const auto destination = detached ? detached->GetHandle() : hwnd;
    ShowWindow(destination, IsIconic(destination) ? SW_RESTORE : SW_SHOW);
    browser_channel_->InvokeMethod("downloadsPending", nullptr);
    return 0;
  }
  if (message == kBrowserCastCommand && browser_channel_) {
    const auto& [id, frame_id, page_url, command] = *reinterpret_cast<
        const std::tuple<int32_t, std::string, std::string, std::string>*>(lparam);
    browser_channel_->InvokeMethod(
        "castCommand", std::make_unique<flutter::EncodableValue>(
            flutter::EncodableMap{
                {flutter::EncodableValue("id"), flutter::EncodableValue(id)},
                {flutter::EncodableValue("frameId"), flutter::EncodableValue(frame_id)},
                {flutter::EncodableValue("pageUrl"), flutter::EncodableValue(page_url)},
                {flutter::EncodableValue("json"), flutter::EncodableValue(command)},
            }));
    return 0;
  }
  if (message == WM_GETMINMAXINFO) {
    auto* limits = reinterpret_cast<MINMAXINFO*>(lparam);
    limits->ptMinTrackSize.x = MulDiv(500, GetDpiForWindow(hwnd), 96);
    return 0;
  }
  if (message == WM_NCCALCSIZE && wparam) {
    auto& area = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam)->rgrc[0];
    // Both CEF fullscreen and the embedded player use a borderless host.
    if (GetWindowLongPtrW(hwnd, GWL_STYLE) & WS_POPUP) return 0;
    if (IsZoomed(hwnd)) {
      MONITORINFO monitor{};
      monitor.cbSize = sizeof(monitor);
      if (GetMonitorInfoW(MonitorFromRect(&area, MONITOR_DEFAULTTONEAREST), &monitor)) {
        area = monitor.rcWork;
      }
    } else {
      // The side and bottom resize borders stay outside the hosted views.
      // At the top, paint the tab strip up to the window edge.
      const auto [horizontal, vertical] = ResizeFrameInsets(hwnd);
      area.left += horizontal;
      area.right -= horizontal;
      area.bottom -= vertical;
    }
    return 0;
  }
  if (message == WM_NCHITTEST) {
    return browser_fullscreen_ ? HTCLIENT : FrameHit(hwnd, lparam);
  }
  if (message == WM_SIZE && wparam != SIZE_MINIMIZED && browser_channel_) {
    browser_channel_->InvokeMethod("windowState",
        std::make_unique<flutter::EncodableValue>(IsZoomed(hwnd) != FALSE));
  }
  if (message == WM_SIZE) LayoutBrowserTab();
  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      if (flutter_controller_) flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
