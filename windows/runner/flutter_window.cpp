#include "flutter_window.h"

#include <shlobj.h>
#include <commctrl.h>
#include <dwmapi.h>
#include <windowsx.h>
#include <mmdeviceapi.h>
#include <functiondiscoverykeys_devpkey.h>
#include <wrl/client.h>
#include <algorithm>
#include <exception>
#include <filesystem>
#include <optional>
#include <set>
#include <tuple>

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include "flutter/generated_plugin_registrant.h"
#include "include/cef_parser.h"
#include "include/cef_cookie.h"
#include "include/cef_navigation_entry.h"
#include "include/cef_ssl_status.h"
#include "include/cef_devtools_message_observer.h"
#include "devtools_dock_menu.h"
#include "douyin_webview.h"
#include "quark_login_window.h"
#include "browser_passwords.h"

namespace {
constexpr wchar_t kBrowserSettingsKey[] = L"Software\\ClearDownload\\Browser";
constexpr wchar_t kDevToolsDockValue[] = L"DevToolsDock";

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
constexpr UINT_PTR kCefWarmupTimer = 0xC40;
constexpr UINT kCefNavigationPaintMs = 50;
constexpr UINT kCefWarmupDelayMs = 650;
constexpr UINT kCefWarmupInputQuietMs = 250;
constexpr UINT kBookmarkTabIntervalMs = 140;
constexpr UINT kRefreshBrowserPane = WM_APP + 83;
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
  RECT viewport{};
  if (!IsWindow(pane) || !GetClientRect(GetParent(pane), &viewport)) return;
  SetWindowSubclass(pane, ConstrainBrowserPane, kBrowserPaneSubclass, 0);
  SetWindowPos(pane, nullptr, viewport.right, viewport.bottom, 0, 0,
               SWP_NOACTIVATE | SWP_NOZORDER | SWP_NOSIZE | SWP_HIDEWINDOW);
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

class TabScreenshotObserver : public CefDevToolsMessageObserver {
 public:
  using Callback = std::function<void(std::string)>;
  explicit TabScreenshotObserver(Callback callback)
      : callback_(std::move(callback)) {}

  void OnDevToolsMethodResult(CefRefPtr<CefBrowser>, int message_id,
                              bool success, const void* result,
                              size_t result_size) override {
    if (message_id != kScreenshotMessage || !success) return;
    auto data = CefParseJSON(CefString(std::string(
        static_cast<const char*>(result), result_size)), JSON_PARSER_RFC);
    if (data && data->GetType() == VTYPE_DICTIONARY) {
      callback_(data->GetDictionary()->GetString("data").ToString());
    }
  }

  static constexpr int kScreenshotMessage = 57019;

 private:
  Callback callback_;
  IMPLEMENT_REFCOUNTING(TabScreenshotObserver);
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

LRESULT FrameHit(HWND window, LPARAM point) {
  RECT bounds{};
  GetWindowRect(window, &bounds);
  const int x = GET_X_LPARAM(point) - bounds.left;
  const int y = GET_Y_LPARAM(point) - bounds.top;
  const int width = bounds.right - bounds.left;
  const int height = bounds.bottom - bounds.top;
  const UINT dpi = GetDpiForWindow(window);
  if (!IsZoomed(window)) {
    const int edge = GetSystemMetricsForDpi(SM_CXSIZEFRAME, dpi) +
                     GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
    const bool left = x < edge, right = x >= width - edge;
    if (y < edge) return left ? HTTOPLEFT : right ? HTTOPRIGHT : HTTOP;
    if (y >= height - edge) return left ? HTBOTTOMLEFT : right ? HTBOTTOMRIGHT : HTBOTTOM;
    if (left) return HTLEFT;
    if (right) return HTRIGHT;
  }
  return HTCLIENT;
}

LRESULT CALLBACK FlutterFrameHit(HWND child, UINT message, WPARAM wparam,
                                LPARAM lparam, UINT_PTR, DWORD_PTR) {
  if (message == WM_NCHITTEST && FrameHit(GetParent(child), lparam) != HTCLIENT) {
    return HTTRANSPARENT;
  }
  return DefSubclassProc(child, message, wparam, lparam);
}
}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project,
                             bool start_maximized)
    : project_(project), start_maximized_(start_maximized) {
  DWORD dock = 0;
  DWORD size = sizeof(dock);
  if (RegGetValueW(HKEY_CURRENT_USER, kBrowserSettingsKey, kDevToolsDockValue,
                   RRF_RT_REG_DWORD, nullptr, &dock, &size) == ERROR_SUCCESS &&
      size == sizeof(dock) && dock <= static_cast<DWORD>(DevToolsDock::window)) {
    devtools_dock_ = static_cast<DevToolsDock>(dock);
  }
}

