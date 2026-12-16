#include "browser_passwords.h"
#include "browser_login_fields.h"

#include <windows.h>
#include <windowsx.h>
#include <wincred.h>
#include <dwmapi.h>

#include "resource.h"

#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <functional>
#include <iterator>
#include <memory>
#include <map>
#include <string>
#include <utility>
#include <vector>

#include "include/cef_devtools_message_observer.h"
#include "include/cef_parser.h"
#include "include/cef_image.h"
#include "include/cef_task.h"
#include "utils.h"

namespace {
using flutter::EncodableList;
using flutter::EncodableMap;
using flutter::EncodableValue;

constexpr wchar_t kTargetPrefix[] = L"ClearDownload/BrowserPassword/";

bool LocalDataClearPending() {
  const DWORD size = GetEnvironmentVariableW(L"LOCALAPPDATA", nullptr, 0);
  if (!size || size > 32768) return false;
  std::wstring path(size, L'\0');
  const DWORD length = GetEnvironmentVariableW(L"LOCALAPPDATA", path.data(), size);
  if (!length || length >= size) return false;
  path.resize(length);
  path += L"\\ClearDownload\\sync-config.json";
  const auto file = CreateFileW(path.c_str(), GENERIC_READ,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
      OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) {
    const auto error = GetLastError();
    return error != ERROR_FILE_NOT_FOUND && error != ERROR_PATH_NOT_FOUND;
  }
  char buffer[4096] = {};
  DWORD count = 0;
  const bool read = ReadFile(file, buffer, sizeof(buffer), &count, nullptr) != 0;
  CloseHandle(file);
  if (!read) return true;
  const std::string marker(buffer, count);
  return marker.find("\"disconnected\":true") != std::string::npos &&
         marker.find("\"clearUserData\":true") != std::string::npos;
}

// A non-secret change marker lets all browser windows observe vault writes
// without repeatedly enumerating or decrypting credentials.
void MarkPasswordsChanged(const std::string& id) {
  if (id == "ffffffffffffffffffffffffffffffff") return;
  const DWORD size = GetEnvironmentVariableW(L"LOCALAPPDATA", nullptr, 0);
  if (!size || size > 32768) return;
  std::wstring path(size, L'\0');
  const DWORD length = GetEnvironmentVariableW(L"LOCALAPPDATA", path.data(), size);
  if (!length || length >= size) return;
  path.resize(length);
  path += L"\\ClearDownload";
  CreateDirectoryW(path.c_str(), nullptr);
  path += L"\\passwords-changed";
  const auto file = CreateFileW(path.c_str(), GENERIC_WRITE,
      FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, nullptr,
      CREATE_ALWAYS, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return;
  FILETIME time{};
  GetSystemTimeAsFileTime(&time);
  DWORD written = 0;
  WriteFile(file, &time, sizeof(time), &written, nullptr);
  CloseHandle(file);
}

std::wstring Wide(const std::string& text) {
  if (text.empty() || text.find('\0') != std::string::npos) return {};
  const auto length = static_cast<int>(text.size());
  const int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS,
                                       text.data(), length, nullptr, 0);
  if (!size) return {};
  std::wstring wide(size, L'\0');
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text.data(), length,
                      wide.data(), size);
  return wide;
}

const std::string* Field(const EncodableMap* fields, const char* name) {
  if (!fields) return nullptr;
  const auto field = fields->find(EncodableValue(name));
  return field == fields->end() ? nullptr
                                : std::get_if<std::string>(&field->second);
}

bool IsId(const std::string& id) {
  return id.size() == 32 && std::all_of(id.begin(), id.end(), [](char ch) {
    return (ch >= '0' && ch <= '9') || (ch >= 'a' && ch <= 'f');
  });
}

using LoginMenuEntries = std::vector<std::pair<std::wstring, std::string>>;
enum class FillOutcome { filled, failed, cancelled };
using FillReply = std::function<void(FillOutcome)>;
bool BeginLoginFill(CefRefPtr<CefBrowser> browser, const std::string& id, FillReply reply);
struct SiteIcon {
  std::string origin;
  HICON icon = nullptr;
  ~SiteIcon() { if (icon) DestroyIcon(icon); }
};
std::map<int, std::shared_ptr<SiteIcon>> site_icons;

