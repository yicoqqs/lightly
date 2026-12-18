#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include "video_picture.h"

#include <commctrl.h>
#include <dxgi1_6.h>
#include <wrl/client.h>

#include <algorithm>
#include <utility>

#include "video_picture_resource.h"

namespace {
constexpr wchar_t kPlayerKey[] = L"Software\\ClearDownload\\VideoPlayer";
constexpr wchar_t kPictureKey[] = L"PictureV1";
constexpr const char* kMappings[] = {"auto", "bt.2390", "spline"};
constexpr const char* kAdjustments[] = {"brightness", "contrast", "saturation"};

bool HdrSignal(const std::string& gamma) {
  return gamma == "pq" || gamma == "hlg";
}

// Check the output hosting this player, not the primary screen or the panel's
// advertised capabilities. Never enable Windows HDR on the user's behalf.
bool HdrDesktop(HWND surface) {
  using Microsoft::WRL::ComPtr;
  const auto monitor = MonitorFromWindow(surface, MONITOR_DEFAULTTONEAREST);
  ComPtr<IDXGIFactory1> factory;
  if (FAILED(CreateDXGIFactory1(IID_PPV_ARGS(&factory)))) return false;
  for (UINT i = 0;; ++i) {
    ComPtr<IDXGIAdapter1> adapter;
    if (FAILED(factory->EnumAdapters1(i, &adapter))) break;
    for (UINT j = 0;; ++j) {
      ComPtr<IDXGIOutput> output;
      if (FAILED(adapter->EnumOutputs(j, &output))) break;
      ComPtr<IDXGIOutput6> current;
      DXGI_OUTPUT_DESC1 desc{};
      if (SUCCEEDED(output.As(&current)) && SUCCEEDED(current->GetDesc1(&desc)) &&
          desc.Monitor == monitor) {
        return desc.ColorSpace == DXGI_COLOR_SPACE_RGB_FULL_G2084_NONE_P2020;
      }
    }
  }
  return false;
}

}  // namespace

void VideoPicture::Start(HWND surface, HMODULE module, const std::filesystem::path& shader,
                         Read read, Write write) {
  surface_ = surface;
  module_ = module;
  read_ = std::move(read);
  write_ = std::move(write);
  std::error_code ec;
  if (std::filesystem::is_regular_file(shader, ec)) shader_ = shader.u8string();
  Values saved{};
  DWORD bytes = sizeof(saved);
  if (RegGetValueW(HKEY_CURRENT_USER, kPlayerKey, kPictureKey, RRF_RT_REG_BINARY,
                   nullptr, &saved, &bytes) != ERROR_SUCCESS || bytes != sizeof(saved)) return;
  for (int i = 0; i < kCount; ++i) {
    const int value = saved[i];
    if (value == 0 || (i < kBrightness ? value < 0 || value > 2
                                        : value < -100 || value > 100)) continue;
    if (Set(static_cast<Field>(i), value)) values_[i] = value;
    else apply_error_ = true;
  }
}

bool VideoPicture::SetOutput(int mode) {
  // In source mode mpv can send PQ even to an SDR desktop. Fall back to
  // display-aware automatic output until both the source and screen are HDR.
  if (mode == kNative && (!HdrSignal(read_("video-params/gamma")) || !HdrDesktop(surface_))) {
    mode = kAuto;
  }
  if (mode == output_) return true;
  const auto apply = [&](int target) {
    return write_("target-colorspace-hint-mode", target == kNative ? "source" : "target") &&
           write_("target-prim", target == kSdr ? "bt.709" : "auto") &&
           write_("target-trc", target == kSdr ? "gamma2.2" : "auto");
  };
  if (!apply(mode)) {
    apply(output_);
    return false;
  }
  output_ = mode;
  return true;
}

bool VideoPicture::Set(Field field, int value) {
  switch (field) {
    case kMode:
      return SetOutput(value);
    case kMapping:
      return write_("tone-mapping", kMappings[value]);
    case kTemperature:
      if (value == 0) return write_("glsl-shaders", "");
      if (shader_.empty()) return false;
      return write_("glsl-shader-opts", value == 1 ? "warmth=-1" : "warmth=1") &&
             write_("glsl-shaders", shader_.c_str());
    case kBrightness:
    case kContrast:
    case kSaturation:
      return write_(kAdjustments[field - kBrightness], std::to_string(value).c_str());
    default:
      return false;
  }
}

void VideoPicture::Change(const Values& values) {
  if (values == values_ && !save_error_ && !apply_error_) return;
  apply_error_ = false;
  for (int i = 0; i < kCount; ++i) {
    if (values_[i] == values[i]) continue;
    if (Set(static_cast<Field>(i), values[i])) values_[i] = values[i];
    else apply_error_ = true;
  }
  save_error_ = RegSetKeyValueW(HKEY_CURRENT_USER, kPlayerKey, kPictureKey,
      REG_BINARY, values_.data(), sizeof(values_)) != ERROR_SUCCESS;
  SyncControls();
  UpdateStatus();
}

void VideoPicture::Refresh() {
  if (!dialog_ && values_[kMode] != kNative) return;
  const auto now = GetTickCount64();
  if (now < next_check_) return;
  next_check_ = now + 1000;
  if (values_[kMode] == kNative && !SetOutput(kNative)) apply_error_ = true;
  if (!dialog_) return;
  const auto source = read_("video-params/gamma");
  const auto target = read_("video-target-params/gamma");
  const auto label = [](const std::string& gamma) {
    if (gamma.empty() || gamma == "unknown") return L"检测中";
    if (gamma == "pq") return L"HDR (PQ)";
    if (gamma == "hlg") return L"HDR (HLG)";
    return L"SDR";
  };
  view_.SetSignal(label(source), label(target));
  UpdateStatus();
}

