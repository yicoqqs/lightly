#ifndef RUNNER_CAST_WINDOW_H_
#define RUNNER_CAST_WINDOW_H_

#include <windows.h>

#include <string>

// The renderer session belongs to the Dart engine in this window. Keep the
// native resources tied to that engine, including in multi-window sessions.
class CastWindow {
 public:
  static constexpr UINT kTrayMessage = WM_APP + 84;
  CastWindow() = default;
  CastWindow(const CastWindow&) = delete;
  CastWindow& operator=(const CastWindow&) = delete;
  ~CastWindow() { Reset(); }

  bool active() const { return active_; }
  bool hidden() const { return tray_; }
  bool Update(HWND window, bool active, bool prevent_sleep, bool playing,
              bool playlist, const std::wstring& device, const std::wstring& title);
  void Reset();
  bool Hide();
  bool Show();
  const char* TrayCommand(LPARAM event);
  void OnMessage(UINT message, WPARAM wparam);

 private:
  bool SetSleepRequest(bool required);
  bool UpdateIcon();
  void RemoveIcon();
  HWND window_ = nullptr;
  HANDLE power_request_ = nullptr;
  bool active_ = false;
  bool tray_ = false;
  bool tray_version_4_ = false;
  bool playing_ = false;
  bool playlist_ = false;
  std::wstring tooltip_;
};

#endif  // RUNNER_CAST_WINDOW_H_