class LoginMenuStyle {
 public:
  LoginMenuStyle(HWND owner, const LoginMenuEntries& accounts)
      : entries(accounts), dpi(GetDpiForWindow(owner)) {
    HIGHCONTRASTW contrast{};
    contrast.cbSize = sizeof(contrast);
    high_contrast = SystemParametersInfoW(SPI_GETHIGHCONTRAST,
        sizeof(contrast), &contrast, 0) && (contrast.dwFlags & HCF_HIGHCONTRASTON);
    NONCLIENTMETRICSW metrics{};
    metrics.cbSize = sizeof(metrics);
    if (SystemParametersInfoForDpi(SPI_GETNONCLIENTMETRICS, sizeof(metrics),
                                   &metrics, 0, dpi)) {
      metrics.lfMenuFont.lfHeight = -Scale(14);
      metrics.lfMenuFont.lfWeight = FW_MEDIUM;
      metrics.lfMenuFont.lfQuality = CLEARTYPE_QUALITY;
      font = CreateFontIndirectW(&metrics.lfMenuFont);
      metrics.lfMenuFont.lfHeight = -Scale(12);
      metrics.lfMenuFont.lfWeight = FW_NORMAL;
      secondary = CreateFontIndirectW(&metrics.lfMenuFont);
    }
  }

  ~LoginMenuStyle() {
    if (font) DeleteObject(font);
    if (secondary) DeleteObject(secondary);
  }

  int Scale(int value) const { return MulDiv(value, dpi, 96); }

  const LoginMenuEntries& entries;
  const UINT dpi;
  HFONT font = nullptr;
  HFONT secondary = nullptr;
  bool high_contrast = false;
  std::shared_ptr<SiteIcon> site_icon;
};

void DrawLoginSuggestion(const LoginMenuStyle& style, HDC dc, const RECT& row,
                         size_t index, bool selected) {
  const int previous_dc = SaveDC(dc);
  const auto brush = static_cast<HBRUSH>(GetStockObject(DC_BRUSH));
  const auto no_pen = GetStockObject(NULL_PEN);
  const auto color = [&](int system_color, COLORREF normal) {
    return style.high_contrast ? GetSysColor(system_color) : normal;
  };
  SetDCBrushColor(dc, color(COLOR_MENU, RGB(255, 255, 255)));
  FillRect(dc, &row, brush);
  SetBkMode(dc, TRANSPARENT);
  SelectObject(dc, brush);
  SelectObject(dc, no_pen);
  if (selected) {
    SetDCBrushColor(dc, color(COLOR_HIGHLIGHT, RGB(230, 219, 249)));
    const int radius = style.Scale(24);
    RoundRect(dc, row.left + style.Scale(6), row.top + style.Scale(3),
              row.right - style.Scale(6), row.bottom - style.Scale(3),
              radius, radius);
  }

  const LONG middle = (row.top + row.bottom) / 2;
  constexpr UINT text_flags =
      DT_LEFT | DT_SINGLELINE | DT_VCENTER | DT_END_ELLIPSIS | DT_NOPREFIX;
  RECT label{row.left + style.Scale(54), row.top + style.Scale(9),
             row.right - style.Scale(17), middle + style.Scale(1)};
  if (style.font) SelectObject(dc, style.font);
  SetTextColor(dc, color(selected ? COLOR_HIGHLIGHTTEXT : COLOR_MENUTEXT,
                         RGB(40, 34, 47)));
  const bool error = style.entries.empty();
  DrawTextW(dc, error ? L"\u672a\u80fd\u586b\u5165\u5bc6\u7801" :
            style.entries[index].first.c_str(), -1, &label, text_flags);
  label.top = middle;
  label.bottom = row.bottom - style.Scale(8);
  if (style.secondary) SelectObject(dc, style.secondary);
  SetTextColor(dc, color(selected ? COLOR_HIGHLIGHTTEXT : COLOR_MENUTEXT,
                         RGB(125, 112, 140)));
  DrawTextW(dc, error ? L"\u8bf7\u91cd\u65b0\u9009\u62e9\u8d26\u53f7\u6216\u624b\u52a8\u8f93\u5165" :
            L"\u5339\u914d\u6b64\u7f51\u7ad9", -1, &label, text_flags);

  const int x = row.left + style.Scale(29);
  const int y = middle;

  if (style.site_icon && style.site_icon->icon) {
    const int icon_size = style.Scale(22);
    DrawIconEx(dc, x - icon_size / 2, y - icon_size / 2,
               style.site_icon->icon, icon_size, icon_size, 0, nullptr, DI_NORMAL);
    if (previous_dc) RestoreDC(dc, previous_dc);
    return;
  }
  const auto app_icon = static_cast<HICON>(LoadImageW(
      GetModuleHandleW(L"lightly.dll"), MAKEINTRESOURCEW(IDI_APP_ICON),
      IMAGE_ICON, style.Scale(22), style.Scale(22), LR_SHARED));
  if (app_icon) {
    DrawIconEx(dc, x - style.Scale(11), y - style.Scale(11), app_icon,
               style.Scale(22), style.Scale(22), 0, nullptr, DI_NORMAL);
  }
  if (previous_dc) RestoreDC(dc, previous_dc);
}

