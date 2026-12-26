#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <windowsx.h>
#include <commctrl.h>
#include <dwmapi.h>

#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <memory>
#include <mutex>
#include <optional>
#include <unordered_map>
#include <utility>
#include <vector>
#include <string>
#include <thread>

#include "video_picture.h"
#include "window_cursor.h"

namespace {
struct MpvNode;
struct MpvNodeList {
  int count;
  MpvNode* values;
  char** keys;
};

struct MpvNode {
  union {
    char* string;
    int flag;
    int64_t integer;
    double number;
    MpvNodeList* list;
  } value;
  int format;
};

constexpr int kString = 1;
constexpr int kInt64 = 4;
constexpr int kNode = 6;
constexpr int kNodeArray = 7;
constexpr int kNodeMap = 8;

const MpvNode* TrackField(const MpvNode& map, const char* key, int format) {
  if (map.format != kNodeMap || !map.value.list) return nullptr;
  const auto& entries = *map.value.list;
  for (int i = 0; i < entries.count; ++i) {
    if (entries.values[i].format == format && std::strcmp(entries.keys[i], key) == 0) {
      return &entries.values[i];
    }
  }
  return nullptr;
}

std::string TrackString(const MpvNode& track, const char* key) {
  const auto* value = TrackField(track, key, kString);
  return value && value->value.string ? value->value.string : "";
}

void AppendJsonString(std::string& json, const std::string& value) {
  json += '"';
  for (const unsigned char ch : value) {
    if (ch == '"' || ch == '\\') json += '\\';
    // Names are displayed on a single line.
    json += ch < 0x20 ? ' ' : static_cast<char>(ch);
  }
  json += '"';
}

struct MpvHandle;
struct MpvEvent {
  int id;
  int error;
  uint64_t reply;
  void* data;
};

constexpr int kFlag = 3;
constexpr int kDouble = 5;
constexpr int kCommandReply = 5;
constexpr int kEndFile = 7;
constexpr int kFileLoaded = 8;
struct MpvClientMessage {
  int count;
  const char** args;
};

constexpr int kClientMessage = 16;
constexpr int kVideoReconfig = 17;
constexpr int kSeekStarted = 20;
constexpr int kPlaybackRestart = 21;
constexpr int kEndError = 4;
constexpr int kPlay = 100;
constexpr int kSeek = 101;
constexpr int kStatus = 102;
constexpr int kFullscreen = 103;
constexpr int kMute = 104;
constexpr int kVolume = 105;
constexpr int kSpeed = 106;
constexpr int kVolumeLabel = 107;

struct SpeedOption {
  const wchar_t* label;
  const char* value;
  double factor;
};

constexpr SpeedOption kSpeeds[] = {
    {L"0.75×", "0.75", 0.75},
    {L"1×", "1", 1.0},
    {L"1.25×", "1.25", 1.25},
    {L"1.5×", "1.5", 1.5},
    {L"2×", "2", 2.0},
};
constexpr wchar_t kPlaybackSettings[] = L"Software\\ClearDownload\\VideoPlayer";
constexpr wchar_t kSavedVolume[] = L"Volume";
constexpr wchar_t kSavedSpeed[] = L"SpeedIndex";

int PlaybackPreference(const wchar_t* name, int fallback, int maximum) {
  DWORD stored = 0;
  DWORD size = sizeof(stored);
  if (RegGetValueW(HKEY_CURRENT_USER, kPlaybackSettings, name, RRF_RT_REG_DWORD,
                   nullptr, &stored, &size) != ERROR_SUCCESS ||
      stored > static_cast<DWORD>(maximum)) return fallback;
  return static_cast<int>(stored);
}

void SavePlaybackPreference(const wchar_t* name, int value) {
  const auto stored = static_cast<DWORD>(value);
  RegSetKeyValueW(HKEY_CURRENT_USER, kPlaybackSettings, name, REG_DWORD,
                 &stored, sizeof(stored));
}

constexpr UINT_PTR kRefresh = 1;
constexpr UINT_PTR kFullscreenHintTimer = 2;
constexpr UINT_PTR kFullscreenDockTimer = 3;
constexpr UINT_PTR kVideoClickTimer = 4;
constexpr UINT kClosePlayer = WM_APP + 1;
constexpr UINT kPlaceTab = WM_APP + 2;
constexpr UINT kApplyTabSpeed = WM_APP + 3;
constexpr UINT kSelectTrack = WM_APP + 4;
constexpr UINT kAddSubtitle = WM_APP + 5;
constexpr UINT kSeekTab = WM_APP + 6;
constexpr UINT kVolumeTab = WM_APP + 7;
constexpr UINT kPauseTab = WM_APP + 8;
constexpr uint64_t kSubtitleReply = uint64_t{1} << 63;
constexpr uint64_t kRestoreTrackReply = uint64_t{1} << 62;
constexpr uint64_t kRestoreSubtitleReply = kRestoreTrackReply + 1;
constexpr uint64_t kLoadReply = kRestoreTrackReply + 2;

struct SavedTracks {
  int64_t audio = -1;
  int64_t subtitle = -1;
  std::string external_subtitle;
};

using VideoTabMoveReply = void (*)(int);

struct VideoPlaybackInfo {
  int64_t width = 0;
  int64_t height = 0;
  double bitrate = 0;
  double fps = 0;
};

struct VideoPlaybackDetails {
  VideoPlaybackInfo source;
  int64_t output_width = 0;
  int64_t output_height = 0;
  double output_fps = -1;
};

struct VideoTab {
  std::mutex mutex;
  HWND window = nullptr;
  HWND requested_parent = nullptr;
  VideoTabMoveReply move_reply = nullptr;
  RECT bounds{};
  int clip_bottom = 0;
  RECT popup_clip{};
  int speed_index = 1;
  int fullscreen_flags = 0;
  int64_t position_ms = -1;
  std::string tracks_json = "null";
  std::string subtitle_path;
  std::string timeline_json = "null";
  VideoPlaybackDetails video_info;
  bool picture_requested = false;
  bool closing = false;

  void FinishMove(HWND parent, bool moved) {
    VideoTabMoveReply reply = nullptr;
    {
      std::lock_guard guard(mutex);
      if (parent != requested_parent) return;
      requested_parent = nullptr;
      reply = std::exchange(move_reply, nullptr);
    }
    if (reply) reply(moved ? 1 : 0);
  }

  void WindowClosed() {
    VideoTabMoveReply reply = nullptr;
    {
      std::lock_guard guard(mutex);
      closing = true;
      window = nullptr;
      requested_parent = nullptr;
      reply = std::exchange(move_reply, nullptr);
    }
    if (reply) reply(0);
  }
};

std::mutex tabs_mutex;
std::unordered_map<int, std::shared_ptr<VideoTab>> tabs;
int next_tab = 1;

std::shared_ptr<VideoTab> FindTab(int id) {
  std::lock_guard guard(tabs_mutex);
  const auto found = tabs.find(id);
  return found == tabs.end() ? nullptr : found->second;
}
constexpr int kSeekSteps = 1000;

struct Mpv {
  explicit Mpv(HMODULE library) : library(library) {}
  ~Mpv() { FreeLibrary(library); }

  template <typename Function>
  Function Resolve(const char* name) {
    return reinterpret_cast<Function>(GetProcAddress(library, name));
  }

  HMODULE library;
  MpvHandle* (*create)() = Resolve<decltype(create)>("mpv_create");
  int (*option)(MpvHandle*, const char*, const char*) =
      Resolve<decltype(option)>("mpv_set_option_string");
  int (*initialize)(MpvHandle*) = Resolve<decltype(initialize)>("mpv_initialize");
  int (*set_string)(MpvHandle*, const char*, const char*) =
      Resolve<decltype(set_string)>("mpv_set_property_string");
  int (*command)(MpvHandle*, uint64_t, const char**) =
      Resolve<decltype(command)>("mpv_command_async");
  int (*property)(MpvHandle*, const char*, int, void*) =
      Resolve<decltype(property)>("mpv_get_property");
  MpvEvent* (*event)(MpvHandle*, double) = Resolve<decltype(event)>("mpv_wait_event");
  void (*destroy)(MpvHandle*) = Resolve<decltype(destroy)>("mpv_terminate_destroy");
  void (*free_node)(MpvNode*) = Resolve<decltype(free_node)>("mpv_free_node_contents");