void VideoPicture::UpdateStatus() {
  const bool fallback = values_[kMode] == kNative && output_ != kNative;
  const auto message = apply_error_ ? L"部分设置未生效，请检查播放器组件"
      : save_error_ ? L"已应用，但无法保存到本机"
      : fallback ? L"原生 HDR 不可用，已切换为自动模式"
      : L"调整即时生效，自动保存";
  view_.SetStatus(message, apply_error_ || save_error_ || fallback);
}

void VideoPicture::InitControls() {
  view_.Attach(dialog_);
  for (int i = 0; i < 3; ++i) {
    const HWND slider = GetDlgItem(dialog_, IDC_PICTURE_BRIGHTNESS + i);
    SendMessageW(slider, TBM_SETRANGEMIN, FALSE, -100);
    SendMessageW(slider, TBM_SETRANGEMAX, FALSE, 100);
    SendMessageW(slider, TBM_SETPAGESIZE, 0, 5);
  }
  SyncControls();
  next_check_ = 0;
  Refresh();

  RECT area{}, panel{};
  MONITORINFO screen{sizeof(MONITORINFO)};
  GetWindowRect(surface_, &area);
  GetWindowRect(dialog_, &panel);
  if (GetMonitorInfoW(MonitorFromWindow(surface_, MONITOR_DEFAULTTONEAREST), &screen)) {
    const RECT work = screen.rcWork;
    const LONG width = panel.right - panel.left;
    const LONG height = panel.bottom - panel.top;
    const LONG x = std::max(work.left, std::min(area.right - width - 12, work.right - width));
    const LONG y = std::max(work.top, std::min(area.top + 12, work.bottom - height));
    SetWindowPos(dialog_, nullptr, x, y, 0, 0, SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
  }
}

void VideoPicture::SyncControls() {
  for (int i = 0; i < 3; ++i) {
    const int first = IDC_MODE_AUTO + i * 3;
    CheckRadioButton(dialog_, first, first + 2, first + values_[i]);
    const int value = values_[kBrightness + i];
    const auto slider = GetDlgItem(dialog_, IDC_PICTURE_BRIGHTNESS + i);
    SendMessageW(slider, TBM_SETPOS, FALSE, value);
    InvalidateRect(slider, nullptr, FALSE);
    SetDlgItemInt(dialog_, IDC_PICTURE_BRIGHTNESS_VALUE + i, value, TRUE);
  }
}

INT_PTR CALLBACK VideoPicture::DialogProc(HWND hwnd, UINT msg, WPARAM wp, LPARAM lp) {
  if (msg == WM_INITDIALOG) {
    auto* panel = reinterpret_cast<VideoPicture*>(lp);
    SetWindowLongPtrW(hwnd, DWLP_USER, lp);
    panel->dialog_ = hwnd;
    panel->InitControls();
    return TRUE;
  }
  auto* panel = reinterpret_cast<VideoPicture*>(GetWindowLongPtrW(hwnd, DWLP_USER));
  if (!panel) return FALSE;
  if (msg == WM_NCDESTROY) {
    panel->view_.Detach();
    panel->dialog_ = nullptr;
    SetWindowLongPtrW(hwnd, DWLP_USER, 0);
  } else if (msg == WM_CLOSE || (msg == WM_COMMAND && (LOWORD(wp) == IDOK || LOWORD(wp) == IDCANCEL))) {
    panel->Close();
    return TRUE;
  } else if (msg == WM_COMMAND && LOWORD(wp) == IDC_PICTURE_RESET) {
    panel->Change({});
    return TRUE;
  } else if (msg == WM_COMMAND && HIWORD(wp) == BN_CLICKED &&
             LOWORD(wp) >= IDC_MODE_AUTO && LOWORD(wp) <= IDC_TEMP_WARM) {
    const int index = LOWORD(wp) - IDC_MODE_AUTO;
    auto next = panel->values_;
    next[index / 3] = index % 3;
    panel->Change(next);
    return TRUE;
  } else if (msg == WM_HSCROLL && lp) {
    const auto slider = reinterpret_cast<HWND>(lp);
    const int index = GetDlgCtrlID(slider) - IDC_PICTURE_BRIGHTNESS;
    if (index < 0 || index >= 3) return FALSE;
    auto next = panel->values_;
    next[kBrightness + index] = static_cast<int>(SendMessageW(slider, TBM_GETPOS, 0, 0));
    panel->Change(next);
    return TRUE;
  }
  return FALSE;
}

void VideoPicture::Open() {
  if (!surface_ || !IsWindowVisible(surface_)) return;
  if (!dialog_ && !CreateDialogParamW(module_, MAKEINTRESOURCEW(IDD_VIDEO_PICTURE),
          GetAncestor(surface_, GA_ROOT), DialogProc, reinterpret_cast<LPARAM>(this))) return;
  ShowWindow(dialog_, SW_SHOW);
  SetForegroundWindow(dialog_);
}

void VideoPicture::Close() {
  if (dialog_) DestroyWindow(dialog_);
}

bool VideoPicture::HandleMessage(MSG& message) const {
  if (!dialog_ || (message.hwnd != dialog_ && !IsChild(dialog_, message.hwnd))) return false;
  if (!IsDialogMessageW(dialog_, &message)) {
    TranslateMessage(&message);
    DispatchMessageW(&message);
  }
  return true;
}