struct LoginSuggestions {
  LoginSuggestions(CefRefPtr<CefBrowser> source, std::string site, HWND view_window,
                   HWND owner_window, LoginMenuEntries accounts)
      : browser(std::move(source)), origin(std::move(site)), view(view_window),
        owner(owner_window), entries(std::move(accounts)), style(owner, entries) {
    GetWindowRect(view, &view_bounds);
  }

  CefRefPtr<CefBrowser> browser;
  std::string origin;
  HWND view;
  HWND owner;
  LoginMenuEntries entries;
  LoginMenuStyle style;
  RECT view_bounds{};
  int first = 0;
  int hovered = -1;
  int visible_rows = 0;
  std::shared_ptr<int> pending;
  ULONGLONG error_until = 0;
  bool window_owns_state = false;
};

HWND login_suggestions_window = nullptr;
constexpr wchar_t kLoginSuggestionsClass[] = L"ClearDownload.LoginSuggestions";

bool LoginSuggestionsAreCurrent(const LoginSuggestions& state) {
  RECT current{};
  return state.browser->IsValid() && !state.browser->IsLoading() &&
      IsWindowVisible(state.view) && GetForegroundWindow() == state.owner &&
      GetWindowRect(state.view, &current) && EqualRect(&state.view_bounds, &current);
}

