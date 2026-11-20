#include "douyin_webview.h"

#include "cef_browser.h"

#include <algorithm>
#include <string_view>

#include <utility>

namespace {
constexpr wchar_t kWindowClass[] = L"ClearDownloadDouyinResolver";
constexpr wchar_t kWorkPrefix[] = L"https://www.douyin.com/video/";
constexpr UINT kFinished = WM_APP + 1;

bool IsWorkUrl(std::wstring_view url) {
  constexpr std::wstring_view prefix(kWorkPrefix);
  if (url.substr(0, prefix.size()) != prefix) return false;
  const auto id = url.substr(prefix.size());
  return id.size() >= 8 && id.size() <= 30 &&
         std::all_of(id.begin(), id.end(),
                     [](wchar_t ch) { return ch >= L'0' && ch <= L'9'; });
}

std::wstring FromUtf8(const std::string& input) {
  const auto length = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                         input.c_str(), -1, nullptr, 0);
  if (length <= 1) return {};
  std::wstring output(length, L'\0');
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, input.c_str(), -1,
                      output.data(), length);
  output.resize(length - 1);
  return output;
}

class Session final : public DouyinWebView,
                      public std::enable_shared_from_this<Session> {
 public:
  Session(std::wstring url, std::wstring script, std::unique_ptr<Result> result)
      : url_(std::move(url)), script_(std::move(script)), result_(std::move(result)) {}

  void Open(HWND owner) {
    const auto instance = GetModuleHandleW(nullptr);
    WNDCLASSW window_class{};
    window_class.lpfnWndProc = WindowProc;
    window_class.hInstance = instance;
    window_class.lpszClassName = kWindowClass;
    RegisterClassW(&window_class);
    if (!CreateWindowExW(WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE, kWindowClass, L"",
                         WS_POPUP, GetSystemMetrics(SM_XVIRTUALSCREEN) - 1100,
                         0, 1024, 768, owner, nullptr, instance, this)) {
      result_->Error("window_unavailable");
      result_.reset();
      return;
    }
    // Douyin defers video loading when the parent window is hidden.
    ShowWindow(window_, SW_SHOWNOACTIVATE);
    if (!SetTimer(window_, 1, 45000, nullptr)) {
      Finish("window_unavailable");
      return;
    }
    browser_ = OpenCefBrowser(window_, url_, BrowserContext(true),
        [target = url_](const CefString& url) {
          const auto value = url.ToWString();
          auto path = std::wstring_view(value).substr(0, value.find_first_of(L"?#"));
          if (!path.empty() && path.back() == L'/') path.remove_suffix(1);
          return path == target;
        }, false, script_, [weak = weak_from_this()](std::string json) {
          auto self = weak.lock();
          if (!self || !self->IsOpen() || self->finishing_) return;
          self->json_ = std::move(json);
          self->Finish("");
        });
    if (!browser_) Finish("runtime_unavailable");
  }

  bool IsOpen() const override { return window_ != nullptr; }
  void Close() override {
    CloseBrowser();
    if (window_) DestroyWindow(window_);
  }

 private:
  static LRESULT CALLBACK WindowProc(HWND window, UINT message, WPARAM wparam,
                                     LPARAM lparam) {
    if (message == WM_NCCREATE) {
      auto* create = reinterpret_cast<CREATESTRUCTW*>(lparam);
      auto* self = static_cast<Session*>(create->lpCreateParams);
      self->window_ = window;
      SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(self));
    }
    auto* self = reinterpret_cast<Session*>(GetWindowLongPtrW(window, GWLP_USERDATA));
    if (!self) return DefWindowProcW(window, message, wparam, lparam);
    switch (message) {
      case WM_TIMER:
        self->Finish("timed_out");
        return 0;
      case kFinished: {
        auto result = std::move(self->result_);
        self->Close();
        if (self->error_.empty()) result->Success(flutter::EncodableValue(self->json_));
        else result->Error(self->error_);
        return 0;
      }
      case WM_DESTROY:
        KillTimer(window, 1);
        self->window_ = nullptr;
        SetWindowLongPtrW(window, GWLP_USERDATA, 0);
        self->CloseBrowser();
        if (auto result = std::move(self->result_)) result->Error("cancelled");
        return 0;
    }
    return DefWindowProcW(window, message, wparam, lparam);
  }

  void Finish(const char* error) {
    if (!window_ || finishing_) return;
    finishing_ = true;
    error_ = error;
    PostMessageW(window_, kFinished, 0, 0);
  }

  void CloseBrowser() {
    if (auto browser = std::exchange(browser_, nullptr)) {
      browser->GetHost()->CloseBrowser(true);
    }
  }

  std::wstring url_;
  std::wstring script_;
  std::unique_ptr<Result> result_;
  HWND window_ = nullptr;
  CefRefPtr<CefBrowser> browser_;
  bool finishing_ = false;
  std::string error_;
  std::string json_;
};
}  // namespace

std::shared_ptr<DouyinWebView> DouyinWebView::Start(
    HWND owner, const std::string& url, const std::string& script,
    std::unique_ptr<Result> result) {
  auto work = FromUtf8(url);
  auto extraction = FromUtf8(script);
  if (!IsWorkUrl(work) || extraction.empty()) {
    result->Error("invalid_work");
    return nullptr;
  }
  auto session = std::make_shared<Session>(std::move(work), std::move(extraction),
                                            std::move(result));
  session->Open(owner);
  return session;
}