  bool ready() const {
    return create && option && initialize && set_string && command && property && event &&
           destroy && free_node;
  }
};

LRESULT CALLBACK FullscreenHintProc(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
  if (message == WM_PAINT) {
    PAINTSTRUCT paint{};
    HDC dc = BeginPaint(window, &paint);
    RECT bounds{};
    GetClientRect(window, &bounds);
    const int dpi = static_cast<int>(GetDpiForWindow(window));
    const int padding = MulDiv(18, dpi, 96);
    const int action_width = MulDiv(125, dpi, 96);
    HBRUSH background = CreateSolidBrush(RGB(33, 30, 38));
    HBRUSH border = CreateSolidBrush(RGB(107, 98, 111));
    HBRUSH action = CreateSolidBrush(RGB(59, 50, 63));
    FillRect(dc, &bounds, background);
    FrameRect(dc, &bounds, border);
    RECT button{bounds.right - action_width - padding, padding / 2,
                bounds.right - padding, bounds.bottom - padding / 2};
    FillRect(dc, &button, action);
    RECT title{padding, 0, button.left - padding, bounds.bottom};
    const auto previous = SelectObject(dc, GetStockObject(DEFAULT_GUI_FONT));
    SetBkMode(dc, TRANSPARENT);
    SetTextColor(dc, RGB(248, 242, 247));
    DrawTextW(dc, L"轻 · 已进入全屏", -1, &title, DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
    DrawTextW(dc, L"退出全屏  Esc", -1, &button,
              DT_CENTER | DT_VCENTER | DT_SINGLELINE | DT_NOPREFIX);
    SelectObject(dc, previous);
    DeleteObject(action);
    DeleteObject(border);
    DeleteObject(background);
    EndPaint(window, &paint);
    return 0;
  }
  if (message == WM_MOUSEACTIVATE) return MA_NOACTIVATE;
  if (message == WM_LBUTTONUP) {
    RECT bounds{};
    GetClientRect(window, &bounds);
    const int dpi = static_cast<int>(GetDpiForWindow(window));
    if (static_cast<short>(LOWORD(lparam)) >= bounds.right - MulDiv(143, dpi, 96)) {
      const auto pane = reinterpret_cast<HWND>(GetWindowLongPtrW(window, GWLP_USERDATA));
      if (pane) PostMessageW(pane, WM_COMMAND, kFullscreen, 0);
    }
    return 0;
  }
  return DefWindowProcW(window, message, wparam, lparam);
}

struct Player {
  std::shared_ptr<Mpv> api;
  HMODULE bridge = nullptr;
  std::filesystem::path temperature_shader;
  VideoPicture picture;
  std::shared_ptr<VideoTab> tab;
  std::string media;
  std::wstring title;
  int64_t resume_ms = 0;
  SavedTracks saved_tracks;
  int restoring_tracks = 0;
  MpvHandle* handle = nullptr;
  HWND video = nullptr;
  HWND play = nullptr;
  HWND seek = nullptr;
  HWND status = nullptr;
  HWND fullscreen_button = nullptr;
  HWND mute_button = nullptr;
  HWND volume = nullptr;
  HWND volume_label = nullptr;
  HWND speed = nullptr;
  HWND speed_label = nullptr;
  HWND tab_parent = nullptr;
  HWND fullscreen_host = nullptr;
  HWND fullscreen_hint = nullptr;
  bool loaded = false;
  bool fast_chroma = false;
  bool position_ready = false;
  bool subtitle_failed = false;
  ULONGLONG next_track_refresh = 0;
  ULONGLONG next_video_info_refresh = 0;
  bool ended = false;
  bool preview_limit = false;
  bool playback_paused = false;
  bool display_required = false;
  std::optional<bool> cursor_hidden;
  WINDOWPLACEMENT windowed_placement{sizeof(WINDOWPLACEMENT)};
  RECT windowed_bounds{};
  LONG_PTR windowed_style = 0;
  LONG_PTR windowed_ex_style = 0;
  COLORREF windowed_border = 0xffffffff;
  DWORD windowed_corners = 0;
  RECT placed_bounds{};
  int applied_clip_bottom = 0;
  RECT applied_popup_clip{};
  POINT fullscreen_pointer{};
  ULONGLONG fullscreen_activity = 0;
  bool fullscreen_dock_visible = false;
  ULONGLONG video_click_due = 0;
  bool video_pressed = false;
  bool failed = false;
  ULONGLONG opening_started = 0;
  bool dragging = false;
  bool adjusting_volume = false;
  int initial_volume = 100;
  int initial_speed = 1;
  int shown_volume = -1;
  bool shown_mute = false;
  bool closing = false;
  double duration = 0;

  struct CacheRange {
    double start;
    double end;
  };
  std::vector<CacheRange> cache_ranges;
  ULONGLONG next_cache_refresh = 0;

  struct SeekRequest {
    uint64_t id;
    double target;
    ULONGLONG started;
    ULONGLONG sampled;
    ULONGLONG buffering = 0;
    bool waiting_for_cache = false;
    bool acknowledged = false;
    bool seeking = false;
    bool restarted = false;
  };
  std::optional<SeekRequest> pending_seek;
  uint64_t next_seek_id = 1;
  std::wstring seek_result;
  ULONGLONG seek_failure_until = 0;
  double last_seek_target = 0;

  ~Player() {
    picture.Close();
    KeepDisplayOn(false);
    if (handle) api->destroy(handle);
  }

  void Send(const char* first, const char* second = nullptr,
            const char* third = nullptr, const char* fourth = nullptr) {
    const char* args[] = {first, second, third, fourth, nullptr};
    api->command(handle, 0, args);
  }

  void Layout(HWND window) const {
    RECT rect{};
    GetClientRect(window, &rect);
    const int width = rect.right;
    const int height = rect.bottom;
    const bool show_controls = !tab_parent;
    const int video_height = std::max(1, height - (show_controls ? 100 : 0));
    for (HWND control : {play, seek, status, fullscreen_button, mute_button,
                         volume, volume_label, speed_label, speed}) {
      if (control) ShowWindow(control, show_controls ? SW_SHOWNA : SW_HIDE);
    }
    MoveWindow(video, 0, 0, width, video_height, TRUE);
    MoveWindow(play, 12, video_height + 9, 76, 28, TRUE);
    const int right = fullscreen_button ? 92 : 12;
    MoveWindow(seek, 100, video_height + 8, std::max(1, width - 100 - right), 30, TRUE);
    if (fullscreen_button) {
      MoveWindow(fullscreen_button, std::max(100, width - 82), video_height + 9, 70, 28, TRUE);
    }
    const int volume_width = std::clamp(width - 305, 52, 170);
    MoveWindow(mute_button, 12, video_height + 42, 76, 28, TRUE);
    MoveWindow(volume, 100, video_height + 42, volume_width, 28, TRUE);
    MoveWindow(volume_label, 106 + volume_width, video_height + 49, 84, 20, TRUE);
    const int speed_left = std::max(197 + volume_width, width - 128);
    MoveWindow(speed_label, speed_left, video_height + 49, 36, 20, TRUE);
    MoveWindow(speed, speed_left + 39, video_height + 42, 77, 180, TRUE);
    MoveWindow(status, 12, video_height + 78, std::max(1, width - 24), 19, TRUE);
  }

  void Place(HWND window) {
    RECT bounds{};
    int clip_bottom = 0;
    RECT popup{};
    HWND parent = nullptr;
    bool request_picture = false;
    {
      std::lock_guard guard(tab->mutex);
      bounds = tab->bounds;
      clip_bottom = tab->clip_bottom;
      popup = tab->popup_clip;
      parent = tab->requested_parent;
      if (!IsRectEmpty(&bounds)) request_picture = std::exchange(tab->picture_requested, false);
    }
    if (parent) {
      if (parent != tab_parent && IsWindow(parent)) {
        picture.Close();
        if (fullscreen_host) LeaveFullscreen(window);
        ShowWindow(window, SW_HIDE);
        SetParent(window, parent);
        if (GetParent(window) == parent) tab_parent = parent;
      }
      tab->FinishMove(parent, tab_parent == parent);
    }
    const int width = bounds.right - bounds.left;
    const int height = bounds.bottom - bounds.top;
    if (width <= 0 || height <= 0) {
      picture.Close();
      CancelVideoClick(window);
      if (fullscreen_host) LeaveFullscreen(window);
      ShowWindow(window, SW_HIDE);
      return;
    }
    const bool resized = width != placed_bounds.right - placed_bounds.left ||
                         height != placed_bounds.bottom - placed_bounds.top;
    const bool has_popup = !IsRectEmpty(&popup);
    if (clip_bottom != applied_clip_bottom ||
        !EqualRect(&popup, &applied_popup_clip) ||
        (resized && (clip_bottom > 0 || has_popup))) {
      const bool needs_region = clip_bottom > 0 || has_popup;
      HRGN region = needs_region
          ? CreateRectRgn(0, 0, width, std::max(0, height - clip_bottom))
          : nullptr;
      if (has_popup && region) {
        const HRGN cutout = CreateRectRgnIndirect(&popup);
        const bool combined = cutout && CombineRgn(region, region, cutout, RGN_DIFF) != ERROR;
        if (cutout) DeleteObject(cutout);
        if (!combined) {
          DeleteObject(region);
          region = nullptr;
        }
      }
      if ((!needs_region || region) && SetWindowRgn(window, region, TRUE)) {
        applied_clip_bottom = clip_bottom;
        applied_popup_clip = popup;
      } else if (region) {
        DeleteObject(region);
      }
    }
    if (!EqualRect(&bounds, &placed_bounds) || !IsWindowVisible(window)) {
      SetWindowPos(window, HWND_TOP, bounds.left, bounds.top, width, height,
                   SWP_NOACTIVATE | SWP_SHOWWINDOW);
      placed_bounds = bounds;
    }
    // Initial placement precedes mpv initialization. Dispatch after Start().
    if (request_picture) PostMessageW(window, WM_KEYDOWN, 'P', 0);
  }

  void SetFullscreenDecoration(HWND window) {
    constexpr COLORREF kNoBorder = 0xfffffffe;
    constexpr DWORD kSquareCorners = 1;
    windowed_ex_style = GetWindowLongPtrW(window, GWL_EXSTYLE);
    SetWindowLongPtrW(window, GWL_EXSTYLE, windowed_ex_style & ~static_cast<LONG_PTR>(
        WS_EX_WINDOWEDGE | WS_EX_CLIENTEDGE | WS_EX_STATICEDGE | WS_EX_DLGMODALFRAME));
    DwmGetWindowAttribute(window, DWMWA_BORDER_COLOR, &windowed_border,
                          sizeof(windowed_border));
    DwmGetWindowAttribute(window, DWMWA_WINDOW_CORNER_PREFERENCE, &windowed_corners,
                          sizeof(windowed_corners));
    DwmSetWindowAttribute(window, DWMWA_BORDER_COLOR, &kNoBorder, sizeof(kNoBorder));
    DwmSetWindowAttribute(window, DWMWA_WINDOW_CORNER_PREFERENCE, &kSquareCorners,
                          sizeof(kSquareCorners));
  }

  void RestoreWindowDecoration(HWND window) {
    SetWindowLongPtrW(window, GWL_EXSTYLE, windowed_ex_style);
    DwmSetWindowAttribute(window, DWMWA_BORDER_COLOR, &windowed_border,
                          sizeof(windowed_border));
    DwmSetWindowAttribute(window, DWMWA_WINDOW_CORNER_PREFERENCE, &windowed_corners,
                          sizeof(windowed_corners));
  }

  void ShowFullscreenHint(HWND window, const RECT& monitor) {
    const int dpi = static_cast<int>(GetDpiForWindow(fullscreen_host));
    const int width = std::min<int>(MulDiv(348, dpi, 96), monitor.right - monitor.left);
    const int height = MulDiv(48, dpi, 96);
    fullscreen_hint = CreateWindowExW(
        WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_LAYERED, L"STATIC", L"已进入全屏",
        WS_POPUP, monitor.left + (monitor.right - monitor.left - width) / 2,
        monitor.top + MulDiv(36, dpi, 96), width, height,
        fullscreen_host, nullptr, GetModuleHandleW(nullptr), nullptr);
    if (fullscreen_hint) {
      SetWindowLongPtrW(fullscreen_hint, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(window));
      SetWindowLongPtrW(fullscreen_hint, GWLP_WNDPROC, reinterpret_cast<LONG_PTR>(FullscreenHintProc));
      SetLayeredWindowAttributes(fullscreen_hint, 0, 238, LWA_ALPHA);
      HRGN corners = CreateRoundRectRgn(0, 0, width + 1, height + 1,
                                       MulDiv(12, dpi, 96), MulDiv(12, dpi, 96));
      if (corners && !SetWindowRgn(fullscreen_hint, corners, TRUE)) DeleteObject(corners);
      ShowWindow(fullscreen_hint, SW_SHOWNOACTIVATE);
    }
    if (!fullscreen_hint || !SetTimer(window, kFullscreenHintTimer, 2600, nullptr)) {
      HideFullscreenHint(window);
    }
  }

  void HideFullscreenHint(HWND window) {
    KillTimer(window, kFullscreenHintTimer);
    if (fullscreen_hint) {
      DestroyWindow(fullscreen_hint);
      fullscreen_hint = nullptr;
    }
  }

  void KeepDisplayOn(bool required) {
    if (display_required == required) return;
    const auto flags = ES_CONTINUOUS | (required ? ES_DISPLAY_REQUIRED : 0);
    if (SetThreadExecutionState(flags)) display_required = required;
  }

  void PublishFullscreenFlags(int flags) {
    if (!tab) return;
    std::lock_guard guard(tab->mutex);
    tab->fullscreen_flags = flags;
  }

  void UpdateFullscreenPlayback() {
    if (!fullscreen_host || !handle) return;
    KeepDisplayOn(position_ready && !playback_paused && !failed);
    const auto now = GetTickCount64();
    const bool active = GetForegroundWindow() == fullscreen_host;
    POINT cursor{};
    bool show_dock = false;
    if (GetCursorPos(&cursor)) {
      if (cursor.x != fullscreen_pointer.x || cursor.y != fullscreen_pointer.y) {
        fullscreen_pointer = cursor;
        fullscreen_activity = now;
      }
      if (active) {
        RECT client{};
        if (GetClientRect(fullscreen_host, &client) &&
            ScreenToClient(fullscreen_host, &cursor)) {
          const UINT dpi = GetDpiForWindow(fullscreen_host);
          // Keep the hover area usable while the dock's clip grows from zero.
          const int height = fullscreen_dock_visible
              ? std::max(applied_clip_bottom, MulDiv(64, dpi, 96))
              : MulDiv(8, dpi, 96);
          client.top = std::max(client.top, client.bottom - height);
          show_dock = PtInRect(&client, cursor) ||
              (fullscreen_dock_visible && PtInRect(&applied_popup_clip, cursor));
        }
      }
    }
    fullscreen_dock_visible = show_dock;
    if (show_dock || playback_paused || failed) fullscreen_activity = now;
    const bool hide = active && position_ready && !playback_paused && !failed &&
                      now - fullscreen_activity >= 5000;
    if (cursor_hidden != hide) {
      cursor_hidden = hide;
      if (WindowFromPoint(fullscreen_pointer) == video) {
        SetCursor(hide ? nullptr : LoadCursorW(nullptr, IDC_ARROW));
      }
    }
    PublishFullscreenFlags(show_dock ? 3 : 1);
  }

  void SyncFlutterContent(HWND host) {
    const HWND content = lightly::FlutterContentWindow(host);
    RECT client{};
    if (!content || !GetClientRect(host, &client)) return;
    SetWindowPos(content, nullptr, 0, 0, client.right, client.bottom,
                 SWP_NOZORDER | SWP_NOACTIVATE);
  }

  void LeaveFullscreen(HWND window) {
    if (!fullscreen_host) return;
    const HWND host = fullscreen_host;
    const bool had_cursor = lightly::CursorOverWindow(window);
    lightly::ReleaseWindowCapture(window);
    HideFullscreenHint(window);
    KillTimer(window, kFullscreenDockTimer);
    ShowWindow(window, SW_HIDE);
    fullscreen_host = nullptr;
    fullscreen_dock_visible = false;
    cursor_hidden.reset();
    KeepDisplayOn(false);
    SetWindowLongPtrW(host, GWL_STYLE, windowed_style);
    RestoreWindowDecoration(host);
    SetWindowPlacement(host, &windowed_placement);
    SetWindowPos(host, nullptr, windowed_bounds.left, windowed_bounds.top,
                 windowed_bounds.right - windowed_bounds.left,
                 windowed_bounds.bottom - windowed_bounds.top,
                 SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
    SyncFlutterContent(host);
    if (had_cursor) lightly::RestoreFlutterCursor(host);
    if ((applied_clip_bottom > 0 || !IsRectEmpty(&applied_popup_clip)) &&
        SetWindowRgn(window, nullptr, TRUE)) {
      applied_clip_bottom = 0;
      applied_popup_clip = {};
    }
    if (tab) {
      std::lock_guard guard(tab->mutex);
      tab->fullscreen_flags = 0;
      tab->bounds = {};
      tab->clip_bottom = 0;
      tab->popup_clip = {};
    }
  }

  void ToggleFullscreen(HWND window) {
    if (!tab_parent) return;
    picture.Close();
    if (fullscreen_host) {
      LeaveFullscreen(window);
      return;
    }
    MONITORINFO monitor{sizeof(monitor)};
    if (!GetMonitorInfoW(MonitorFromWindow(tab_parent, MONITOR_DEFAULTTONEAREST),
                        &monitor) ||
        !GetWindowPlacement(tab_parent, &windowed_placement) ||
        !GetWindowRect(tab_parent, &windowed_bounds)) return;
    windowed_style = GetWindowLongPtrW(tab_parent, GWL_STYLE);
    const RECT& area = monitor.rcMonitor;
    const auto style = (windowed_style & ~static_cast<LONG_PTR>(
        WS_OVERLAPPEDWINDOW | WS_MAXIMIZE)) | WS_POPUP;
    SetLastError(0);
    if (!SetWindowLongPtrW(tab_parent, GWL_STYLE, style) && GetLastError() != 0) return;
    SetFullscreenDecoration(tab_parent);
    if (!SetWindowPos(tab_parent, HWND_TOP, area.left, area.top,
                      area.right - area.left, area.bottom - area.top,
                      SWP_FRAMECHANGED | SWP_NOACTIVATE | SWP_SHOWWINDOW)) {
      SetWindowLongPtrW(tab_parent, GWL_STYLE, windowed_style);
      RestoreWindowDecoration(tab_parent);
      SetWindowPlacement(tab_parent, &windowed_placement);
      return;
    }
    SyncFlutterContent(tab_parent);
    fullscreen_host = tab_parent;
    fullscreen_activity = GetTickCount64();
    GetCursorPos(&fullscreen_pointer);
    PublishFullscreenFlags(1);
    SetTimer(window, kFullscreenDockTimer, 50, nullptr);
    ShowFullscreenHint(window, area);
    UpdateFullscreenPlayback();
  }

  void TogglePause() {
    if (!loaded || failed) return;
    if (ended) {
      Send("seek", "0", "absolute");
      Send("set", "pause", "no");
    } else {
      Send("cycle", "pause");
    }
  }

  void CancelVideoClick(HWND window) {
    video_click_due = 0;
    KillTimer(window, kVideoClickTimer);
  }

  void QueueVideoClick(HWND window) {
    if (!loaded || failed || !IsWindowVisible(window)) return;

    // Windows reports a second click outside its double-click area separately.
    if (video_click_due != 0) TogglePause();
    const UINT delay = GetDoubleClickTime();
    video_click_due = GetTickCount64() + delay;
    if (!SetTimer(window, kVideoClickTimer, delay, nullptr)) {
      CancelVideoClick(window);
      TogglePause();
    }
  }

  void Skip(double seconds) {
    if (!loaded || failed || duration <= 0) return;
    double position = 0;
    if (pending_seek) {
      position = pending_seek->target;
    } else if (api->property(handle, "time-pos", kDouble, &position) < 0) {
      return;
    }
    const double target = std::clamp(position + seconds, 0.0, duration);
    SeekTo(target);
  }

  bool HandleKey(HWND window, WPARAM key) {
    switch (key) {
      case 'P':
        if (handle && !failed && !closing) picture.Open();
        return true;
      case VK_F11:
        if (!tab_parent) return false;
        ToggleFullscreen(window);
        return true;
      case VK_ESCAPE:
        if (!fullscreen_host) return false;
        ToggleFullscreen(window);
        return true;
      case VK_SPACE:
        TogglePause();
        return true;
      case VK_LEFT:
        Skip(-5);
        return true;
      case VK_RIGHT:
        Skip(5);
        return true;
      case VK_UP:
      case VK_DOWN:
        if (loaded && !failed) {
          const int current = shown_volume < 0 ? initial_volume : shown_volume;
          const int level = std::clamp(current + (key == VK_UP ? 5 : -5), 0, 100);
          SavePlaybackPreference(kSavedVolume, level);
          ApplyVolume(level);
        }
        return true;
      case 'M':
        if (loaded && !failed) Send("cycle", "mute");
        return true;
      default:
        return false;
    }
  }

  void HandleMpvInput(HWND window, const MpvClientMessage& message) {
    if (message.count != 2 || std::strcmp(message.args[0], "clear-player-key") != 0) return;
    const char* action = message.args[1];
    if (std::strcmp(action, "fullscreen") == 0) ToggleFullscreen(window);
    else if (std::strcmp(action, "escape") == 0) HandleKey(window, VK_ESCAPE);
    else if (std::strcmp(action, "pause") == 0) HandleKey(window, VK_SPACE);
    else if (std::strcmp(action, "left") == 0) HandleKey(window, VK_LEFT);
    else if (std::strcmp(action, "right") == 0) HandleKey(window, VK_RIGHT);
    else if (std::strcmp(action, "up") == 0) HandleKey(window, VK_UP);
    else if (std::strcmp(action, "down") == 0) HandleKey(window, VK_DOWN);
    else if (std::strcmp(action, "mute") == 0) HandleKey(window, 'M');
  }

  bool Start() {
    handle = api->create();
    if (!handle) return false;
    const std::string wid = std::to_string(reinterpret_cast<uintptr_t>(video));
    if (api->option(handle, "wid", wid.c_str()) < 0) return false;
    api->option(handle, "config", "no");
    api->option(handle, "hwdec", "auto-safe");
    api->option(handle, "network-timeout", "60");
    if (tab_parent) {
      api->option(handle, "cursor-autohide", "no");
      api->option(handle, "stop-screensaver", "no");
    }
    api->option(handle, "osc", "no");
    api->option(handle, "volume-max", "100");
    api->option(handle, "volume", std::to_string(initial_volume).c_str());
    api->option(handle, "speed", kSpeeds[initial_speed].value);
    api->option(handle, "input-default-bindings", "no");
    api->option(handle, "keep-open", "yes");
    if (resume_ms > 0) {
      const auto start = std::to_string(resume_ms / 1000.0);
      api->option(handle, "start", start.c_str());
    }
    if (api->initialize(handle) < 0) return false;
    picture.Start(video, bridge, temperature_shader, [this](const char* key) {
      MpvNode node{};
      if (!handle || api->property(handle, key, kNode, &node) < 0) return std::string{};
      std::string result = node.format == kString && node.value.string ? node.value.string : "";
      api->free_node(&node);
      return result;
    }, [this](const char* key, const char* value) {
      return handle && api->set_string(handle, key, value) >= 0;
    });
    Send("define-section", "clear-player",
         "F11 script-message clear-player-key fullscreen\n"
         "ESC script-message clear-player-key escape\n"
         "SPACE script-message clear-player-key pause\n"
         "LEFT script-message clear-player-key left\n"
         "RIGHT script-message clear-player-key right\n"
         "UP script-message clear-player-key up\n"
         "DOWN script-message clear-player-key down\n"
         "m script-message clear-player-key mute\n", "force");
    Send("enable-section", "clear-player");
    UpdateFullscreenPlayback();
    opening_started = GetTickCount64();
    const char* load[] = {"loadfile", media.c_str(), nullptr};
    return api->command(handle, kLoadReply, load) >= 0;
  }

  void FinishSeek(bool success, ULONGLONG now) {
    if (success) {
      wchar_t text[96]{};
      swprintf_s(text, L"上次跳转 %.1f 秒（缓冲约 %.1f 秒）",
                 (now - pending_seek->started) / 1000.0,
                 pending_seek->buffering / 1000.0);
      seek_result = text;
    } else {
      seek_result = L"跳转未完成，可重新拖动";
      seek_failure_until = now + 5000;
    }
    pending_seek.reset();
  }

  void TrackSeekEvent(const MpvEvent& event, ULONGLONG now) {
    if (!pending_seek) return;
    auto& request = *pending_seek;
    if (event.id == kCommandReply && event.reply == request.id) {
      if (event.error < 0) {
        FinishSeek(false, now);
        return;
      }
      request.acknowledged = true;
    } else if (event.id == kSeekStarted) {
      request.seeking = true;
      request.restarted = false;
    } else if (event.id == kPlaybackRestart && request.seeking) {
      request.restarted = true;
    }
  }

  void SetAudioAndSpeedEnabled(bool enabled) const {
    EnableWindow(mute_button, enabled);
    EnableWindow(volume, enabled);
    EnableWindow(speed, enabled);
  }

  void ShowVolume(int level) {
    if (shown_volume == level) return;
    shown_volume = level;
    wchar_t label[24]{};
    swprintf_s(label, L"音量 %d%%", level);
    SetWindowTextW(volume_label, label);
  }

  void UpdateAudioAndSpeed() {
    if (!adjusting_volume) {
      double level = 0;
      if (api->property(handle, "volume", kDouble, &level) >= 0) {
        const int percent = static_cast<int>(std::lround(std::clamp(level, 0.0, 100.0)));
        if (SendMessageW(volume, TBM_GETPOS, 0, 0) != percent) {
          SendMessageW(volume, TBM_SETPOS, TRUE, percent);
        }
        ShowVolume(percent);
      }
    }
    int muted = 0;
    if (api->property(handle, "mute", kFlag, &muted) >= 0 && shown_mute != (muted != 0)) {
      shown_mute = muted != 0;
      SetWindowTextW(mute_button, shown_mute ? L"取消静音" : L"静音");
    }
    double factor = 1;
    if (SendMessageW(speed, CB_GETDROPPEDSTATE, 0, 0) ||
        api->property(handle, "speed", kDouble, &factor) < 0) return;
    for (size_t index = 0; index < ARRAYSIZE(kSpeeds); ++index) {
      if (std::abs(kSpeeds[index].factor - factor) > 0.001) continue;
      if (SendMessageW(speed, CB_GETCURSEL, 0, 0) != static_cast<LRESULT>(index)) {
        SendMessageW(speed, CB_SETCURSEL, index, 0);
      }
      break;
    }
  }

  void SetVolume(WORD action) {
    if (!loaded || failed) return;
    adjusting_volume = action == TB_THUMBTRACK;
    const int level = static_cast<int>(SendMessageW(volume, TBM_GETPOS, 0, 0));
    SavePlaybackPreference(kSavedVolume, level);
    ApplyVolume(level);
  }

  void ApplyVolume(int level) {
    const auto encoded = std::to_string(level);
    ShowVolume(level);
    Send("set", "volume", encoded.c_str());
  }

  void ApplySpeed(int index) {
    if (!handle || failed || index < 0 || static_cast<size_t>(index) >= ARRAYSIZE(kSpeeds)) {
      return;
    }
    Send("set", "speed", kSpeeds[index].value);
  }

  void ApplyTabSpeed() {
    if (!tab) return;
    int index;
    {
      std::lock_guard guard(tab->mutex);
      index = tab->speed_index;
    }
    ApplySpeed(index);
  }

  void ChangeSpeedFromControls() {
    if (!loaded || failed) return;
    const int index = static_cast<int>(SendMessageW(speed, CB_GETCURSEL, 0, 0));
    if (index < 0 || static_cast<size_t>(index) >= ARRAYSIZE(kSpeeds)) return;
    if (tab) {
      std::lock_guard guard(tab->mutex);
      tab->speed_index = index;
    }
    SavePlaybackPreference(kSavedSpeed, index);
    ApplySpeed(index);
  }

  bool UsesControlKeys(const MSG& message) const {
    if (message.wParam == VK_ESCAPE) {
      return SendMessageW(speed, CB_GETDROPPEDSTATE, 0, 0) != 0;
    }
    return (message.hwnd == volume || message.hwnd == speed || message.hwnd == mute_button) &&
           (message.wParam == VK_LEFT || message.wParam == VK_RIGHT ||
            message.wParam == VK_SPACE);
  }

  void RefreshTracks(ULONGLONG now) {
    if (!tab || restoring_tracks != 0 || now < next_track_refresh) return;
    next_track_refresh = now + 750;
    MpvNode list{};
    if (api->property(handle, "track-list", kNode, &list) < 0) return;
    std::string json = subtitle_failed ? "{\"subtitleError\":true,\"tracks\":[" :
                                         "{\"subtitleError\":false,\"tracks\":[";
    if (list.format == kNodeArray && list.value.list) {
      const auto& entries = *list.value.list;
      bool first = true;
      for (int i = 0; i < entries.count; ++i) {
        const auto& track = entries.values[i];
        const auto type = TrackString(track, "type");
        const auto* id = TrackField(track, "id", kInt64);
        if ((type != "audio" && type != "sub") || !id) continue;
        const auto* selected = TrackField(track, "selected", kFlag);
        const auto* external = TrackField(track, "external", kFlag);
        const auto external_path = type == "sub" && external && external->value.flag
            ? TrackString(track, "external-filename") : "";
        auto track_title = TrackString(track, "title");
        if (track_title.empty() && !external_path.empty()) {
          track_title = external_path;
          const auto separator = track_title.find_last_of("/\\");
          if (separator != std::string::npos) track_title.erase(0, separator + 1);
        }
        if (!first) json += ',';
        first = false;
        json += "{\"id\":" + std::to_string(id->value.integer) + ",\"type\":";
        AppendJsonString(json, type);
        json += ",\"title\":";
        AppendJsonString(json, track_title);
        json += ",\"language\":";
        AppendJsonString(json, TrackString(track, "lang"));
        if (!external_path.empty()) {
          json += ",\"externalPath\":";
          AppendJsonString(json, external_path);
        }
        json += ",\"selected\":";
        json += selected && selected->value.flag ? "true}" : "false}";
      }
    }
    api->free_node(&list);
    json += "]}";
    std::lock_guard guard(tab->mutex);
    tab->tracks_json = std::move(json);
  }

  bool ContainsTrack(const MpvNode& list, const char* type, int64_t wanted) const {
    if (wanted <= 0 || list.format != kNodeArray || !list.value.list) return false;
    const auto& entries = *list.value.list;
    for (int i = 0; i < entries.count; ++i) {
      const auto& track = entries.values[i];
      const auto* id = TrackField(track, "id", kInt64);
      if (id && id->value.integer == wanted && TrackString(track, "type") == type) {
        return true;
      }
    }
    return false;
  }

  void RestoreTracks() {
    auto restore = [this](uint64_t reply, const char** args) {
      if (api->command(handle, reply, args) >= 0) ++restoring_tracks;
    };
    MpvNode list{};
    if (api->property(handle, "track-list", kNode, &list) >= 0) {
      if (ContainsTrack(list, "audio", saved_tracks.audio)) {
        const auto id = std::to_string(saved_tracks.audio);
        const char* args[] = {"set", "aid", id.c_str(), nullptr};
        restore(kRestoreTrackReply, args);
      }
      if (saved_tracks.external_subtitle.empty() &&
          (saved_tracks.subtitle == 0 || ContainsTrack(list, "sub", saved_tracks.subtitle))) {
        const auto id = saved_tracks.subtitle == 0 ? "no" : std::to_string(saved_tracks.subtitle);
        const char* args[] = {"set", "sid", id.c_str(), nullptr};
        restore(kRestoreTrackReply, args);
      }
      api->free_node(&list);
    }
    if (!saved_tracks.external_subtitle.empty()) {
      const char* args[] = {"sub-add", saved_tracks.external_subtitle.c_str(), "cached", nullptr};
      restore(kRestoreSubtitleReply, args);
    }
  }

  void SelectTrack(bool subtitle, int64_t id) {
    if (!handle || !loaded || failed) return;
    const auto selection = id > 0 ? std::to_string(id) : "no";
    Send("set", subtitle ? "sid" : "aid", selection.c_str());
    next_track_refresh = 0;
  }

  void AddSubtitle() {
    if (!tab || !handle || !loaded || failed) return;
    std::string path;
    {
      std::lock_guard guard(tab->mutex);
      path.swap(tab->subtitle_path);
    }
    if (path.empty()) return;
    const char* args[] = {"sub-add", path.c_str(), "cached", nullptr};
    subtitle_failed = api->command(handle, kSubtitleReply, args) < 0;
    next_track_refresh = 0;
  }

  bool DownloadPreview() const {
    return media.rfind("http://127.0.0.1:", 0) == 0 &&
           media.find("/preview/") != std::string::npos;
  }

  void RefreshCache(ULONGLONG now) {
    if (!tab || !DownloadPreview() || now < next_cache_refresh) return;
    next_cache_refresh = now + 500;
    MpvNode state{};
    if (api->property(handle, "demuxer-cache-state", kNode, &state) < 0) return;
    const auto* ranges = TrackField(state, "seekable-ranges", kNodeArray);
    cache_ranges.clear();
    if (ranges && ranges->value.list) {
      const auto& entries = *ranges->value.list;
      for (int i = 0; i < entries.count; ++i) {
        const auto* start = TrackField(entries.values[i], "start", kDouble);
        const auto* end = TrackField(entries.values[i], "end", kDouble);
        if (start && end && std::isfinite(start->value.number) &&
            std::isfinite(end->value.number) && end->value.number > start->value.number) {
          cache_ranges.push_back({start->value.number, end->value.number});
        }
      }
    }
    api->free_node(&state);
  }

  void PublishPlaybackPhase(const char* phase) {
    if (!tab) return;
    const std::string json = std::string("{\"phase\":\"") + phase +
        "\",\"download\":" + (DownloadPreview() ? "true" : "false") +
        ",\"ended\":" + (ended && !preview_limit ? "true}" : "false}");
    std::lock_guard guard(tab->mutex);
    tab->timeline_json = json;
  }

  void ReportFailure(const wchar_t* message) {
    failed = true;
    KeepDisplayOn(false);
    SetWindowTextW(status, message);
    EnableWindow(play, FALSE);
    EnableWindow(seek, FALSE);
    SetAudioAndSpeedEnabled(false);
    PublishPlaybackPhase("error");
  }

  void PublishTimeline(double position, bool buffering) {
    if (!tab) return;
    if (!std::isfinite(duration) || duration <= 0) {
      PublishPlaybackPhase(preview_limit ? "preview-limit" : "unseekable");
      return;
    }
    const char* phase = GetTickCount64() < seek_failure_until
        ? "seek-failed" : buffering ? "buffering" : "playing";
    if (pending_seek) {
      position = pending_seek->target;
      // mpv's demuxer cache only covers its read-ahead, not all downloaded bytes.
      phase = buffering ? "buffering" : "seeking";
    } else if (preview_limit) {
      phase = "preview-limit";
    }
    std::string json = "{\"duration\":" + std::to_string(duration) +
        ",\"position\":" + std::to_string(std::isfinite(position) ? position : 0) +
        ",\"seekRevision\":" + std::to_string(next_seek_id) +
        ",\"seekTarget\":" + std::to_string(last_seek_target) +
        ",\"phase\":\"" + phase + "\",\"download\":" +
        (DownloadPreview() ? "true" : "false") +
        ",\"paused\":" + (playback_paused ? "true" : "false") +
        ",\"ended\":" + (ended && !preview_limit ? "true" : "false") +
        ",\"muted\":" + (shown_mute ? "true" : "false") +
        ",\"volume\":" + std::to_string(shown_volume < 0 ? 100 : shown_volume) +
        ",\"ranges\":[";
    bool first = true;
    for (const auto& range : cache_ranges) {
      if (!first) json += ',';
      first = false;
      json += '[' + std::to_string(range.start) + ',' + std::to_string(range.end) + ']';
    }
    json += "]}";
    std::lock_guard guard(tab->mutex);
    tab->timeline_json = std::move(json);
  }

  void UpdateChromaScaler() {
    int64_t width = 0;
    int64_t height = 0;
    if (api->property(handle, "video-params/w", kInt64, &width) < 0 ||
        api->property(handle, "video-params/h", kInt64, &height) < 0) {
      return;
    }
    const bool use_fast_chroma = std::max(width, height) >= 3840 ||
                                 std::min(width, height) >= 2160;
    if (use_fast_chroma == fast_chroma) return;
    // Limit the lighter chroma scaler to UHD sources while retaining mpv's luma scaling.
    Send("set", "cscale", use_fast_chroma ? "bilinear" : "");
    fast_chroma = use_fast_chroma;
  }

  void RefreshVideoInfo(ULONGLONG now, bool buffering) {
    if (!tab || now < next_video_info_refresh) return;
    next_video_info_refresh = now + 750;
    VideoPlaybackDetails details;
    auto& info = details.source;
    api->property(handle, "video-params/w", kInt64, &info.width);
    api->property(handle, "video-params/h", kInt64, &info.height);
    const auto read_rate = [&](const char* property) {
      double value = 0;
      return api->property(handle, property, kDouble, &value) >= 0 &&
          std::isfinite(value) && value > 0 ? value : 0.0;
    };
    info.bitrate = read_rate("video-bitrate");
    if (info.bitrate == 0) {
      int64_t declared = 0;
      if (api->property(handle, "current-tracks/video/demux-bitrate", kInt64, &declared) >= 0 &&
          declared > 0) info.bitrate = static_cast<double>(declared);
    }
    const double filtered_fps = read_rate("estimated-vf-fps");
    info.fps = read_rate("container-fps");
    if (info.fps == 0) info.fps = filtered_fps;
    if (info.width > 0 && info.height > 0) {
      MpvNode viewport{};
      if (api->property(handle, "osd-dimensions", kNode, &viewport) >= 0) {
        const auto visible_extent = [&](const char* size, const char* start, const char* end) {
          const auto* extent = TrackField(viewport, size, kInt64);
          const auto* before = TrackField(viewport, start, kInt64);
          const auto* after = TrackField(viewport, end, kInt64);
          return extent && before && after ? std::max<int64_t>(0, extent->value.integer -
              std::max<int64_t>(0, before->value.integer) -
              std::max<int64_t>(0, after->value.integer)) : int64_t{0};
        };
        details.output_width = visible_extent("w", "ml", "mr");
        details.output_height = visible_extent("h", "mt", "mb");
        api->free_node(&viewport);
      }
      if (position_ready && !pending_seek) {
        if (playback_paused || buffering) {
          details.output_fps = 0;
        } else if (const double playback_speed = read_rate("speed");
                   filtered_fps > 0 && playback_speed > 0) {
          details.output_fps = filtered_fps * playback_speed;
          if (const double display_fps = read_rate("display-fps"); display_fps > 0) {
            details.output_fps = std::min(details.output_fps, display_fps);
          }
        }
      }
    }
    std::lock_guard guard(tab->mutex);
    tab->video_info = details;
  }

  void Tick(HWND window) {
    if (!handle) return;
    const auto now = GetTickCount64();
    while (const MpvEvent* event = api->event(handle, 0)) {
      if (event->id == 0) break;
      TrackSeekEvent(*event, now);
      if (event->id == kCommandReply) {
        if (event->reply == kLoadReply && event->error < 0) failed = true;
        if (event->reply == kRestoreTrackReply || event->reply == kRestoreSubtitleReply) {
          --restoring_tracks;
          next_track_refresh = 0;
        }
        if (event->reply == kSubtitleReply || event->reply == kRestoreSubtitleReply) {
          subtitle_failed = event->error < 0;
          next_track_refresh = 0;
        }
      }
      if (event->id == kClientMessage && event->data) {
        HandleMpvInput(window, *static_cast<const MpvClientMessage*>(event->data));
      }
      if (event->id == kFileLoaded) {
        loaded = true;
        RestoreTracks();
      }
      if (event->id == kVideoReconfig) UpdateChromaScaler();
      if (event->id == kPlaybackRestart) position_ready = true;
      if (event->id == kEndFile && event->data &&
          *static_cast<const int*>(event->data) == kEndError) {
        failed = true;
      }
    }
    if (failed) {
      picture.Close();
      UpdateFullscreenPlayback();
      ReportFailure(L"无法播放此视频");
      return;
    }
    picture.Refresh();
    if (!position_ready) {
      const bool waiting = DownloadPreview() && now - opening_started >= 8000;
      SetWindowTextW(status, waiting ? L"正在等待读取视频数据…" : L"正在打开视频…");
      PublishPlaybackPhase(waiting ? "opening-data" : "opening");
      if (!loaded) return;
    }
    int paused = 0;
    int buffering = 0;
    int eof = 0;
    double position = 0;
    api->property(handle, "pause", kFlag, &paused);
    api->property(handle, "paused-for-cache", kFlag, &buffering);
    api->property(handle, "eof-reached", kFlag, &eof);
    const bool has_position = api->property(handle, "time-pos", kDouble, &position) >= 0;
    api->property(handle, "duration", kDouble, &duration);
    ended = eof != 0;
    // The end of a contiguous download prefix is not the end of the movie.
    // Allow for the last frame ending slightly before the container duration.
    const bool valid_position = has_position && std::isfinite(position) && position >= 0;
    preview_limit = ended && DownloadPreview() &&
        (!valid_position || !std::isfinite(duration) || duration <= 0 || position + 1.0 < duration);
    playback_paused = paused != 0 || ended;
    UpdateFullscreenPlayback();
    if (pending_seek) {
      auto& request = *pending_seek;
      if (request.waiting_for_cache) request.buffering += now - request.sampled;
      request.sampled = now;
      request.waiting_for_cache = buffering != 0;
      const auto elapsed = now - request.started;
      const bool preview = DownloadPreview();
      const bool reached = valid_position && std::abs(position - request.target) <= 0.75;
      const bool restarted = request.seeking && request.restarted;
      // Rapid seeks can coalesce mpv events. time-pos alone can already show
      // the requested target while the demuxer is still seeking.
      int seeking = 0;
      const bool settled = preview && request.acknowledged && elapsed >= 400 &&
          api->property(handle, "seeking", kFlag, &seeking) >= 0 && !seeking;
      if (settled && preview_limit && !reached) {
        FinishSeek(false, now);
      } else if (request.acknowledged &&
                 ((restarted && (!preview || reached) && (!buffering || paused || ended)) ||
                  (settled && !buffering && reached))) {
        FinishSeek(true, now);
      } else if (elapsed >= (preview ? 12000ULL : 65000ULL)) {
        FinishSeek(false, now);
      }
    }
    if (tab && position_ready && !pending_seek &&
        ((ended && !preview_limit) || valid_position)) {
      std::lock_guard guard(tab->mutex);
      tab->position_ms = ended && !preview_limit ? 0 : static_cast<int64_t>(position * 1000.0);
    }
    EnableWindow(play, TRUE);
    EnableWindow(seek, duration > 0);
    SetAudioAndSpeedEnabled(true);
    UpdateAudioAndSpeed();
    RefreshTracks(now);
    RefreshVideoInfo(now, buffering != 0);
    RefreshCache(now);
    if (position_ready) PublishTimeline(position, buffering != 0);
    SetWindowTextW(play, ended ? L"重播" : paused ? L"播放" : L"暂停");
    if (!dragging && !pending_seek && duration > 0) {
      const auto fraction = std::clamp(position / duration, 0.0, 1.0);
      SendMessageW(seek, TBM_SETPOS, TRUE,
                   static_cast<LPARAM>(fraction * kSeekSteps));
    }
    if (position_ready) UpdateStatus(position, paused != 0, buffering != 0, now);
  }

  void UpdateStatus(double position, bool paused, bool buffering, ULONGLONG now) const {
    const auto length = static_cast<unsigned>(std::max(0.0, duration));
    const auto seconds = static_cast<unsigned>(
        std::max(0.0, pending_seek ? pending_seek->target : position));
    wchar_t text[180]{};
    if (pending_seek) {
      swprintf_s(text, L"%02u:%02u / %02u:%02u    %ls  %.1f 秒",
                 seconds / 60, seconds % 60, length / 60, length % 60,
                 buffering ? L"缓冲中…" : DownloadPreview()
                     ? L"正在定位视频…" : L"正在跳转…",
                 (now - pending_seek->started) / 1000.0);
    } else {
      const wchar_t* playback =
          preview_limit ? L"已播完当前下载部分，请续传" :
          ended ? L"播放结束" : buffering ? L"缓冲中…" : paused ? L"已暂停" : L"";
      swprintf_s(text, L"%02u:%02u / %02u:%02u    %ls    %ls",
                 seconds / 60, seconds % 60, length / 60, length % 60,
                 playback, seek_result.c_str());
    }
    SetWindowTextW(status, text);
  }

  void SeekToSlider() {
    if (!handle || duration <= 0) return;
    const auto value = SendMessageW(seek, TBM_GETPOS, 0, 0);
    SeekTo(duration * value / kSeekSteps);
  }

  void SeekTo(double target) {
    SendMessageW(seek, TBM_SETPOS, TRUE,
                 static_cast<LPARAM>(target / duration * kSeekSteps));
    const auto encoded = std::to_string(target);
    const auto id = next_seek_id++;
    const auto now = GetTickCount64();
    last_seek_target = target;
    pending_seek = SeekRequest{id, target, now, now};
    seek_result.clear();
    seek_failure_until = 0;
    const char* args[] = {"seek", encoded.c_str(), "absolute+exact", nullptr};
    if (api->command(handle, id, args) < 0) {
      FinishSeek(false, now);
      double actual = 0;
      api->property(handle, "time-pos", kDouble, &actual);
      PublishTimeline(actual, false);
      return;
    }
    UpdateStatus(target, false, false, now);
    PublishTimeline(target, false);
  }
};

LRESULT CALLBACK VideoSurfaceProc(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
  if (message == WM_NCCREATE) {
    auto* create = reinterpret_cast<const CREATESTRUCTW*>(lparam);
    SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
  }
  auto* player = reinterpret_cast<Player*>(GetWindowLongPtrW(window, GWLP_USERDATA));
  if (!player || player->closing) return DefWindowProcW(window, message, wparam, lparam);
  switch (message) {
    case WM_CONTEXTMENU: {
      if (!player->handle || player->failed) return 0;
      const HWND pane = GetParent(window);
      player->CancelVideoClick(pane);
      POINT pt{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
      if (pt.x == -1 && pt.y == -1) {
        RECT bounds{};
        GetWindowRect(window, &bounds);
        pt = {(bounds.left + bounds.right) / 2, (bounds.top + bounds.bottom) / 2};
      }
      const HMENU menu = CreatePopupMenu();
      if (!menu) return 0;
      constexpr UINT kPicture = 1;
      AppendMenuW(menu, MF_STRING, kPicture, L"画面设置…\tP");
      AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
      AppendMenuW(menu, MF_STRING, kPlay, player->playback_paused ? L"播放" : L"暂停");
      if (player->tab_parent) {
        AppendMenuW(menu, MF_STRING, kFullscreen, player->fullscreen_host ? L"退出全屏" : L"全屏");
      }
      const auto selected = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON | TPM_NONOTIFY,
                                           pt.x, pt.y, 0, window, nullptr);
      DestroyMenu(menu);
      if (player->closing || !IsWindowVisible(window)) return 0;
      if (selected == kPicture) player->picture.Open();
      if (selected == kPlay) player->TogglePause();
      if (selected == kFullscreen) player->ToggleFullscreen(pane);
      return 0;
    }
    case WM_LBUTTONDBLCLK:
      if (player->tab_parent) {
        const HWND parent = GetParent(window);
        player->video_pressed = false;
        player->CancelVideoClick(parent);
        player->ToggleFullscreen(parent);
        return 0;
      }
      [[fallthrough]];
    case WM_LBUTTONDOWN:
      player->video_pressed = true;
      SetCapture(window);
      return 0;
    case WM_LBUTTONUP: {
      const bool pressed = player->video_pressed;
      player->video_pressed = false;
      if (GetCapture() == window) ReleaseCapture();
      if (!pressed) return 0;
      const POINT point{GET_X_LPARAM(lparam), GET_Y_LPARAM(lparam)};
      RECT video_area{};
      GetClientRect(window, &video_area);
      video_area.bottom -= player->applied_clip_bottom;
      if (PtInRect(&video_area, point) && !PtInRect(&player->applied_popup_clip, point)) {
        player->QueueVideoClick(GetParent(window));
      }
      return 0;
    }
    case WM_CAPTURECHANGED:
      player->video_pressed = false;
      return 0;
    case WM_SETCURSOR:
      if (LOWORD(lparam) == HTCLIENT && player->cursor_hidden.value_or(false)) {
        SetCursor(nullptr);
        return TRUE;
      }
      break;
  }
  return DefWindowProcW(window, message, wparam, lparam);
}

LRESULT CALLBACK PlayerProc(HWND window, UINT message, WPARAM wparam, LPARAM lparam) {
  if (message == WM_NCCREATE) {
    auto* create = reinterpret_cast<const CREATESTRUCTW*>(lparam);
    SetWindowLongPtrW(window, GWLP_USERDATA, reinterpret_cast<LONG_PTR>(create->lpCreateParams));
  }
  auto* player = reinterpret_cast<Player*>(GetWindowLongPtrW(window, GWLP_USERDATA));
  if (!player) return DefWindowProcW(window, message, wparam, lparam);
  switch (message) {
    case WM_SIZE:
      if (player->video) player->Layout(window);
      return 0;
    case WM_GETMINMAXINFO:
      reinterpret_cast<MINMAXINFO*>(lparam)->ptMinTrackSize = {440, 280};
      return 0;
    case kPlaceTab:
      if (player->tab && !player->closing) player->Place(window);
      return 0;
    case kApplyTabSpeed:
      if (!player->closing) player->ApplyTabSpeed();
      return 0;
    case kSelectTrack:
      if (!player->closing) player->SelectTrack(wparam != 0, static_cast<int64_t>(lparam));
      return 0;
    case kAddSubtitle:
      if (!player->closing) player->AddSubtitle();
      return 0;
    case kVolumeTab:
      if (player->loaded && !player->failed && !player->closing) {
        if (wparam == 0) {
          player->Send("cycle", "mute");
        } else {
          player->ApplyVolume(static_cast<int>(lparam));
        }
      }
      return 0;
    case kPauseTab:
      if (player->loaded && !player->failed && !player->closing) {
        player->Send("set", "pause", wparam ? "yes" : "no");
      }
      return 0;
    case kSeekTab:
      if (player->loaded && !player->failed && !player->closing &&
          player->duration > 0) {
        player->SeekTo(std::clamp(lparam / 1000.0, 0.0, player->duration));
      }
      return 0;
    case WM_TIMER:
      if (wparam == kFullscreenDockTimer) {
        player->UpdateFullscreenPlayback();
        return 0;
      }
      if (wparam == kFullscreenHintTimer) {
        player->HideFullscreenHint(window);
        return 0;
      }
      if (wparam == kVideoClickTimer) {
        if (player->video_click_due != 0 && GetTickCount64() >= player->video_click_due) {
          player->CancelVideoClick(window);
          player->TogglePause();
        }
        return 0;
      }
      player->Tick(window);
      return 0;
    case WM_COMMAND:
      if (LOWORD(wparam) == kPlay) player->TogglePause();
      if (LOWORD(wparam) == kFullscreen) player->ToggleFullscreen(window);
      if (LOWORD(wparam) == kMute && player->loaded && !player->failed) {
        player->Send("cycle", "mute");
      }
      if (LOWORD(wparam) == kSpeed && HIWORD(wparam) == CBN_SELCHANGE) player->ChangeSpeedFromControls();
      return 0;
    case WM_HSCROLL:
      if (reinterpret_cast<HWND>(lparam) == player->volume) {
        player->SetVolume(LOWORD(wparam));
      } else if (reinterpret_cast<HWND>(lparam) == player->seek) {
        const auto action = LOWORD(wparam);
        if (action == TB_THUMBTRACK) {
          player->dragging = true;
        } else if (action == TB_ENDTRACK) {
          if (player->dragging) player->SeekToSlider();
          player->dragging = false;
        } else if (action != TB_THUMBPOSITION) {
          player->SeekToSlider();
        }
      }
      return 0;
    case WM_CLOSE:
      if (player->closing) return 0;
      player->closing = true;
      player->picture.Close();
      player->CancelVideoClick(window);
      KillTimer(window, kRefresh);
      player->LeaveFullscreen(window);
      ShowWindow(window, SW_HIDE);
      if (auto* handle = player->handle) {
        player->handle = nullptr;
        const auto api = player->api;
        // Keep dispatching Win32 messages while mpv releases its child surface.
        std::thread([window, handle, api] {
          api->destroy(handle);
          PostMessageW(window, kClosePlayer, 0, 0);
        }).detach();
      } else {
        DestroyWindow(window);
      }
      return 0;
    case kClosePlayer:
      DestroyWindow(window);
      return 0;
    case WM_DESTROY:
      if (player->tab) player->tab->WindowClosed();
      PostQuitMessage(0);
      return 0;
  }
  return DefWindowProcW(window, message, wparam, lparam);
}

void ShowPlayer(std::unique_ptr<Player> player, HWND owner) {
  INITCOMMONCONTROLSEX controls{sizeof(controls), ICC_BAR_CLASSES};
  InitCommonControlsEx(&controls);
  const auto instance = GetModuleHandleW(nullptr);
  constexpr wchar_t kClass[] = L"ClearDownloadMediaPlayer";
  constexpr wchar_t kVideoClass[] = L"ClearDownloadVideoSurface";
  WNDCLASSW video_type{};
  video_type.style = CS_DBLCLKS;
  video_type.lpfnWndProc = VideoSurfaceProc;
  video_type.hInstance = instance;
  video_type.hCursor = LoadCursorW(nullptr, IDC_ARROW);
  video_type.hbrBackground = reinterpret_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
  video_type.lpszClassName = kVideoClass;
  if (!RegisterClassW(&video_type) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) return;
  WNDCLASSW type{};
  type.hInstance = instance;
  type.lpfnWndProc = PlayerProc;
  type.lpszClassName = kClass;
  type.hCursor = LoadCursorW(nullptr, IDC_ARROW);
  type.hbrBackground = GetSysColorBrush(COLOR_WINDOW);
  if (!RegisterClassW(&type) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
    if (player->tab) player->tab->WindowClosed();
    return;
  }
  const bool embedded = player->tab != nullptr;
  const DWORD style = embedded ? WS_CHILD | WS_CLIPSIBLINGS : WS_OVERLAPPEDWINDOW;
  const HWND window = CreateWindowExW(
      0, kClass, player->title.c_str(), style | WS_CLIPCHILDREN,
      embedded ? 0 : CW_USEDEFAULT, embedded ? 0 : CW_USEDEFAULT,
      embedded ? 1 : 900, embedded ? 1 : 580, owner, nullptr, instance,
      player.get());
  if (!window) {
    if (player->tab) player->tab->WindowClosed();
    return;
  }
  if (embedded) player->tab_parent = owner;
  // mpv disables its rendering child when embedded via wid. This host receives mouse input.
  player->video = CreateWindowExW(0, kVideoClass, nullptr, WS_CHILD | WS_VISIBLE |
      WS_CLIPCHILDREN | WS_CLIPSIBLINGS, 0, 0, 1, 1,
      window, nullptr, instance, player.get());
  player->play = CreateWindowExW(0, L"BUTTON", L"暂停", WS_CHILD | WS_VISIBLE |
      WS_DISABLED | WS_TABSTOP, 0, 0, 1, 1, window,
      reinterpret_cast<HMENU>(static_cast<INT_PTR>(kPlay)), instance, nullptr);
  player->seek = CreateWindowExW(0, TRACKBAR_CLASSW, nullptr, WS_CHILD | WS_VISIBLE |
      WS_DISABLED | WS_TABSTOP | TBS_NOTICKS, 0, 0, 1, 1, window,
      reinterpret_cast<HMENU>(static_cast<INT_PTR>(kSeek)), instance, nullptr);
  player->status = CreateWindowExW(0, L"STATIC", L"正在打开视频…", WS_CHILD | WS_VISIBLE |
      SS_LEFT, 0, 0, 1, 1, window,
      reinterpret_cast<HMENU>(static_cast<INT_PTR>(kStatus)), instance, nullptr);
  if (embedded) {
    player->fullscreen_button = CreateWindowExW(
        0, L"BUTTON", L"全屏", WS_CHILD | WS_VISIBLE | WS_TABSTOP,
        0, 0, 1, 1, window, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kFullscreen)),
        instance, nullptr);
  }
  player->mute_button = CreateWindowExW(
      0, L"BUTTON", L"静音", WS_CHILD | WS_VISIBLE | WS_DISABLED | WS_TABSTOP,
      0, 0, 1, 1, window, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kMute)),
      instance, nullptr);
  player->volume = CreateWindowExW(
      0, TRACKBAR_CLASSW, L"音量", WS_CHILD | WS_VISIBLE | WS_DISABLED |
      WS_TABSTOP | TBS_NOTICKS, 0, 0, 1, 1, window,
      reinterpret_cast<HMENU>(static_cast<INT_PTR>(kVolume)), instance, nullptr);
  player->volume_label = CreateWindowExW(
      0, L"STATIC", L"音量", WS_CHILD | WS_VISIBLE | SS_LEFT,
      0, 0, 1, 1, window, reinterpret_cast<HMENU>(static_cast<INT_PTR>(kVolumeLabel)),
      instance, nullptr);
  player->speed_label = CreateWindowExW(
      0, L"STATIC", L"倍速", WS_CHILD | WS_VISIBLE | SS_LEFT,
      0, 0, 1, 1, window, nullptr, instance, nullptr);
  player->speed = CreateWindowExW(
      0, L"COMBOBOX", L"倍速", WS_CHILD | WS_VISIBLE | WS_DISABLED | WS_TABSTOP |
      CBS_DROPDOWNLIST | WS_VSCROLL, 0, 0, 1, 1, window,
      reinterpret_cast<HMENU>(static_cast<INT_PTR>(kSpeed)), instance, nullptr);
  for (const auto& option : kSpeeds) {
    SendMessageW(player->speed, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(option.label));
  }
  SendMessageW(player->speed, CB_SETCURSEL, player->initial_speed, 0);
  SendMessageW(player->volume, TBM_SETRANGE, TRUE, MAKELONG(0, 100));
  SendMessageW(player->volume, TBM_SETPOS, TRUE, player->initial_volume);
  player->ShowVolume(player->initial_volume);
  for (HWND control : {player->play, player->seek, player->status, player->fullscreen_button,
                       player->mute_button, player->volume, player->volume_label,
                       player->speed_label, player->speed}) {
    if (!control) continue;
    SendMessageW(control, WM_SETFONT,
                 reinterpret_cast<WPARAM>(GetStockObject(DEFAULT_GUI_FONT)), TRUE);
  }
  SendMessageW(player->seek, TBM_SETRANGE, TRUE, MAKELONG(0, kSeekSteps));
  player->Layout(window);
  if (embedded) {
    bool closing;
    {
      std::lock_guard guard(player->tab->mutex);
      player->tab->window = window;
      closing = player->tab->closing;
    }
    if (closing) {
      DestroyWindow(window);
      return;
    }
    player->Place(window);
  } else {
    ShowWindow(window, SW_SHOWNORMAL);
  }
  if (!player->video || !player->Start()) {
    player->ReportFailure(L"无法初始化内置播放器");
  } else {
    player->ApplyTabSpeed();
    SetTimer(window, kRefresh, 200, nullptr);
  }
  MSG message{};
  while (GetMessageW(&message, nullptr, 0, 0) > 0) {
    if (player->picture.HandleMessage(message)) continue;
    if (message.message == WM_KEYDOWN && !player->UsesControlKeys(message)) {
      const bool toggle_key = message.wParam == VK_SPACE ||
                              message.wParam == VK_F11 || message.wParam == 'M' || message.wParam == 'P';
      const bool held_toggle = toggle_key && (message.lParam & (1L << 30));
      if (held_toggle || player->HandleKey(window, message.wParam)) continue;
    }
    TranslateMessage(&message);
    DispatchMessageW(&message);
  }
}