// A new request or navigation destroys the popup and invalidates its reply.
void ChooseLogin(HWND window, LoginSuggestions& state, std::string id) {
  state.pending = std::make_shared<int>(0);
  auto complete = [window, alive = std::weak_ptr<int>(state.pending)](FillOutcome outcome) {
    if (alive.expired()) return;
    auto* popup = reinterpret_cast<LoginSuggestions*>(
        GetWindowLongPtrW(window, GWLP_USERDATA));
    if (!popup) return;
    if (outcome != FillOutcome::failed || !LoginSuggestionsAreCurrent(*popup)) {
      DestroyWindow(window);
      return;
    }
    popup->pending.reset();
    popup->entries.clear();
    popup->visible_rows = 1;
    popup->first = 0;
    popup->hovered = -1;
    popup->error_until = GetTickCount64() + 3000;
    RECT bounds{};
    GetWindowRect(window, &bounds);
    SetWindowPos(window, HWND_TOP, 0, 0, bounds.right - bounds.left, popup->style.Scale(58),
                 SWP_NOMOVE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
    InvalidateRect(window, nullptr, FALSE);
  };
  const auto browser = state.browser;
  ShowWindow(window, SW_HIDE);
  if (!BeginLoginFill(browser, id, complete)) complete(FillOutcome::failed);
}

LRESULT CALLBACK LoginSuggestionsProc(HWND window, UINT message, WPARAM wparam,
                                      LPARAM lparam) {
  if (message == WM_NCCREATE) {
    const auto create = reinterpret_cast<const CREATESTRUCTW*>(lparam);
    SetWindowLongPtrW(window, GWLP_USERDATA,
                     reinterpret_cast<LONG_PTR>(create->lpCreateParams));
    return TRUE;
  }
  auto* state = reinterpret_cast<LoginSuggestions*>(
      GetWindowLongPtrW(window, GWLP_USERDATA));
  if (!state) return DefWindowProcW(window, message, wparam, lparam);
  if (state->error_until && message == WM_NCHITTEST) return HTTRANSPARENT;
  const auto row_at = [&] {
    const int y = GET_Y_LPARAM(lparam);
    const int row = y / state->style.Scale(58);
    return y >= 0 && row < state->visible_rows ? state->first + row : -1;
  };
  switch (message) {
    case WM_MOUSEACTIVATE:
      return MA_NOACTIVATE;
    case WM_PAINT: {
      PAINTSTRUCT paint{};
      const HDC dc = BeginPaint(window, &paint);
      RECT client{};
      GetClientRect(window, &client);
      const int height = state->style.Scale(58);
      for (int row = 0; row < state->visible_rows; ++row) {
        const int index = state->first + row;
        const RECT rect{0, row * height, client.right, (row + 1) * height};
        DrawLoginSuggestion(state->style, dc, rect, index, state->hovered == index);
      }
      EndPaint(window, &paint);
      return 0;
    }
    case WM_MOUSEMOVE: {
      TRACKMOUSEEVENT tracking{sizeof(tracking), TME_LEAVE, window, 0};
      TrackMouseEvent(&tracking);
      const int row = row_at();
      if (state->hovered != row) {
        state->hovered = row;
        InvalidateRect(window, nullptr, FALSE);
      }
      return 0;
    }
    case WM_MOUSELEAVE:
      state->hovered = -1;
      InvalidateRect(window, nullptr, FALSE);
      return 0;
    case WM_MOUSEWHEEL: {
      if (state->pending || state->error_until) return 0;
      const int direction = GET_WHEEL_DELTA_WPARAM(wparam) > 0 ? -1 : 1;
      state->first = std::clamp(state->first + direction, 0,
          static_cast<int>(state->entries.size()) - state->visible_rows);
      state->hovered = -1;
      InvalidateRect(window, nullptr, FALSE);
      return 0;
    }
    case WM_LBUTTONUP: {
      if (state->pending || state->error_until) return 0;
      const int row = row_at();
      if (row >= 0 && LoginSuggestionsAreCurrent(*state)) {
        ChooseLogin(window, *state, state->entries[row].second);
      } else {
        DestroyWindow(window);
      }
      return 0;
    }
    case WM_TIMER:
      if (!LoginSuggestionsAreCurrent(*state) ||
          (state->error_until && GetTickCount64() >= state->error_until)) {
        DestroyWindow(window);
      }
      return 0;
    case WM_NCDESTROY:
      if (login_suggestions_window == window) login_suggestions_window = nullptr;
      SetWindowLongPtrW(window, GWLP_USERDATA, 0);
      if (state->window_owns_state) delete state;
      break;
  }
  return DefWindowProcW(window, message, wparam, lparam);
}

using Credential = std::unique_ptr<CREDENTIALW, decltype(&CredFree)>;

Credential ReadLogin(const std::string& id) {
  PCREDENTIALW credential = nullptr;
  const auto target = std::wstring(kTargetPrefix) + Wide(id);
  CredReadW(target.c_str(), CRED_TYPE_GENERIC, 0, &credential);
  return Credential(credential, CredFree);
}

std::string Origin(const CefString& url) {
  CefURLParts parts;
  if (!CefParseURL(url, parts)) return {};
  const CefString scheme(&parts.scheme);
  if ((scheme != "http" && scheme != "https") ||
      CefString(&parts.host).empty()) return {};
  auto origin = CefString(&parts.origin).ToString();
  if (!origin.empty() && origin.back() == '/') origin.pop_back();
  return origin;
}

// Run only in the top document of the saved origin. Reject ambiguous forms,
// password-change fields and forms posting to another origin.
const std::string kFillLoginScript = std::string(R"JS((async login => {
  if (window !== window.top || window.location.origin !== login.origin) return false;
)JS") + kFindLoginUsername + R"JS(
  const usable = field => field.isConnected && !field.matches(':disabled') &&
    !field.readOnly && field.getClientRects().length > 0 &&
    getComputedStyle(field).visibility === 'visible';
  const passwords = Array.from(document.querySelectorAll('input[type=password]')).filter(usable);
  const active = document.activeElement;
  const focused = passwords.filter(field =>
    field === active || (field.form && field.form === active?.form));
  const candidates = focused.length ? focused : passwords;
  if (candidates.length !== 1) return false;
  const original = candidates[0];
  const form = original.form;
  const page = document.URL;
  const started = performance.now();
  let cancelled = false;
  const stop = () => { cancelled = true; };
  const userAction = event => { if (event.isTrusted) stop(); };
  const stillHere = () => !cancelled && !document.hidden &&
    performance.now() - started < 1000 && document.URL === page &&
    window.location.origin === login.origin && (!form || (form.isConnected &&
      new URL(form.getAttribute('action') || page, document.baseURI).origin === login.origin));

  // A framework may replace an input in response to the previous input event.
  // Never move a selection to another form, or guess among multiple fields.
  const resolve = () => {
    if (!stillHere()) return null;
    const fields = form ? form.elements : document.querySelectorAll('input[type=password]');
    const matches = Array.from(fields).filter(field =>
      field instanceof HTMLInputElement && field.type === 'password' &&
      field.form === form && usable(field));
    if (matches.length !== 1) return null;
    const password = matches[0];
    if ((!form && password !== original) ||
        password.autocomplete.includes('new-password')) return null;
    const username = login.username && findLoginUsername(password, document, usable, false);
    if (login.username && !username) return null;
    return {username, password};
  };
  const {get, set} = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value');
  const write = (field, value) => {
    set.call(field, value);
    field.dispatchEvent(new Event('input', {bubbles: true}));
    if (field.isConnected && stillHere()) {
      field.dispatchEvent(new Event('change', {bubbles: true}));
    }
  };
  const events = ['beforeinput', 'input', 'keydown', 'pointerdown', 'submit', 'reset'];
  for (const type of events) document.addEventListener(type, userAction, true);
  window.addEventListener('blur', stop);
  window.addEventListener('pagehide', stop, true);
  document.addEventListener('visibilitychange', stop, true);
  try {
    let pair = resolve();
    if (!pair || pair.password !== original) return false;
    // Only the explicit choice may replace an existing value. During the
    // settling period repair empty fields only, never a new user edit.
    const delays = [50, 120, 160];
    for (let attempt = 0; attempt < delays.length; attempt++) {
      if (!stillHere()) return cancelled ? null : false;
      if (pair?.username && get.call(pair.username) !== login.username) {
        if (attempt && get.call(pair.username)) return false;
        write(pair.username, login.username);
        pair = resolve();
      }
      if (pair && (!pair.username || get.call(pair.username) === login.username) &&
          get.call(pair.password) !== login.password) {
        if (attempt && get.call(pair.password)) return false;
        write(pair.password, login.password);
      }
      await new Promise(done => setTimeout(done, delays[attempt]));
      pair = resolve();
    }
    if (cancelled) return null;
    return !!pair && (!pair.username || get.call(pair.username) === login.username) &&
      get.call(pair.password) === login.password;
  } finally {
    for (const type of events) document.removeEventListener(type, userAction, true);
    window.removeEventListener('blur', stop);
    window.removeEventListener('pagehide', stop, true);
    document.removeEventListener('visibilitychange', stop, true);
  }
}))JS";

