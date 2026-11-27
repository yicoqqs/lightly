#include "quark_login_window.h"

#include "cef_browser.h"
#include "include/cef_cookie.h"
#include <shlwapi.h>
#include <urlmon.h>
#include <wrl.h>

#include <algorithm>
#include <cmath>
#include <map>
#include <string>
#include <utility>

#include "utils.h"
#include "win32_window.h"

namespace {
using Microsoft::WRL::ComPtr;
using Result = flutter::MethodResult<flutter::EncodableValue>;
constexpr wchar_t kWindowClass[] = L"ClearDownloadQuarkLogin";
constexpr wchar_t kLoginUrl[] = L"https://pan.quark.cn/?fr=pc&platform=pc";
constexpr wchar_t kCookieUrl[] = L"https://pan.quark.cn/account/info";
constexpr wchar_t kUcLoginUrl[] = L"https://drive.uc.cn/";
constexpr wchar_t kUcCookieUrl[] = L"https://drive.uc.cn/account/info";
constexpr UINT_PTR kCookieTimer = 1;
constexpr UINT kSessionDetected = WM_APP + 1;

bool IsLoginUri(const wchar_t* url, LoginSite site) {
  ComPtr<IUri> uri;
  if (!url || FAILED(CreateUri(url, 0, 0, &uri))) return false;
  DWORD scheme = 0;
  if (FAILED(uri->GetScheme(&scheme)) || scheme != URL_SCHEME_HTTPS) return false;
  BSTR host = nullptr;
  if (FAILED(uri->GetHost(&host)) || !host) return false;
  const std::wstring domain(host, SysStringLen(host));
  SysFreeString(host);
  const auto matches = [&domain](const std::wstring& root) {
    return domain == root ||
           (domain.size() > root.size() &&
            domain.compare(domain.size() - root.size() - 1,
                           root.size() + 1, L"." + root) == 0);
  };
  if (site == LoginSite::Douyin) return matches(L"douyin.com");
  if (site == LoginSite::Uc) return matches(L"uc.cn");
  return site == LoginSite::Bilibili ? matches(L"bilibili.com")
                  : matches(L"quark.cn") || matches(L"uc.cn");
}

class LoginCookies final : public CefCookieVisitor {
 public:
  using Cookies = std::map<std::wstring, std::wstring>;
  explicit LoginCookies(std::function<void(Cookies)> done)
      : done_(std::move(done)) {}

  bool Visit(const CefCookie& cookie, int, int, bool&) override {
    auto name = CefString(&cookie.name).ToWString();
    auto value = CefString(&cookie.value).ToWString();
    if (!name.empty() && !value.empty()) {
      fields_.emplace(std::move(name), std::move(value));
    }
    return true;
  }