std::wstring Wide(const char* text) {
  const int count = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, nullptr, 0);
  if (count < 1) return {};
  std::wstring result(static_cast<size_t>(count), L'\0');
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, text, -1, result.data(), count);
  result.pop_back();
  return result;
}
HWND FindAppWindow() {
  struct Search {
    DWORD pid;
    HWND window;
  } search{GetCurrentProcessId(), nullptr};
  EnumWindows([](HWND window, LPARAM argument) -> BOOL {
    auto& search = *reinterpret_cast<Search*>(argument);
    DWORD pid = 0;
    GetWindowThreadProcessId(window, &pid);
    if (pid != search.pid) return TRUE;
    wchar_t name[64]{};
    GetClassNameW(window, name, ARRAYSIZE(name));
    if (wcscmp(name, L"FLUTTER_RUNNER_WIN32_WINDOW") != 0) return TRUE;
    search.window = window;
    return FALSE;
  }, reinterpret_cast<LPARAM>(&search));
  return search.window;
}

int OpenPlayer(const char* media, const char* title, bool embedded,
               int64_t resume_ms = 0, SavedTracks saved_tracks = {}) {
  if (!media || !*media || !title) return -1;
  try {
    wchar_t app_path[32768]{};
    HMODULE bridge = nullptr;
    if (!GetModuleHandleExW(GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS |
            GET_MODULE_HANDLE_EX_FLAG_UNCHANGED_REFCOUNT,
            reinterpret_cast<LPCWSTR>(&kRefresh), &bridge)) return -1;
    const auto size = GetModuleFileNameW(bridge, app_path, ARRAYSIZE(app_path));
    if (size == 0 || size >= ARRAYSIZE(app_path)) return -1;
    const auto dll = std::filesystem::path(app_path).parent_path() / L"libmpv-2.dll";
    HMODULE library = LoadLibraryExW(dll.c_str(), nullptr,
        LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32);
    if (!library) return -2;
    auto api = std::make_shared<Mpv>(library);
    if (!api->ready()) return -3;
    HWND owner = GetAncestor(GetForegroundWindow(), GA_ROOT);
    DWORD pid = 0;
    GetWindowThreadProcessId(owner, &pid);
    if (pid != GetCurrentProcessId()) owner = nullptr;
    if (embedded) {
      owner = FindAppWindow();
      if (!owner) return -1;
    }
    auto player = std::make_unique<Player>();
    player->api = std::move(api);
    player->bridge = bridge;
    player->temperature_shader = dll.parent_path() / L"data/flutter_assets/assets/video_temperature.glsl";
    player->media = media;
    player->title = Wide(title);
    player->resume_ms = std::max<int64_t>(0, resume_ms);
    player->saved_tracks = std::move(saved_tracks);
    player->initial_volume = PlaybackPreference(kSavedVolume, 100, 100);
    player->initial_speed = PlaybackPreference(
        kSavedSpeed, 1, static_cast<int>(ARRAYSIZE(kSpeeds)) - 1);
    if (!embedded) {
      std::thread(ShowPlayer, std::move(player), owner).detach();
      return 0;
    }
    auto tab = std::make_shared<VideoTab>();
    tab->speed_index = player->initial_speed;
    player->tab = tab;
    std::lock_guard guard(tabs_mutex);
    const int id = next_tab++;
    tabs.emplace(id, tab);
    try {
      std::thread(ShowPlayer, std::move(player), owner).detach();
    } catch (...) {
      tabs.erase(id);
      throw;
    }
    return id;
  } catch (...) {
    return -1;
  }
}

}  // namespace