class FillLoginResult final : public CefDevToolsMessageObserver {
 public:
  explicit FillLoginResult(FillReply reply) : reply_(std::move(reply)) {}

  void Start(CefRefPtr<CefBrowserHost> host, CefRefPtr<CefDictionaryValue> parameters) {
    registration_ = host->AddDevToolsMessageObserver(this);
    if (registration_) {
      message_ = host->ExecuteDevToolsMethod(0, "Runtime.evaluate", parameters);
    }
    if (!message_ || !CefPostDelayedTask(TID_UI, new Timeout(this), 4000)) {
      Finish(FillOutcome::failed);
    }
  }

  void OnDevToolsMethodResult(CefRefPtr<CefBrowser>, int message, bool success,
                              const void* data, size_t size) override {
    if (!reply_ || !message_ || message != message_) return;
    const auto parsed = success && data ? CefParseJSON(
        std::string(static_cast<const char*>(data), size), JSON_PARSER_RFC) : nullptr;
    const auto response = parsed ? parsed->GetDictionary() : nullptr;
    const auto value = response ? response->GetDictionary("result") : nullptr;
    if (value && value->HasKey("value") && value->GetType("value") == VTYPE_NULL) {
      Finish(FillOutcome::cancelled);
    } else {
      Finish(value && value->GetBool("value") ? FillOutcome::filled : FillOutcome::failed);
    }
  }

 private:
  class Timeout final : public CefTask {
   public:
    explicit Timeout(CefRefPtr<FillLoginResult> operation)
        : operation_(std::move(operation)) {}
    void Execute() override { operation_->Finish(FillOutcome::failed); }

   private:
    const CefRefPtr<FillLoginResult> operation_;
    IMPLEMENT_REFCOUNTING(Timeout);
  };

  void Finish(FillOutcome outcome) {
    auto reply = std::exchange(reply_, nullptr);
    registration_ = nullptr;
    if (reply) reply(outcome);
  }

  FillReply reply_;
  CefRefPtr<CefRegistration> registration_;
  int message_ = 0;
  IMPLEMENT_REFCOUNTING(FillLoginResult);
};

void ListPasswords(flutter::MethodResult<EncodableValue>& result) {
  DWORD count = 0;
  PCREDENTIALW* credentials = nullptr;
  const auto filter = std::wstring(kTargetPrefix) + L"*";
  if (!CredEnumerateW(filter.c_str(), 0, &count, &credentials)) {
    if (GetLastError() == ERROR_NOT_FOUND) {
      result.Success(EncodableValue(EncodableList{}));
    } else {
      result.Error("credential_list_failed");
    }
    return;
  }
  const std::unique_ptr<void, decltype(&CredFree)> allocation(credentials, CredFree);
  EncodableList entries;
  for (DWORD index = 0; index < count; ++index) {
    const auto& credential = *credentials[index];
    if (credential.Type != CRED_TYPE_GENERIC || !credential.TargetName ||
        !credential.Comment) continue;
    const std::wstring target(credential.TargetName);
    if (!target.starts_with(kTargetPrefix)) continue;
    const auto id = Utf8FromUtf16(target.c_str() + std::size(kTargetPrefix) - 1);
    if (!IsId(id) || id == "ffffffffffffffffffffffffffffffff") continue;
    entries.emplace_back(EncodableMap{
        {EncodableValue("id"), EncodableValue(id)},
        {EncodableValue("site"), EncodableValue(Utf8FromUtf16(credential.Comment))},
        {EncodableValue("username"), EncodableValue(
            credential.UserName ? Utf8FromUtf16(credential.UserName) : std::string())},
    });
  }
  result.Success(EncodableValue(std::move(entries)));
}
}  // namespace

