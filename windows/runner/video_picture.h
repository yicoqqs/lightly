#pragma once

#include <windows.h>
#include <array>
#include <filesystem>
#include <functional>
#include <string>

#include "video_picture_view.h"

// Lives on the player thread. The dialog is modeless so playback and the
// player's event pump continue while the user previews adjustments.
class VideoPicture {
 public:
  using Read = std::function<std::string(const char*)>;
  using Write = std::function<bool(const char*, const char*)>;

  void Start(HWND surface, HMODULE module, const std::filesystem::path& shader,
             Read read, Write write);
  void Open();
  void Close();
  bool HandleMessage(MSG& message) const;
  void Refresh();

 private:
  enum Field { kMode, kMapping, kTemperature, kBrightness, kContrast, kSaturation, kCount };
  enum Mode { kAuto, kSdr, kNative };
  using Values = std::array<int, kCount>;
  static INT_PTR CALLBACK DialogProc(HWND, UINT, WPARAM, LPARAM);
  void InitControls();
  void SyncControls();
  void Change(const Values& values);
  bool Set(Field field, int value);
  bool SetOutput(int mode);
  void UpdateStatus();

  HWND surface_ = nullptr;
  VideoPictureView view_;
  HWND dialog_ = nullptr;
  HMODULE module_ = nullptr;
  std::string shader_;
  Read read_;
  Write write_;
  Values values_{};
  int output_ = kAuto;
  ULONGLONG next_check_ = 0;
  bool apply_error_ = false;
  bool save_error_ = false;
};