extern "C" __declspec(dllexport) int clear_video_open(const char* media, const char* title) {
  return -OpenPlayer(media, title, false);
}

extern "C" __declspec(dllexport) int clear_video_open_tab(const char* media, const char* title) {
  return OpenPlayer(media, title, true);
}

extern "C" __declspec(dllexport) int clear_video_move_tab_with_reply(
    int id, intptr_t window, VideoTabMoveReply reply) {
  const auto tab = FindTab(id);
  const auto parent = reinterpret_cast<HWND>(window);
  DWORD pid = 0;
  GetWindowThreadProcessId(parent, &pid);
  if (!tab || pid != GetCurrentProcessId()) return 0;
  std::lock_guard guard(tab->mutex);
  if (tab->closing || tab->requested_parent) return 0;
  if (tab->window && !PostMessageW(tab->window, kPlaceTab, 0, 0)) return 0;
  tab->requested_parent = parent;
  tab->move_reply = reply;
  return 1;
}

extern "C" __declspec(dllexport) void clear_video_move_tab(int id, intptr_t window) {
  clear_video_move_tab_with_reply(id, window, nullptr);
}

extern "C" __declspec(dllexport) void clear_video_tab_geometry_with_popup(
    int id, int left, int top, int width, int height, int clip_bottom, int fullscreen,
    int popup_left, int popup_top, int popup_right, int popup_bottom) {
  const auto tab = FindTab(id);
  if (!tab) return;
  std::lock_guard guard(tab->mutex);
  if (fullscreen >= 0 && fullscreen != (tab->fullscreen_flags & 1)) return;
  tab->bounds = {left, top, left + width, top + height};
  if (width <= 0 || height <= 0) tab->picture_requested = false;
  tab->clip_bottom = std::clamp(clip_bottom, 0, std::max(0, height));
  const RECT popup{popup_left, popup_top, popup_right, popup_bottom};
  const RECT viewport{0, 0, width, height};
  IntersectRect(&tab->popup_clip, &popup, &viewport);
  if (tab->window) PostMessageW(tab->window, kPlaceTab, 0, 0);
}