void CacheBrowserLoginIcon(CefRefPtr<CefBrowser> browser, const CefString& page,
                           const CefString& png) {
  const auto origin = Origin(page);
  if (origin.empty()) return;
  const auto bytes = CefBase64Decode(png);
  if (!bytes || bytes->GetSize() > 65536) return;
  std::vector<unsigned char> encoded(bytes->GetSize());
  bytes->GetData(encoded.data(), encoded.size(), 0);
  const auto image = CefImage::CreateImage();
  if (!image->AddPNG(1.0f, encoded.data(), encoded.size())) return;
  int width = 0, height = 0;
  const auto bitmap = image->GetAsBitmap(1.0f, CEF_COLOR_TYPE_BGRA_8888,
                                        CEF_ALPHA_TYPE_PREMULTIPLIED, width, height);
  if (!bitmap || width <= 0 || height <= 0 || width > 128 || height > 128) return;
  BITMAPINFO info{};
  info.bmiHeader.biSize = sizeof(BITMAPINFOHEADER);
  info.bmiHeader.biWidth = width;
  info.bmiHeader.biHeight = -height;
  info.bmiHeader.biPlanes = 1;
  info.bmiHeader.biBitCount = 32;
  info.bmiHeader.biCompression = BI_RGB;
  void* pixels = nullptr;
  const auto color = CreateDIBSection(nullptr, &info, DIB_RGB_COLORS, &pixels, nullptr, 0);
  const auto mask = CreateBitmap(width, height, 1, 1, nullptr);
  if (color && mask && pixels &&
      bitmap->GetSize() == static_cast<size_t>(width * height * 4)) {
    bitmap->GetData(pixels, bitmap->GetSize(), 0);
    ICONINFO icon_info{};
    icon_info.fIcon = TRUE;
    icon_info.hbmColor = color;
    icon_info.hbmMask = mask;
    auto cached = std::make_shared<SiteIcon>();
    cached->origin = origin;
    cached->icon = CreateIconIndirect(&icon_info);
    if (cached->icon) {
      if (site_icons.size() >= 64) site_icons.erase(site_icons.begin());
      site_icons[browser->GetIdentifier()] = std::move(cached);
    }
  }
  if (color) DeleteObject(color);
  if (mask) DeleteObject(mask);
}

namespace {
bool BeginLoginFill(CefRefPtr<CefBrowser> browser, const std::string& id, FillReply reply) {
  if (!IsId(id) || !browser || !browser->IsValid() || browser->IsLoading()) return false;
  const auto frame = browser->GetMainFrame();
  const auto origin = frame ? Origin(frame->GetURL()) : std::string();
  auto credential = ReadLogin(id);
  if (origin.empty() || !credential || !credential->Comment ||
      Origin(credential->Comment) != origin || !credential->CredentialBlobSize ||
      !credential->CredentialBlob) {
    return false;
  }
  auto fields = CefDictionaryValue::Create();
  fields->SetString("origin", origin);
  fields->SetString("username", credential->UserName ?
      Utf8FromUtf16(credential->UserName) : std::string());
  fields->SetString("password", std::string(
      reinterpret_cast<const char*>(credential->CredentialBlob),
      credential->CredentialBlobSize));
  auto value = CefValue::Create();
  value->SetDictionary(fields);
  auto parameters = CefDictionaryValue::Create();
  parameters->SetString("expression", std::string(kFillLoginScript) +
      "(" + CefWriteJSON(value, JSON_WRITER_DEFAULT).ToString() + ")");
  parameters->SetBool("returnByValue", true);
  parameters->SetBool("awaitPromise", true);
  parameters->SetBool("silent", true);
  CefRefPtr<FillLoginResult> operation = new FillLoginResult(std::move(reply));
  operation->Start(browser->GetHost(), parameters);
  return true;
}
}  // namespace

void FillBrowserPassword(
    CefRefPtr<CefBrowser> browser, const std::string& id,
    std::weak_ptr<int> window_lifetime,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
  if (!result) return;
  std::shared_ptr<flutter::MethodResult<EncodableValue>> reply = std::move(result);
  if (!BeginLoginFill(browser, id, [window_lifetime, reply](FillOutcome outcome) {
        if (!window_lifetime.expired()) {
          reply->Success(EncodableValue(outcome == FillOutcome::filled));
        }
      })) {
    reply->Error("invalid_login_target");
  }
}

void HideBrowserLoginSuggestions(CefRefPtr<CefBrowser> browser, bool keep_pending) {
  if (!login_suggestions_window || !browser) return;
  const auto* state = reinterpret_cast<const LoginSuggestions*>(
      GetWindowLongPtrW(login_suggestions_window, GWLP_USERDATA));
  if (state && state->browser->IsSame(browser) && !(keep_pending && state->pending)) {
    DestroyWindow(login_suggestions_window);
  }
}

