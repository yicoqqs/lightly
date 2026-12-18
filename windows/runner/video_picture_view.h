#pragma once

#include <windows.h>
#include <string>

// Keeps native dialog navigation, radio groups and slider accessibility while
// painting in the same dark palette as the playback controls.
class VideoPictureView {
 public:
  void Attach(HWND dialog);
  void Detach();
  void SetSignal(const wchar_t* source, const wchar_t* output);
  void SetStatus(const wchar_t* message, bool warning);

 private:
  static LRESULT CALLBACK Subclass(HWND, UINT, WPARAM, LPARAM, UINT_PTR, DWORD_PTR);
  void Layout(UINT dpi, HMONITOR monitor);
  void Paint(HWND window, HDC dc);
  void Slide(HWND slider, LPARAM point, bool reset);

  HWND dialog_ = nullptr;
  HWND hovered_ = nullptr;
  HWND dragging_ = nullptr;
  HWND last_slider_ = nullptr;
  ULONGLONG last_press_ = 0;
  POINT pressed_at_{};
  ULONG_PTR graphics_ = 0;
  float scale_ = 1.0f;
  std::wstring source_;
  std::wstring output_;
  std::wstring status_;
  bool warning_ = false;
};