extern "C" __declspec(dllexport) void clear_video_tab_geometry_for_mode(
    int id, int left, int top, int width, int height, int clip_bottom, int fullscreen) {
  clear_video_tab_geometry_with_popup(id, left, top, width, height, clip_bottom,
                                      fullscreen, 0, 0, 0, 0);
}

extern "C" __declspec(dllexport) void clear_video_tab_geometry(
    int id, int left, int top, int width, int height, int clip_bottom) {
  clear_video_tab_geometry_for_mode(id, left, top, width, height, clip_bottom, -1);
}

extern "C" __declspec(dllexport) void clear_video_tab_bounds(
    int id, int left, int top, int width, int height) {
  clear_video_tab_geometry(id, left, top, width, height, 0);
}

extern "C" __declspec(dllexport) void clear_video_close_tab(int id) {
  std::shared_ptr<VideoTab> tab;
  {
    std::lock_guard guard(tabs_mutex);
    const auto found = tabs.find(id);
    if (found == tabs.end()) return;
    tab = found->second;
    tabs.erase(found);
  }
  std::lock_guard guard(tab->mutex);
  tab->closing = true;
  if (tab->window) PostMessageW(tab->window, WM_CLOSE, 0, 0);
}

extern "C" __declspec(dllexport) void clear_video_tab_key(int id, int key) {
  const auto tab = FindTab(id);
  if (!tab) return;
  std::lock_guard guard(tab->mutex);
  if (tab->closing) return;
  if (key == 'P' && (!tab->window || IsRectEmpty(&tab->bounds))) {
    tab->picture_requested = true;
  } else if (tab->window) {
    PostMessageW(tab->window, WM_KEYDOWN, static_cast<WPARAM>(key), 0);
  }
}

