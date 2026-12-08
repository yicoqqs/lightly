#ifndef RUNNER_WINDOW_CURSOR_H_
#define RUNNER_WINDOW_CURSOR_H_

#include <windows.h>

namespace lightly {

inline bool IsWindowOrChild(HWND parent, HWND window) {
  return parent && window && (parent == window || IsChild(parent, window));
}

inline bool CursorOverWindow(HWND window) {
  POINT point{};
  return window && GetCursorPos(&point) &&
         IsWindowOrChild(window, WindowFromPoint(point));
}

inline void ReleaseWindowCapture(HWND window) {
  if (IsWindowOrChild(window, GetCapture())) ReleaseCapture();
}

inline HWND FlutterContentWindow(HWND host) {
  return host ? FindWindowExW(host, nullptr, L"FLUTTERVIEW", nullptr) : nullptr;
}

inline void RestoreFlutterCursor(HWND host) {
  if (CursorOverWindow(FlutterContentWindow(host))) {
    SetCursor(LoadCursorW(nullptr, IDC_ARROW));
  }
}

}  // namespace lightly

#endif  // RUNNER_WINDOW_CURSOR_H_
