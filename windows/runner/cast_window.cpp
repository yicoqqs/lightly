#include "cast_window.h"

#include <shellapi.h>
#include <utility>

namespace {

NOTIFYICONDATAW IconData(HWND window) {
  NOTIFYICONDATAW data{};
  data.cbSize = sizeof(data);
  data.hWnd = window;
  data.uID = 1;
  return data;
}

enum Action : UINT {
  kOpen = 1, kRemote, kToggle, kPrevious, kNext, kStop, kExit,
};

}  // namespace

bool CastWindow::SetSleepRequest(bool required) {
  if (!required) {
    if (power_request_) {
      PowerClearRequest(power_request_, PowerRequestSystemRequired);
      CloseHandle(power_request_);
      power_request_ = nullptr;
    }
    return true;
  }
  if (power_request_) return true;
  // A per-session request avoids overriding the local player's display
  // policy or another casting window. The monitor is still free to turn off.
  wchar_t reason[] = L"轻正在向电视投屏";
  REASON_CONTEXT context{};
  context.Version = POWER_REQUEST_CONTEXT_VERSION;
  context.Flags = POWER_REQUEST_CONTEXT_SIMPLE_STRING;
  context.Reason.SimpleReasonString = reason;
  const auto request = PowerCreateRequest(&context);
  if (!request || request == INVALID_HANDLE_VALUE) return false;
  if (!PowerSetRequest(request, PowerRequestSystemRequired)) {
    CloseHandle(request);
    return false;
  }
  power_request_ = request;
  return true;
}

bool CastWindow::Update(HWND window, bool active, bool prevent_sleep,
                        bool playing, bool playlist,
                        const std::wstring& device, const std::wstring& title) {
  window_ = window;
  active_ = active;
  if (!active) {
    // If the session ended independently, keep the app reachable.
    if (tray_) Show();
    Reset();
    return true;
  }
  playing_ = playing;
  playlist_ = playlist;
  std::wstring tooltip = playing ? L"轻 · 正在投屏" : L"轻 · 投屏已暂停";
  if (!device.empty()) tooltip += L" · " + device;
  if (!title.empty()) tooltip += L"\n" + title;
  if (tooltip != tooltip_) {
    tooltip_ = std::move(tooltip);
    if (tray_ && !UpdateIcon()) Show();
  }
  return SetSleepRequest(prevent_sleep);
}

void CastWindow::Reset() {
  active_ = false;
  RemoveIcon();
  SetSleepRequest(false);
  window_ = nullptr;
  tooltip_.clear();
}

bool CastWindow::UpdateIcon() {
  auto data = IconData(window_);
  data.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP | NIF_SHOWTIP;
  data.uCallbackMessage = kTrayMessage;
  data.hIcon = reinterpret_cast<HICON>(
      SendMessageW(window_, WM_GETICON, ICON_SMALL, 0));
  if (!data.hIcon) data.hIcon = LoadIconW(nullptr, IDI_APPLICATION);
  wcsncpy_s(data.szTip, tooltip_.c_str(), _TRUNCATE);
  if (tray_ && Shell_NotifyIconW(NIM_MODIFY, &data)) return true;
  if (!Shell_NotifyIconW(NIM_ADD, &data)) return false;
  tray_ = true;
  data.uVersion = NOTIFYICON_VERSION_4;
  tray_version_4_ = Shell_NotifyIconW(NIM_SETVERSION, &data) != FALSE;
  return true;
}

void CastWindow::RemoveIcon() {
  if (!tray_) return;
  tray_ = false;
  auto data = IconData(window_);
  Shell_NotifyIconW(NIM_DELETE, &data);
}

bool CastWindow::Hide() {
  if (!active_ || !IsWindow(window_)) return false;
  if (!UpdateIcon()) {
    if (tray_) Show();
    return false;
  }
  ShowWindow(window_, SW_HIDE);
  if (!IsWindowVisible(window_)) return true;
  RemoveIcon();
  return false;
}

bool CastWindow::Show() {
  if (!IsWindow(window_)) return false;
  ShowWindow(window_, IsIconic(window_) ? SW_RESTORE : SW_SHOW);
  if (!IsWindowVisible(window_)) return false;
  RemoveIcon();
  SetForegroundWindow(window_);
  return true;
}

void CastWindow::OnMessage(UINT message, WPARAM wparam) {
  if (!tray_) return;
  static const UINT created = RegisterWindowMessageW(L"TaskbarCreated");
  if (message == WM_SHOWWINDOW && wparam) {
    // The download manager or a launch with a file can also restore the app.
    RemoveIcon();
  } else if (created && message == created) {
    // Explorer loses all notification icons when it restarts.
    if (!UpdateIcon()) Show();
  }
}

const char* CastWindow::TrayCommand(LPARAM event) {
  if (!tray_ || !active_) return nullptr;
  switch (LOWORD(event)) {
    case NIN_SELECT:
    case NIN_KEYSELECT:
    case WM_LBUTTONDBLCLK:
    case WM_LBUTTONUP:
      return "remote";
    case WM_CONTEXTMENU:
      break;
    case WM_RBUTTONUP:
      // Version 4 also sends WM_CONTEXTMENU for a right click.
      if (tray_version_4_) return nullptr;
      break;
    default:
      return nullptr;
  }
  POINT point{};
  if (!GetCursorPos(&point)) return nullptr;
  const auto menu = CreatePopupMenu();
  if (!menu) return nullptr;
  AppendMenuW(menu, MF_STRING, kRemote, L"投屏遥控");
  SetMenuDefaultItem(menu, kRemote, FALSE);
  AppendMenuW(menu, MF_STRING, kOpen, L"打开轻");
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kToggle, playing_ ? L"暂停" : L"继续播放");
  if (playlist_) {
    AppendMenuW(menu, MF_STRING, kPrevious, L"上一集");
    AppendMenuW(menu, MF_STRING, kNext, L"下一集");
  }
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, kStop, L"停止投屏");
  AppendMenuW(menu, MF_STRING, kExit, L"停止投屏并退出");
  SetForegroundWindow(window_);
  const auto selected = TrackPopupMenuEx(
      menu, TPM_RIGHTBUTTON | TPM_RETURNCMD | TPM_NONOTIFY,
      point.x, point.y, window_, nullptr);
  DestroyMenu(menu);
  if (!tray_ || !active_) return nullptr;
  PostMessageW(window_, WM_NULL, 0, 0);
  switch (selected) {
    case kOpen: return "open";
    case kRemote: return "remote";
    case kToggle: return "toggle";
    case kPrevious: return "previous";
    case kNext: return "next";
    case kStop: return "stop";
    case kExit: return "exit";
    default: return nullptr;
  }
}