extern "C" __declspec(dllexport) void clear_video_tab_set_paused(int id, int paused) {
  const auto tab = FindTab(id);
  if (!tab) return;
  std::lock_guard guard(tab->mutex);
  if (tab->window && !tab->closing) {
    PostMessageW(tab->window, kPauseTab, paused != 0, 0);
  }
}

extern "C" __declspec(dllexport) int clear_video_tab_speed(int id) {
  const auto tab = FindTab(id);
  if (!tab) return 1;
  std::lock_guard guard(tab->mutex);
  return tab->speed_index;
}

extern "C" __declspec(dllexport) void clear_video_set_tab_speed(int id, int index) {
  if (index < 0 || static_cast<size_t>(index) >= ARRAYSIZE(kSpeeds)) return;
  const auto tab = FindTab(id);
  if (!tab) return;
  std::lock_guard guard(tab->mutex);
  if (tab->closing) return;
  tab->speed_index = index;
  SavePlaybackPreference(kSavedSpeed, index);
  if (tab->window) PostMessageW(tab->window, kApplyTabSpeed, 0, 0);
}

extern "C" __declspec(dllexport) int clear_video_open_resume_tab(
    const char* media, const char* title, int64_t resume_ms) {
  return OpenPlayer(media, title, true, resume_ms);
}