FlutterWindow::~FlutterWindow() {}

void FlutterWindow::CaptureTabPreview(int32_t id) {
  const auto found = browser_tabs_.find(id);
  if (found == browser_tabs_.end()) return;
  auto& tab = found->second;
  const auto url = tab.browser->GetMainFrame()->GetURL().ToString();
  if (url.empty() || url == "about:blank" || tab.browser->IsLoading()) return;
  const auto now = GetTickCount64();
  if (tab.preview_requested && now - tab.preview_requested < 1000) return;
  tab.preview_requested = now;
  auto host = tab.browser->GetHost();
  const auto browser_id = tab.browser->GetIdentifier();
  tab.preview_registration = host->AddDevToolsMessageObserver(
      new TabScreenshotObserver(
          [this, id, browser_id, url,
           lifetime = std::weak_ptr<int>(browser_lifetime_)](std::string image) {
            if (lifetime.expired() || image.empty() || image.size() > 4 * 1024 * 1024) return;
            const auto current = browser_tabs_.find(id);
            if (current == browser_tabs_.end() ||
                current->second.browser->GetIdentifier() != browser_id ||
                current->second.browser->GetMainFrame()->GetURL().ToString() != url) return;
            current->second.preview_url = url;
            current->second.preview_image = std::move(image);
          }));
  auto params = CefDictionaryValue::Create();
  params->SetString("format", "jpeg");
  params->SetInt("quality", 45);
  params->SetBool("fromSurface", true);
  host->ExecuteDevToolsMethod(TabScreenshotObserver::kScreenshotMessage,
                              "Page.captureScreenshot", params);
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

bool FlutterWindow::DismissBookmarkMenuForInput(const MSG& message) {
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

bool FlutterWindow::SetTabPreviewRegion(const std::vector<BrowserCutout>& cutouts) {
  const auto active = browser_tabs_.find(active_browser_tab_);
  if (cutouts.empty() || active == browser_tabs_.end() ||
      active->second.site_panel_visible || !active->second.failed_url.empty()) {
    ClearTabPreviewRegion();
    return true;
  }
  const HWND child = active->second.browser->GetHost()->GetWindowHandle();
  if (preview_clipped_window_ != child) ClearTabPreviewRegion();
  const auto apply = [&](HWND window, HWND& clipped) {
    RECT area{};
    if (!GetWindowRect(window, &area)) return false;
    POINT origin{area.left, area.top};
    ScreenToClient(GetHandle(), &origin);
    const auto dpi = GetDpiForWindow(GetHandle());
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
    const bool applied = valid && SetWindowRgn(window, region, TRUE);
    if (!applied && region) DeleteObject(region);
    if (applied) clipped = window;
    return applied;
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
          SetMobilePreview(tab, device);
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
  SetWindowPos(window, HWND_TOP, bounds.left, bounds.top,
               bounds.right - bounds.left, bounds.bottom - bounds.top,
               SWP_NOACTIVATE | SWP_SHOWWINDOW);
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
        const int top = self->BrowserContentTop();
        const int extent = horizontal ? area.bottom - top : area.right;
        const int available = extent -
            DevToolsSplitterHitSize(GetDpiForWindow(self->GetHandle()));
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

void FlutterWindow::SetMobilePreview(BrowserTab& tab, BrowserTab::Device device) {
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
  if (browser_channel_) {
    using flutter::EncodableMap;
    using flutter::EncodableValue;
    browser_channel_->InvokeMethod("mobilePreviewState",
        std::make_unique<EncodableValue>(EncodableMap{
            {EncodableValue("id"), EncodableValue(active_browser_tab_)},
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

void FlutterWindow::LayoutMobilePreview(BrowserTab& tab, RECT& page) {
  if (tab.device == BrowserTab::Device::desktop) return;
  const bool landscape = tab.device == BrowserTab::Device::landscape;
  const int width = tab.device_width;
  const int height = tab.device_height;
  const double dpi = GetDpiForWindow(GetHandle()) / 96.0;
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

void FlutterWindow::LayoutBrowserTab() {
  const auto active = browser_tabs_.find(active_browser_tab_);
  if (active == browser_tabs_.end() || !active->second.has_navigation ||
      !GetHandle()) return;
  if (active->second.site_panel_visible || !active->second.failed_url.empty()) {
    ParkBrowserPane(active->second.browser->GetHost()->GetWindowHandle());
    if (docked_devtools_ && docked_devtools_tab_ == active_browser_tab_ &&
        devtools_dock_ != DevToolsDock::window) {
      ShowWindow(docked_devtools_->GetHost()->GetWindowHandle(), SW_HIDE);
      if (devtools_splitter_) ShowWindow(devtools_splitter_, SW_HIDE);
    }
    return;
  }
  const auto area = GetClientArea();
  const int top = BrowserContentTop();
  RECT page{0, top, area.right, std::max(static_cast<LONG>(top), area.bottom)};
  if (docked_devtools_ && docked_devtools_tab_ == active_browser_tab_ &&
      devtools_dock_ != DevToolsDock::window) {
    LayoutDevTools(page);
  } else if (devtools_splitter_) {
    ShowWindow(devtools_splitter_, SW_HIDE);
    SendDevToolsSplitter();
  }
  if (active->second.device != BrowserTab::Device::desktop) {
    const auto dpi = GetDpiForWindow(GetHandle());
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
    LayoutMobilePreview(active->second, page);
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
}  // namespace

bool FlutterWindow::CreateBrowserTab(int32_t id, std::string url) {
  using flutter::EncodableMap;
  using flutter::EncodableValue;
  pending_browser_tabs_.emplace(id, std::move(url));
  const bool cold = !IsCefInitialized();
  if (cold) TraceBrowserStartup("cef_start", id);
  auto context = BrowserContext(true);
  if (cold) TraceBrowserStartup(context ? "cef_ready" : "cef_failed", id);
  TraceBrowserStartup("browser_create_requested", id);
  std::function<void(double)> on_first_paint;
  if (StartupTraceEnabled()) {
    on_first_paint = [this, id, lifetime = std::weak_ptr<int>(browser_lifetime_)](
                         double page_paint_ms) {
      if (!lifetime.expired()) {
        TraceBrowserStartup("first_contentful_paint", id, nullptr, page_paint_ms);
      }
    };
  }
  const bool started = OpenCefTabAsync(
      GetHandle(), context,
      AllowBrowserNavigation,
      [this, id, lifetime = std::weak_ptr<int>(browser_lifetime_)](
                 CefRefPtr<CefBrowser> source, const CefString* title,
                 const CefString* favicon, double progress,
                 const CefString& failed_url, int error_code) {
        if (lifetime.expired()) return;
        auto tab = browser_tabs_.find(id);
        if (!browser_channel_ || tab == browser_tabs_.end() ||
            !tab->second.has_navigation ||
            source->GetIdentifier() != tab->second.browser->GetIdentifier()) return;
        const auto frame = source->GetMainFrame();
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
          const auto https_only = context ? context->GetPreference("https_only_mode_enabled") : nullptr;
          const auto balanced = context ? context->GetPreference("https_first_balanced_mode_enabled") : nullptr;
          tab->second.https_upgrade_failed =
              (https_only && https_only->GetBool()) || (balanced && balanced->GetBool());
        }
        if (was_failed != failed && id == active_browser_tab_) {
          ClearTabPreviewRegion();
          LayoutBrowserTab();
        }
        auto url = failed ? tab->second.failed_url : frame->GetURL().ToString();
        if (!failed) {
          const auto entry = source->GetHost()->GetVisibleNavigationEntry();
          if (entry) {
            const auto display_url = entry->GetDisplayURL().ToString();
            if (display_url.starts_with("view-source:")) url = display_url;
          }
        }
        if (url != tab->second.url) {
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
        if (!failed && progress >= 0) state.emplace(EncodableValue("progress"), EncodableValue(progress));
        if (favicon) state.emplace(EncodableValue("favicon"), EncodableValue(favicon->ToString()));
        browser_channel_->InvokeMethod("state", std::make_unique<EncodableValue>(std::move(state)));
      }, [lifetime = std::weak_ptr<int>(browser_lifetime_)](
                 std::string url, std::string name) {
        if (lifetime.expired()) return;
        auto download = std::make_unique<std::pair<std::string, std::string>>(
            std::move(url), std::move(name));
        if (download_window) SendMessageW(download_window, kBrowserDownload, 0,
                                          reinterpret_cast<LPARAM>(download.get()));
      }, [id, lifetime = std::weak_ptr<int>(browser_lifetime_)](
                 std::string frame_id, std::string page_url,
                 std::string command) {
        if (lifetime.expired()) return;
        auto cast = std::make_unique<
            std::tuple<int32_t, std::string, std::string, std::string>>(
            id, std::move(frame_id), std::move(page_url), std::move(command));
        if (download_window) SendMessageW(download_window, kBrowserCastCommand, 0,
                                          reinterpret_cast<LPARAM>(cast.get()));
      }, [this, id, lifetime = std::weak_ptr<int>(browser_lifetime_)](
              CefWindowInfo& info, CefRefPtr<CefClient>& client,
              bool* use_default_window) {
        if (lifetime.expired() || id != active_browser_tab_) return;
        if (docked_devtools_tab_ != id || info.parent_window != GetHandle() ||
            !(info.style & WS_CHILD)) {
          ConfigureDevToolsPopup(id, info, client);
        }
        *use_default_window = true;
      }, [this, id, lifetime = std::weak_ptr<int>(browser_lifetime_)] {
        if (lifetime.expired() || !browser_channel_ ||
            id != active_browser_tab_) return;
        browser_channel_->InvokeMethod("openPasswords", nullptr);
      }, [this, id, lifetime = std::weak_ptr<int>(browser_lifetime_)](
             CefRefPtr<CefBrowser> source, const std::string& username,
             const std::string& password) {
        if (lifetime.expired() || !browser_channel_ || !source) return;
        const auto frame = source->GetMainFrame();
        if (!frame) return;
        CefURLParts parts;
        if (!CefParseURL(frame->GetURL(), parts)) return;
        const CefString scheme(&parts.scheme);
        if ((scheme != "http" && scheme != "https") ||
            CefString(&parts.host).empty()) return;
        auto site = CefString(&parts.origin).ToString();
        if (!site.empty() && site.back() == '/') site.pop_back();
        if (site.empty() || site.size() > 256) return;
        browser_channel_->InvokeMethod("loginCaptured",
            std::make_unique<EncodableValue>(EncodableMap{
                {EncodableValue("id"), EncodableValue(id)},
                {EncodableValue("site"), EncodableValue(site)},
                {EncodableValue("username"), EncodableValue(username)},
                {EncodableValue("password"), EncodableValue(password)},
            }));
      }, [this, id, lifetime = std::weak_ptr<int>(browser_lifetime_)](
              CefRefPtr<CefBrowser> browser) {
        if (lifetime.expired()) {
          browser->GetHost()->CloseBrowser(true);
          return;
        }
        const auto pending = pending_browser_tabs_.find(id);
        if (pending == pending_browser_tabs_.end()) {
          browser->GetHost()->CloseBrowser(true);
          return;
        }
        auto target = std::move(pending->second);
        pending_browser_tabs_.erase(pending);
        BrowserTab tab;
        tab.browser = browser;
        tab.has_navigation = !target.empty();
        browser_tabs_.emplace(id, std::move(tab));
        TraceBrowserStartup("browser_ready", id);
        if (id == 0 && browser_channel_) {
          browser_channel_->InvokeMethod("startupBrowserReady",
              std::make_unique<EncodableValue>(true));
        }
        const auto pane = browser->GetHost()->GetWindowHandle();
        ParkBrowserPane(pane);
        if (!target.empty() && active_browser_tab_ == id) {
          // Let Chromium finish its creation callback before presenting the pane.
          PostMessageW(GetHandle(), kRefreshBrowserPane, id, browser->GetIdentifier());
        }
        if (!target.empty()) {
          TraceBrowserStartup("navigation_started", id);
          browser->GetMainFrame()->LoadURL(target);
        }
      }, std::move(on_first_paint),
      [this, id, lifetime = std::weak_ptr<int>(browser_lifetime_)](
          CefRefPtr<CefBrowser> browser, bool playing) {
        if (lifetime.expired() || !browser_channel_) return;
        const auto tab = browser_tabs_.find(id);
        if (tab == browser_tabs_.end() ||
            tab->second.browser->GetIdentifier() != browser->GetIdentifier()) return;
        browser_channel_->InvokeMethod("tabAudio", std::make_unique<EncodableValue>(
            EncodableMap{{EncodableValue("id"), EncodableValue(id)},
                         {EncodableValue("playing"), EncodableValue(playing)}}));
      },
      [this, id, lifetime = std::weak_ptr<int>(browser_lifetime_)](
          const CefString& url) {
        if (lifetime.expired() || !browser_channel_ ||
            id != active_browser_tab_ || !AllowBrowserTabUrl(url)) return;
        browser_channel_->InvokeMethod("viewSource",
            std::make_unique<EncodableValue>("view-source:" + url.ToString()));
      });
  if (!started) pending_browser_tabs_.erase(id);
  return started;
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

void FlutterWindow::ConfigureBrowserTabs() {
  using flutter::EncodableMap;
  using flutter::EncodableValue;
  browser_channel_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      flutter_controller_->engine()->messenger(), "clear_download/browser",
      &flutter::StandardMethodCodec::GetInstance());
  browser_channel_->SetMethodCallHandler([this](const auto& call, auto result) {
    const auto* args = call.arguments() ? std::get_if<EncodableMap>(call.arguments()) : nullptr;
    const auto id_key = EncodableValue("id");
    if (!args || !args->contains(id_key) || !std::holds_alternative<int32_t>(args->at(id_key))) {
      result->Error("invalid_tab");
      return;
    }
    const auto id = std::get<int32_t>(args->at(id_key));
    const auto& method = call.method_name();
    if (method == "showBookmarksBar" || method == "hideBookmarksBar") {
      bookmarks_bar_visible_ = method == "showBookmarksBar";
      LayoutBrowserTab();
      result->Success();
      return;
    }
    if (method == "privacyPreferences" || method == "setPrivacyPreference" ||
        method == "setCookieException" || method == "removeCookieException") {
      constexpr char kCookieMode[] = "profile.cookie_controls_mode";
      constexpr char kHttpsOnly[] = "https_only_mode_enabled";
      constexpr char kCookieExceptions[] = "profile.content_settings.exceptions.cookies";
      auto context = BrowserContext(true);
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
        if (cookie_mode && cookie_mode->GetType() == VTYPE_INT) {
          state.emplace(EncodableValue("blockThirdParty"), EncodableValue(cookie_mode->GetInt() == 1));
          state.emplace(EncodableValue("cookieWritable"), EncodableValue(context->CanSetPreference(kCookieMode)));
        }
        if (https_only && https_only->GetType() == VTYPE_BOOL) {
          state.emplace(EncodableValue("httpsOnly"), EncodableValue(https_only->GetBool()));
          state.emplace(EncodableValue("httpsWritable"), EncodableValue(context->CanSetPreference(kHttpsOnly)));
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
      if (id != active_browser_tab_ || found == browser_tabs_.end() ||
          !found->second.site_panel_visible || !expected) {
        result->Error("page_unavailable");
        return;
      }
      auto& tab = found->second;
      const auto frame = tab.browser->GetMainFrame();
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
    if (method == "openCurrentSitePanel" || method == "closeCurrentSitePanel") {
      const auto found = browser_tabs_.find(id);
      if (found == browser_tabs_.end()) {
        result->Success();
        return;
      }
      auto& tab = found->second;
      if (method == "closeCurrentSitePanel") {
        tab.site_panel_visible = false;
        tab.microphone_test_registration = nullptr;
        if (id == active_browser_tab_) LayoutBrowserTab();
        result->Success();
        return;
      }
      if (id != active_browser_tab_) {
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
      tab.site_panel_visible = true;
      ParkBrowserPane(host->GetWindowHandle());
      if (docked_devtools_ && docked_devtools_tab_ == id &&
          devtools_dock_ != DevToolsDock::window) {
        ShowWindow(docked_devtools_->GetHost()->GetWindowHandle(), SW_HIDE);
        if (devtools_splitter_) ShowWindow(devtools_splitter_, SW_HIDE);
      }
      result->Success(EncodableValue(connection));
      return;
    }
    if (method == "sitePermissionRules" || method == "removeSitePermissionRule") {
      auto context = BrowserContext(true);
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
      auto context = BrowserContext(true);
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
      auto context = BrowserContext(true);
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
      ReadBilibiliBrowserSession(std::move(result));
      return;
    }
    if (method == "takeDownloads") {
      flutter::EncodableList items;
      for (const auto& [url, name] : pending_downloads_) {
        items.emplace_back(EncodableMap{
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
      if (args->contains(json_key) && args->contains(frame_key) &&
          std::holds_alternative<std::string>(args->at(json_key)) &&
          std::holds_alternative<std::string>(args->at(frame_key))) {
        const auto json = std::get<std::string>(args->at(json_key));
        const auto frame_id = std::get<std::string>(args->at(frame_key));
        const auto tab = browser_tabs_.find(id);
        if (tab != browser_tabs_.end() && tab->second.browser) {
          const auto frame = tab->second.browser->GetFrameByIdentifier(frame_id);
          if (frame) {
            std::string literal;
            literal.reserve(json.size() + 8);
            literal += '"';
            for (const char ch : json) {
              switch (ch) {
                case '\\': literal += "\\\\"; break;
                case '"': literal += "\\\""; break;
                case '\n': literal += "\\n"; break;
                case '\r': literal += "\\r"; break;
                case '\t': literal += "\\t"; break;
                default: literal += ch; break;
              }
            }
            literal += '"';
            frame->ExecuteJavaScript(
                std::string("window.__clearDownloadCastState?.(JSON.parse(") +
                    literal + "));",
                frame->GetURL(), 1);
          }
        }
      }
      result->Success();
      return;
    }
    if (method == "newWindow" || method == "showDownloads") {
      PostThreadMessageW(GetCurrentThreadId(),
          method == "newWindow" ? kNewWindow : kShowDownloads, 0, 0);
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
    if (method == "fillSavedLogin") {
      const auto entry = args->find(EncodableValue("loginId"));
      const auto* login = entry == args->end() ? nullptr :
          std::get_if<std::string>(&entry->second);
      if (id != active_browser_tab_ || existing == browser_tabs_.end() || !login) {
        result->Error("invalid_login_target");
        return;
      }
      FillBrowserPassword(existing->second.browser, *login, browser_lifetime_,
                          std::move(result));
      return;
    }
    if (method == "tabPreviewImage") {
      if (existing == browser_tabs_.end()) {
        result->Success();
        return;
      }
      auto& tab = existing->second;
      CaptureTabPreview(id);
      if (tab.preview_url == tab.browser->GetMainFrame()->GetURL().ToString()) {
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
      if (existing == browser_tabs_.end()) {
        result->Success();
        return;
      }
      auto& tab = existing->second;
      auto browser = tab.browser;
      const bool failed = !tab.failed_url.empty();
      const auto url = failed ? tab.failed_url : browser->GetMainFrame()->GetURL().ToString();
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
                if (current.browser->GetIdentifier() == browser_id &&
                    current.browser->GetMainFrame()->GetURL().ToString() == url &&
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
      }));
      return;
    }
    if (method == "select") {
      ClearTabPreviewRegion();
      if (id != active_browser_tab_) CloseDockedDevTools();
      const auto previous = browser_tabs_.find(active_browser_tab_);
      if (previous != browser_tabs_.end() && active_browser_tab_ != id) {
        CaptureTabPreview(active_browser_tab_);
        ParkBrowserPane(previous->second.browser->GetHost()->GetWindowHandle());
      }
      active_browser_tab_ = id;
      LayoutBrowserTab();
    } else if (method == "close") {
      pending_browser_tabs_.erase(id);
      if (const auto queued = queued_navigations_.find(id);
          queued != queued_navigations_.end()) {
        queued->second.result->Success();
        queued_navigations_.erase(queued);
      }
      if (existing != browser_tabs_.end()) {
        if (id == docked_devtools_tab_) CloseDockedDevTools();
        if (id == active_browser_tab_) ClearTabPreviewRegion();
        auto browser = existing->second.browser;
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
      const bool bookmark_batch = source && *source == "bookmark_batch";
      if (id < 0 || (!bookmark_batch && id != active_browser_tab_) || !address ||
          !AllowBrowserNavigation(*address)) {
        result->Error("invalid_address");
        return;
      }
      std::string url = *address;
      const auto pending = pending_browser_tabs_.find(id);
      TraceBrowserStartup("navigation_requested", id,
                          source ? source->c_str() : "manual");
      if (existing != browser_tabs_.end()) {
        existing->second.preview_requested = 0;
        existing->second.preview_image.clear();
        existing->second.preview_url.clear();
        existing->second.preview_registration = nullptr;
        if (!existing->second.has_navigation) {
          existing->second.has_navigation = true;
          LayoutBrowserTab();
        }
        TraceBrowserStartup("navigation_started", id);
        existing->second.browser->GetMainFrame()->LoadURL(url);
      } else {
        if (pending != pending_browser_tabs_.end()) {
          pending->second = url;
        } else if (bookmark_batch || !IsCefInitialized() || queued_navigations_.contains(id)) {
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
      if (id != active_browser_tab_ || existing == browser_tabs_.end()) {
        result->Error("page_unavailable");
        return;
      }
      const auto host = existing->second.browser->GetHost();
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
      if (id != active_browser_tab_ || existing == browser_tabs_.end() ||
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
      if (id != active_browser_tab_ || existing == browser_tabs_.end()) {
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
      SetMobilePreview(tab, method == "mobileDesktop" ? Device::desktop :
          tab.device_width > tab.device_height ? Device::landscape : Device::portrait);
    } else if (method == "back" || method == "forward" || method == "reload") {
      if (existing != browser_tabs_.end()) {
        auto browser = existing->second.browser;
        if (method == "back") browser->GoBack();
        if (method == "forward") browser->GoForward();
        if (method == "reload") {
          const auto& failed_url = existing->second.failed_url;
          if (failed_url.empty()) browser->Reload();
          else browser->GetMainFrame()->LoadURL(failed_url);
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
  constexpr DWORD kBorderColor = 34;
  constexpr int kRound = 2;
  constexpr COLORREF kFrameColor = RGB(166, 151, 187);
  DwmSetWindowAttribute(GetHandle(), kCornerPreference, &kRound, sizeof(kRound));
  DwmSetWindowAttribute(GetHandle(), kBorderColor, &kFrameColor, sizeof(kFrameColor));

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
  flutter::MethodChannel<flutter::EncodableValue> explorer_channel(
      flutter_controller_->engine()->messenger(), "clear_download/explorer",
      &flutter::StandardMethodCodec::GetInstance());
  explorer_channel.SetMethodCallHandler([](const auto& call, auto result) {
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
    } else if (method != "open" && method != "openBilibili" && method != "openDouyin") {
      result->NotImplemented();
    } else if (quark_login_ && quark_login_->IsOpen()) {
      result->Error("already_open");
    } else {
      quark_login_ = QuarkLoginWindow::Open(
          GetHandle(), std::move(result),
          method == "openDouyin" ? LoginSite::Douyin :
          method == "openBilibili" ? LoginSite::Bilibili : LoginSite::Quark);
    }
  });
  flutter::MethodChannel<flutter::EncodableValue> douyin_channel(
      flutter_controller_->engine()->messenger(), "clear_download/douyin",
      &flutter::StandardMethodCodec::GetInstance());
  douyin_channel.SetMethodCallHandler([this](const auto& call, auto result) {
    if (call.method_name() == "cancel") {
      if (douyin_) douyin_->Close();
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
    using Value = flutter::EncodableValue;
    const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
    if (!args) {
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
    douyin_ = DouyinWebView::Start(GetHandle(), std::get<std::string>(url->second),
                                 std::get<std::string>(script->second),
                                 std::move(result));
  });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());
  SetWindowSubclass(flutter_controller_->view()->GetNativeWindow(), FlutterFrameHit, 1, 0);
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
    // A configured homepage or immediate user navigation can initialize CEF
    // first. Otherwise prewarm it once the first frame is visible and input is idle.
    if (browser_channel_) {
      browser_channel_->InvokeMethod("startupBrowserReady",
          std::make_unique<flutter::EncodableValue>(false));
    }
    if (!IsCefInitialized()) {
      SetTimer(GetHandle(), kCefWarmupTimer, kCefWarmupDelayMs, nullptr);
    }
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

void FlutterWindow::OnDestroy() {
  if (const auto hwnd = GetHandle()) {
    KillTimer(hwnd, kCefNavigationTimer);
    KillTimer(hwnd, kCefWarmupTimer);
  }
  if (last_active_window == GetHandle()) last_active_window = nullptr;
  ClearTabPreviewRegion();
  browser_lifetime_.reset();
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

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == kActivateWindow) {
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
    return 0;
  }
  if (message == WM_TIMER && wparam == kCefWarmupTimer) {
    KillTimer(hwnd, kCefWarmupTimer);
    if (IsCefInitialized() || !queued_navigations_.empty()) return 0;
    if (!IsWindowVisible(hwnd) || IsIconic(hwnd)) {
      SetTimer(hwnd, kCefWarmupTimer, kCefWarmupDelayMs, nullptr);
      return 0;
    }
    LASTINPUTINFO input{};
    input.cbSize = sizeof(input);
    if (GetLastInputInfo(&input)) {
      const DWORD idle = GetTickCount() - input.dwTime;
      if (idle < kCefWarmupInputQuietMs) {
        SetTimer(hwnd, kCefWarmupTimer, kCefWarmupInputQuietMs - idle, nullptr);
        return 0;
      }
    }
    TraceBrowserStartup("cef_warmup_start", -1, "idle");
    const auto context = BrowserContext(true);
    TraceBrowserStartup(context ? "cef_warmup_ready" : "cef_warmup_failed", -1, "idle");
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
    const auto& [url, name] =
        *reinterpret_cast<const std::pair<std::string, std::string>*>(lparam);
    pending_downloads_.emplace_back(url, name);
    ShowWindow(hwnd, IsIconic(hwnd) ? SW_RESTORE : SW_SHOW);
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
    if (IsZoomed(hwnd)) {
      MONITORINFO monitor{};
      monitor.cbSize = sizeof(monitor);
      if (GetMonitorInfoW(MonitorFromRect(&area, MONITOR_DEFAULTTONEAREST), &monitor)) {
        area = monitor.rcWork;
      }
    }
    return 0;
  }
  if (message == WM_NCHITTEST) return FrameHit(hwnd, lparam);
  if (message == WM_SIZE && wparam != SIZE_MINIMIZED && browser_channel_) {
    browser_channel_->InvokeMethod("windowState",
        std::make_unique<flutter::EncodableValue>(IsZoomed(hwnd) != FALSE));
  }
  if (message == WM_SIZE || message == WM_DPICHANGED) LayoutBrowserTab();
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