 private:
  ~LoginCookies() override { done_(std::move(fields_)); }
  Cookies fields_;
  std::function<void(Cookies)> done_;
  IMPLEMENT_REFCOUNTING(LoginCookies);
};

bool HasDouyinSession(const LoginCookies::Cookies& cookies) {
  return cookies.count(L"sessionid") || cookies.count(L"sessionid_ss");
}

class LoginWindow final : public QuarkLoginWindow,
                          public std::enable_shared_from_this<LoginWindow> {
 public:
  LoginWindow(std::unique_ptr<Result> result, LoginSite site)
      : result_(std::move(result)), site_(site) {}

  void Start(HWND owner) {
    const HINSTANCE instance = GetModuleHandle(nullptr);
    WNDCLASSW window_class{};
    window_class.lpfnWndProc = WindowProc;
    window_class.hInstance = instance;
    window_class.hCursor = LoadCursor(nullptr, IDC_ARROW);
    window_class.hbrBackground = GetSysColorBrush(COLOR_WINDOW);
    window_class.lpszClassName = kWindowClass;
    RegisterClassW(&window_class);
    MONITORINFO monitor{};
    monitor.cbSize = sizeof(monitor);
    GetMonitorInfoW(MonitorFromWindow(owner, MONITOR_DEFAULTTONEAREST), &monitor);
    const RECT work = monitor.rcWork;
    const int width = std::clamp(static_cast<int>(work.right - work.left - 32), 360, 1180);
    const int height = std::clamp(static_cast<int>(work.bottom - work.top - 32), 300, 760);
    HWND window = CreateWindowExW(
        WS_EX_DLGMODALFRAME, kWindowClass,
        site_ == LoginSite::Douyin ? L"\u8F7B - \u6296\u97F3\u767B\u5F55" :
        site_ == LoginSite::Uc ? L"\u8F7B - UC \u7F51\u76D8\u767B\u5F55" :
        site_ == LoginSite::Bilibili ? L"\u8F7B - B \u7AD9\u767B\u5F55"
                  : L"\u8F7B - \u5938\u514B\u767B\u5F55",
        WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN,
        work.left + (work.right - work.left - width) / 2,
        work.top + (work.bottom - work.top - height) / 2,
        width, height, owner, nullptr, instance, this);
    if (!window) {
      Fail("window_unavailable");
      return;
    }
    ApplyAppCaptionColors(window);
    ShowWindow(window, SW_SHOW);
    const wchar_t* url = site_ == LoginSite::Douyin ? L"https://www.douyin.com/" :
        site_ == LoginSite::Uc ? kUcLoginUrl :
        site_ == LoginSite::Bilibili ? L"https://passport.bilibili.com/login" : kLoginUrl;
    auto context = BrowserContext(site_ == LoginSite::Douyin);
    browser_ = OpenCefBrowser(hwnd_, url, context,
        [site = site_](const CefString& target) {
          return IsLoginUri(target.ToWString().c_str(), site);
        }, true);
    if (!browser_) {
      Fail("runtime_unavailable");
      return;
    }
    Layout();
    SetTimer(hwnd_, kCookieTimer, 1000, nullptr);
  }

  bool IsOpen() const override { return hwnd_ != nullptr; }
  void Close() override {
    CloseBrowser();
    if (hwnd_) DestroyWindow(hwnd_);
  }

 private:
  static LRESULT CALLBACK WindowProc(HWND hwnd, UINT msg, WPARAM wparam, LPARAM lparam) {
    if (msg == WM_NCCREATE) {
      auto* create = reinterpret_cast<CREATESTRUCTW*>(lparam);
      auto* self = static_cast<LoginWindow*>(create->lpCreateParams);
      self->hwnd_ = hwnd;
      SetWindowLongPtrW(hwnd, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
    }
    auto* self = reinterpret_cast<LoginWindow*>(GetWindowLongPtrW(hwnd, GWLP_USERDATA));
    if (!self) return DefWindowProcW(hwnd, msg, wparam, lparam);
    switch (msg) {
      case WM_SIZE:
        self->Layout();
        return 0;
      case WM_TIMER:
        if (wparam == kCookieTimer) self->CheckCookies();
        return 0;
      case kSessionDetected: {
        auto result = std::move(self->result_);
        auto cookie = std::move(self->cookie_);
        self->Close();
        if (result) {
          if (self->site_ == LoginSite::Douyin) result->Success(flutter::EncodableValue(true));
          else result->Success(flutter::EncodableValue(std::move(cookie)));
        }
        return 0;
      }
      case WM_CLOSE:
        self->Close();
        return 0;
      case WM_DESTROY:
        KillTimer(hwnd, kCookieTimer);
        self->CloseBrowser();
        self->cookie_.clear();
        self->hwnd_ = nullptr;
        SetWindowLongPtrW(hwnd, GWLP_USERDATA, 0);
        if (auto result = std::move(self->result_)) result->Success();
        return 0;
    }
    return DefWindowProcW(hwnd, msg, wparam, lparam);
  }

  void CloseBrowser() {
    if (auto browser = std::exchange(browser_, nullptr)) {
      browser->GetHost()->CloseBrowser(true);
    }
  }

  void Layout() {
    if (!browser_) return;
    ResizeCefBrowser(hwnd_, browser_);
    RECT area{};
    GetClientRect(hwnd_, &area);
    const double css_width = area.right * 96.0 / GetDpiForWindow(hwnd_);
    browser_->GetHost()->SetZoomLevel(
        std::log(std::clamp(css_width / 1160.0, 0.65, 1.0)) / std::log(1.2));
  }

  void CheckCookies() {
    if (!browser_ || checking_ || !cookie_.empty()) return;
    auto context = browser_->GetHost()->GetRequestContext();
    auto manager = context->GetCookieManager(nullptr);
    if (!manager) return;
    checking_ = true;
    const wchar_t* url = site_ == LoginSite::Douyin ? L"https://www.douyin.com/" :
        site_ == LoginSite::Uc ? kUcCookieUrl :
        site_ == LoginSite::Bilibili ? L"https://api.bilibili.com/x/web-interface/nav" :
                                      kCookieUrl;
    manager->VisitUrlCookies(url, true, new LoginCookies(
        [weak = weak_from_this()](LoginCookies::Cookies fields) {
          // Cookie visitors complete on the CEF UI thread, which is the runner thread.
          auto self = weak.lock();
          if (!self || !self->IsOpen()) return;
          self->checking_ = false;
          self->HandleCookies(fields);
        }));
  }

  void HandleCookies(const LoginCookies::Cookies& fields) {
    if (site_ == LoginSite::Douyin) {
      if (!HasDouyinSession(fields)) return;
      if (PostMessageW(hwnd_, kSessionDetected, 0, 0)) {
        KillTimer(hwnd_, kCookieTimer);
      }
      return;
    }
    const bool authenticated = site_ == LoginSite::Bilibili ?
        fields.count(L"SESSDATA") != 0 : fields.count(L"__pus") && fields.count(L"__puus");
    if (!authenticated) return;
    std::wstring header;
    for (const auto& [name, value] : fields) {
      if (!header.empty()) header += L"; ";
      header += name + L"=" + value;
    }
    cookie_ = Utf8FromUtf16(header.c_str());
    if (!PostMessageW(hwnd_, kSessionDetected, 0, 0)) cookie_.clear();
  }

  void Fail(const char* code) {
    auto result = std::move(result_);
    Close();
    if (result) result->Error(code);
  }

  std::unique_ptr<Result> result_;
  const LoginSite site_;
  std::string cookie_;
  CefRefPtr<CefBrowser> browser_;
  HWND hwnd_ = nullptr;
  bool checking_ = false;
};
}  // namespace

void ReadDouyinBrowserSession(std::unique_ptr<Result> result) {
  auto context = BrowserContext(true);
  auto manager = context ? context->GetCookieManager(nullptr) : nullptr;
  if (!manager) {
    result->Error("runtime_unavailable");
    return;
  }
  auto reply = std::shared_ptr<Result>(std::move(result));
  manager->VisitUrlCookies("https://www.douyin.com/", true,
      new LoginCookies([reply](LoginCookies::Cookies cookies) {
        reply->Success(flutter::EncodableValue(HasDouyinSession(cookies)));
      }));
}

void ReadBilibiliBrowserSession(std::unique_ptr<Result> result) {
  auto context = BrowserContext(true);
  auto manager = context ? context->GetCookieManager(nullptr) : nullptr;
  if (!manager) {
    result->Success();
    return;
  }
  auto reply = std::shared_ptr<Result>(std::move(result));
  manager->VisitUrlCookies("https://api.bilibili.com/x/web-interface/nav", true,
      new LoginCookies([reply](LoginCookies::Cookies cookies) {
        if (!cookies.count(L"SESSDATA")) {
          reply->Success();
          return;
        }
        std::wstring header;
        for (const auto& [name, value] : cookies) {
          if (!header.empty()) header += L"; ";
          header += name + L"=" + value;
        }
        reply->Success(flutter::EncodableValue(Utf8FromUtf16(header.c_str())));
      }));
}

std::shared_ptr<QuarkLoginWindow> QuarkLoginWindow::Open(
    HWND owner, std::unique_ptr<Result> result, LoginSite site) {
  auto window = std::make_shared<LoginWindow>(std::move(result), site);
  window->Start(owner);
  return window;
}