extern "C" __declspec(dllexport) int64_t clear_video_tab_position(int id) {
  const auto tab = FindTab(id);
  if (!tab) return -1;
  std::lock_guard guard(tab->mutex);
  return tab->position_ms;
}

extern "C" __declspec(dllexport) void clear_video_tab_info(
    int id, VideoPlaybackInfo* result) {
  const auto tab = FindTab(id);
  if (!tab || !result) return;
  std::lock_guard guard(tab->mutex);
  *result = tab->video_info.source;
}

extern "C" __declspec(dllexport) void clear_video_tab_details(
    int id, VideoPlaybackDetails* result) {
  const auto tab = FindTab(id);
  if (!tab || !result) return;
  std::lock_guard guard(tab->mutex);
  *result = tab->video_info;
}

extern "C" __declspec(dllexport) int clear_video_tab_tracks(
    int id, char* buffer, int capacity) {
  const auto tab = FindTab(id);
  if (!tab) return 0;
  std::lock_guard guard(tab->mutex);
  const size_t size = tab->tracks_json.size() + 1;
  if (buffer && capacity > 0 && static_cast<size_t>(capacity) >= size) {
    std::memcpy(buffer, tab->tracks_json.c_str(), size);
  }
  return static_cast<int>(size);
}

extern "C" __declspec(dllexport) void clear_video_select_track(
    int id, int subtitle, int64_t track_id) {
  const auto tab = FindTab(id);
  if (!tab) return;
  std::lock_guard guard(tab->mutex);
  if (tab->window && !tab->closing) {
    PostMessageW(tab->window, kSelectTrack, subtitle != 0, static_cast<LPARAM>(track_id));
  }
}