void ShowBrowserLoginSuggestions(CefRefPtr<CefBrowser> browser,
                                 const std::string& origin, int x, int y,
                                 const std::wstring& query) {
  if (!browser->IsValid() || browser->IsLoading() || origin.empty()) return;
  const auto frame = browser->GetMainFrame();
  if (!frame || Origin(frame->GetURL()) != origin) return;
  const HWND view = browser->GetHost()->GetWindowHandle();
  const HWND owner = GetAncestor(view, GA_ROOT);
  RECT bounds{};
  if (!owner || GetForegroundWindow() != owner || !IsWindowVisible(view) ||
      !GetClientRect(view, &bounds)) return;
  POINT anchor{ x, y };
  if (x < 0 || y < 0 || x > bounds.right || y > bounds.bottom ||
      !ClientToScreen(view, &anchor)) return;

  DWORD count = 0;
  PCREDENTIALW* credentials = nullptr;
  const auto filter = std::wstring(kTargetPrefix) + L"*";
  if (!CredEnumerateW(filter.c_str(), 0, &count, &credentials)) {
    HideBrowserLoginSuggestions(browser);
    return;
  }
  LoginMenuEntries entries;
  {
    const std::unique_ptr<void, decltype(&CredFree)> allocation(credentials, CredFree);
    for (DWORD index = 0; index < count; ++index) {
      const auto& credential = *credentials[index];
      if (credential.Type != CRED_TYPE_GENERIC || !credential.TargetName ||
          !credential.Comment || Origin(credential.Comment) != origin) continue;
      const std::wstring target(credential.TargetName);
      if (!target.starts_with(kTargetPrefix)) continue;
      auto id = Utf8FromUtf16(target.c_str() + std::size(kTargetPrefix) - 1);
      if (!IsId(id) || id == "ffffffffffffffffffffffffffffffff") continue;
      std::wstring label = credential.UserName ? credential.UserName : L"";
      if (!query.empty()) {
        if (query.size() > label.size()) continue;
        const int length = static_cast<int>(query.size());
        bool matches = false;
        for (size_t offset = 0; offset <= label.size() - query.size(); ++offset) {
          if (CompareStringOrdinal(label.data() + offset, length,
                                   query.data(), length, TRUE) == CSTR_EQUAL) {
            matches = true;
            break;
          }
        }
        if (!matches) continue;
      }
      for (auto& ch : label) {
        if (ch == L'&') ch = L'\uff06';
        if (ch < L' ') ch = L' ';
      }
      entries.emplace_back(label.empty() ? L"\u5df2\u4fdd\u5b58\u7684\u5bc6\u7801" : label.substr(0, 96),
                           std::move(id));
    }
  }
  if (entries.empty()) {
    HideBrowserLoginSuggestions(browser);
    return;
  }
  std::sort(entries.begin(), entries.end());
  const auto existing = login_suggestions_window;
  auto* state = existing ? reinterpret_cast<LoginSuggestions*>(
      GetWindowLongPtrW(existing, GWLP_USERDATA)) : nullptr;
  if (state && (state->pending || state->error_until ||
                !state->browser->IsSame(browser) || state->origin != origin ||
                !LoginSuggestionsAreCurrent(*state))) {
    DestroyWindow(existing);
    state = nullptr;
  }
  std::unique_ptr<LoginSuggestions> new_state;
  if (state) {
    state->entries = std::move(entries);
    state->first = 0;
    state->hovered = -1;
  } else {
    new_state = std::make_unique<LoginSuggestions>(browser, origin, view, owner,
                                                   std::move(entries));
    state = new_state.get();
    const auto cached_icon = site_icons.find(browser->GetIdentifier());
    if (cached_icon != site_icons.end() && cached_icon->second->origin == origin) {
      state->style.site_icon = cached_icon->second;
    }
  }

  MONITORINFO monitor{};
  monitor.cbSize = sizeof(monitor);
  if (!GetMonitorInfoW(MonitorFromPoint(anchor, MONITOR_DEFAULTTONEAREST), &monitor)) return;
  RECT area{};
  if (!IntersectRect(&area, &monitor.rcWork, &state->view_bounds)) return;
  const LONG row_height = state->style.Scale(58);
  const LONG below = std::max(0L, area.bottom - anchor.y);
  const LONG above = std::max(0L, anchor.y - area.top);
  const int desired = static_cast<int>(std::min<size_t>(state->entries.size(), 6));
  const bool open_below = below >= desired * row_height || below >= above;
  const LONG room = open_below ? below : above;
  state->visible_rows = std::min(desired, static_cast<int>(room / row_height));
  if (state->visible_rows == 0) {
    if (!new_state) DestroyWindow(existing);
    return;
  }
  const LONG height = state->visible_rows * row_height;
  const LONG width = std::min(static_cast<LONG>(state->style.Scale(264)),
                              area.right - area.left);
  const LONG left = std::clamp(anchor.x, area.left, area.right - width);
  const LONG top = open_below ? anchor.y : anchor.y - height;
  if (!new_state) {
    SetWindowPos(existing, HWND_TOP, left, top, width, height, SWP_NOACTIVATE);
    InvalidateRect(existing, nullptr, FALSE);
    return;
  }
  const auto module = GetModuleHandleW(L"lightly.dll");
  WNDCLASSW cls{};
  cls.hInstance = module;
  cls.lpfnWndProc = LoginSuggestionsProc;
  cls.lpszClassName = kLoginSuggestionsClass;
  cls.hCursor = LoadCursorW(nullptr, IDC_HAND);
  if (!RegisterClassW(&cls) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return;
  const auto window = CreateWindowExW(
      WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW, kLoginSuggestionsClass,
      L"Saved sign-in suggestions", WS_POPUP, left, top, width, height,
      owner, nullptr, module, state);
  if (!window) return;
  state->window_owns_state = true;
  new_state.release();
  login_suggestions_window = window;
  constexpr DWORD kCornerPreference = 33;
  constexpr int kRound = 2;
  DwmSetWindowAttribute(window, kCornerPreference, &kRound, sizeof(kRound));
  SetTimer(window, 1, 100, nullptr);
  SetWindowPos(window, HWND_TOP, 0, 0, 0, 0,
               SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_SHOWWINDOW);
}

void RegisterBrowserPasswords(flutter::BinaryMessenger* messenger) {
  flutter::MethodChannel<EncodableValue> channel(
      messenger, "clear_download/browser_passwords",
      &flutter::StandardMethodCodec::GetInstance());
  channel.SetMethodCallHandler([](const auto& call, auto result) {
    const auto& method = call.method_name();
    if (method == "list") {
      ListPasswords(*result);
      return;
    }
    if (method != "save" && method != "read" && method != "delete") {
      result->NotImplemented();
      return;
    }
    const auto* args = call.arguments()
                           ? std::get_if<EncodableMap>(call.arguments())
                           : nullptr;
    const auto* id = Field(args, "id");
    if (!id || !IsId(*id)) {
      result->Error("invalid_credential");
      return;
    }
    auto target = std::wstring(kTargetPrefix) + Wide(*id);
    if (method == "save") {
      const auto cleanup = CreateMutexW(nullptr, FALSE, L"Local\\ClearDownload_CredentialCleanup");
      if (!cleanup || GetLastError() == ERROR_ALREADY_EXISTS) {
        if (cleanup) CloseHandle(cleanup);
        result->Error("credentials_busy");
        return;
      }
      // Keep the atomic gate through CredWrite so a background clear cannot
      // enumerate just before an already-started save writes a new credential.
      const std::unique_ptr<void, decltype(&::CloseHandle)> mutation_guard(cleanup, &::CloseHandle);
      if (LocalDataClearPending()) {
        result->Error("credentials_busy");
        return;
      }
      const auto* site = Field(args, "site");
      const auto* username = Field(args, "username");
      const auto* password = Field(args, "password");
      auto wide_site = site ? Wide(*site) : std::wstring();
      auto wide_username = username ? Wide(*username) : std::wstring();
      if (wide_site.empty() || wide_site.size() > CRED_MAX_STRING_LENGTH ||
          !username || (!username->empty() && wide_username.empty()) ||
          wide_username.size() > CRED_MAX_USERNAME_LENGTH ||
          !password || password->empty() || password->size() > CRED_MAX_CREDENTIAL_BLOB_SIZE) {
        result->Error("invalid_credential");
        return;
      }
      CREDENTIALW credential{};
      credential.Type = CRED_TYPE_GENERIC;
      credential.TargetName = target.data();
      credential.Comment = wide_site.data();
      credential.UserName = wide_username.data();
      credential.CredentialBlobSize = static_cast<DWORD>(password->size());
      credential.CredentialBlob = reinterpret_cast<LPBYTE>(
          const_cast<char*>(password->data()));
      credential.Persist = CRED_PERSIST_LOCAL_MACHINE;
      if (CredWriteW(&credential, 0)) {
        MarkPasswordsChanged(*id);
        result->Success();
      }
      else result->Error("credential_save_failed");
    } else if (method == "delete") {
      if (CredDeleteW(target.c_str(), CRED_TYPE_GENERIC, 0) ||
          GetLastError() == ERROR_NOT_FOUND) {
        MarkPasswordsChanged(*id);
        result->Success();
      } else {
        result->Error("credential_delete_failed");
      }
    } else {
      const auto credential = ReadLogin(*id);
      if (!credential) {
        result->Error("credential_read_failed");
        return;
      }
      const auto* secret = reinterpret_cast<const char*>(credential->CredentialBlob);
      result->Success(EncodableValue(secret
          ? std::string(secret, credential->CredentialBlobSize)
          : std::string()));
    }
  });
}