extern "C" __declspec(dllexport) void clear_video_add_subtitle(int id, const char* path) {
  if (!path || !*path) return;
  const auto tab = FindTab(id);
  if (!tab) return;
  std::lock_guard guard(tab->mutex);
  if (tab->window && !tab->closing) {
    tab->subtitle_path = path;
    PostMessageW(tab->window, kAddSubtitle, 0, 0);
  }
}

extern "C" __declspec(dllexport) int clear_video_tab_timeline(
    int id, char* buffer, int capacity) {
  const auto tab = FindTab(id);
  if (!tab) return 0;
  std::lock_guard guard(tab->mutex);
  const size_t size = tab->timeline_json.size() + 1;
  if (buffer && capacity > 0 && static_cast<size_t>(capacity) >= size) {
    std::memcpy(buffer, tab->timeline_json.c_str(), size);
  }
  return static_cast<int>(size);
}

extern "C" __declspec(dllexport) void clear_video_seek_tab(int id, int64_t time_ms) {
  const auto tab = FindTab(id);
  if (!tab || time_ms < 0) return;
  std::lock_guard guard(tab->mutex);
  if (tab->window && !tab->closing) {
    PostMessageW(tab->window, kSeekTab, 0, static_cast<LPARAM>(time_ms));
  }
}

extern "C" __declspec(dllexport) int clear_video_open_saved_tab(
    const char* media, const char* title, int64_t resume_ms, int64_t audio,
    int64_t subtitle, const char* external_subtitle) {
  try {
    SavedTracks tracks{audio, subtitle, external_subtitle ? external_subtitle : ""};
    return OpenPlayer(media, title, true, resume_ms, std::move(tracks));
  } catch (...) {
    return -1;
  }
}

extern "C" __declspec(dllexport) void clear_video_tab_volume(
    int id, int level) {
  const auto tab = FindTab(id);
  if (!tab) return;
  std::lock_guard guard(tab->mutex);
  if (tab->closing || !tab->window) return;
  if (level >= 0) {
    level = std::min(level, 100);
    SavePlaybackPreference(kSavedVolume, level);
  }
  PostMessageW(tab->window, kVolumeTab, level >= 0, level);
}

extern "C" __declspec(dllexport) int clear_video_tab_fullscreen(int id) {
  const auto tab = FindTab(id);
  if (!tab) return 0;
  std::lock_guard guard(tab->mutex);
  return tab->fullscreen_flags;
}
