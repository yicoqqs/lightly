#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>

#include <cstdint>
#include <memory>
#include <map>
#include <optional>
#include <set>
#include <tuple>

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include "cast_window.h"
#include "cef_browser.h"

#include "win32_window.h"

class QuarkLoginWindow;
class DouyinWebView;

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  static constexpr UINT kNewWindow = WM_APP + 32;
  static constexpr wchar_t kDetachedBrowserWindow[] = L"LightlyDetachedBrowser";
  static constexpr UINT kBrowserShortcut = WM_APP + 80;
  static constexpr UINT kShowDownloads = WM_APP + 33;
  static constexpr UINT kBrowserDownload = WM_APP + 34;
  static constexpr UINT kRefreshBrowserPane = WM_APP + 83;
  static constexpr UINT kBrowserCastCommand = WM_APP + 35;
  static constexpr UINT kOpenPasswords = WM_APP + 81;
  static constexpr UINT kActivateWindow = WM_APP + 82;
  static constexpr ULONG_PTR kOpenVideoCopyData = 0x43445631;
  static constexpr ULONG_PTR kOpenPartCopyData = 0x43445031;
  static constexpr ULONG_PTR kOpenUrlCopyData = 0x43445531;
  static inline HWND download_window = nullptr;
  static inline HWND last_active_window = nullptr;
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project,
                         bool start_maximized = false, bool private_window = false);
  virtual ~FlutterWindow();
  bool DismissBrowserPopupForInput(const MSG& message);
  bool HasDetachedTabs() const { return !detached_windows_.empty(); }
  bool HasActiveCast() const { return cast_window_.active(); }
  void PrepareInitialBrowserTab();
  void TraceCefInitializationResources(const CefInitializationTiming& timing);
  void TraceBrowserStartup(const char* stage, int32_t tab = -1,
                           const char* source = nullptr, double paint_ms = -1,
                           std::optional<ULONGLONG> tick = std::nullopt);

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  void OnDisplayMetricsChanged() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  std::vector<std::tuple<int32_t, std::string, std::string>> pending_downloads_;
  void ConfigureBrowserTabs();
  void ConfigureDialogWindows();
  void CloseDialogWindow(int64_t view);
  void CloseOwnedDialogs(HWND owner);
  void LayoutOwnedDialogs(HWND owner);
  bool ActivateOwnedDialog(HWND owner);
  class DialogWindow;
  RECT DialogClientArea(HWND parent, std::optional<int32_t> tab);
  void SyncTabDialog(DialogWindow& dialog);
  void SyncTabDialogs(int32_t tab);
  void CloseTabDialogs(int32_t tab);
  std::map<int64_t, std::unique_ptr<DialogWindow>> dialog_windows_;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> dialog_channel_;
  bool CreateBrowserTab(int32_t id, std::string url);
  std::pair<FlutterWindow*, double> TabDropTarget(double x, double y, HWND view);
  void ClearTabDragTarget();
  bool MoveBrowserTab(int32_t id, FlutterWindow& target, double x,
                      const flutter::EncodableMap& snapshot);
  class DetachedBrowserWindow;
  flutter::EncodableValue DetachTab(int32_t id, double x, double y,
                                   int64_t engine_id, HWND source_view,
                                   std::optional<bool> mini_topmost = std::nullopt);
  void SendCastWindowCommand(const std::string& command);
  CastWindow cast_window_;
  bool cast_exit_pending_ = false;
  bool AssignDetachedTab(int32_t tab, int64_t view);
  bool CloseDetachedWindow(int64_t view);
  DetachedBrowserWindow* WindowForTab(int32_t id) const;
  bool IsPresentedTab(int32_t id) const;
  LRESULT HandleDroppedFiles(HWND hwnd, HANDLE drop, DetachedBrowserWindow* detached);
  HWND DragSourceView(int64_t view) const;
  void LayoutDetachedTab(int32_t id);
  class TabDragPreview;
  std::unique_ptr<TabDragPreview> tab_drag_preview_;
  std::map<int32_t, int64_t> detached_tabs_;
  std::map<int64_t, std::unique_ptr<DetachedBrowserWindow>> detached_windows_;
  bool hidden_for_detached_tabs_ = false;
  void RefreshBrowserDisplay(HWND window, int32_t active_tab);
  void LayoutBrowserTab();
  CefRefPtr<CefRequestContext> GetBrowserContext();
  void SetBrowserFullscreen(bool fullscreen);
  int BrowserContentTop();
  void ConfigureDevToolsPopup(int32_t id, CefWindowInfo& info,
                              CefRefPtr<CefClient>& client);
  void CloseDockedDevTools();
  void SendDevToolsState();
  enum class DevToolsDock { right = 0, bottom = 1, left = 2, window = 3 };
  bool ChangeDevToolsDock(DevToolsDock dock);
  void LayoutDevTools(RECT& page);
  void SendDevToolsSplitter();
  bool SetDevToolsFloating(bool floating);
  static LRESULT CALLBACK DevToolsFloatingProc(
      HWND window, UINT message, WPARAM wparam, LPARAM lparam,
      UINT_PTR subclass_id, DWORD_PTR data);
  static LRESULT CALLBACK DevToolsSplitterProc(
      HWND window, UINT message, WPARAM wparam, LPARAM lparam,
      UINT_PTR subclass_id, DWORD_PTR data);
  void ClearTabPreviewRegion();
  struct BrowserCutout {
    RECT bounds;
    int corner_diameter;
  };
  static bool ApplyBrowserCutouts(HWND window, HWND parent,
                                  const std::vector<BrowserCutout>& cutouts);
  bool SetTabPreviewRegion(const std::vector<BrowserCutout>& cutouts);
  struct BrowserTabRoute {
    FlutterWindow* owner;
    int32_t id;
    std::weak_ptr<int> lifetime;

    FlutterWindow* Window() const { return lifetime.expired() ? nullptr : owner; }
  };
  enum class SitePanel { closed, live, parked };
  struct BrowserTab {
    CefRefPtr<CefBrowser> browser;
    std::shared_ptr<BrowserTabRoute> route;
    SitePanel site_panel = SitePanel::closed;
    bool has_navigation = false;
    bool translation_comparison = false;
    std::string title;
    std::string favicon;
    std::string url;
    std::string failed_url;
    int failed_error = 0;
    bool https_upgrade_failed = false;
    std::string fallback_origin;
    CefRefPtr<CefRegistration> preview_registration;
    CefRefPtr<CefRegistration> bookmark_background_registration;
    CefRefPtr<CefRegistration> translation_registration;
    CefRefPtr<CefRegistration> translation_wait_registration;
    CefRefPtr<CefRegistration> translation_comparison_registration;
    CefRefPtr<CefRegistration> microphone_test_registration;
    std::string preview_url;
    std::string preview_image;
    ULONGLONG preview_requested = 0;
    enum class Device { desktop, portrait, landscape };
    Device device = Device::desktop;
    int device_width = 390;
    int device_height = 844;
    int device_zoom = 0;
    double device_pixel_ratio = 3;
    double device_scale = 0;
  };
  void LayoutMobilePreview(BrowserTab& tab, RECT& page, UINT window_dpi);
  void SetMobilePreview(int32_t id, BrowserTab& tab, BrowserTab::Device device);
  void SetPreviewNetwork(BrowserTab& tab, int download, int upload,
                         int latency, bool offline);
  void SetPreviewSaveData(BrowserTab& tab, int mode);
  int preview_bounds_tab_ = -1;
  double preview_left_ = 0;
  double preview_width_ = 0;
  void CaptureTabPreview(int32_t id, bool dragging = false);
  HWND preview_clipped_window_ = nullptr;
  HWND preview_clipped_tools_window_ = nullptr;
  HWND preview_clipped_splitter_ = nullptr;
  HWND devtools_splitter_ = nullptr;
  bool devtools_splitter_hovered_ = false;
  RECT devtools_splitter_bounds_{};
  HWND devtools_floating_window_ = nullptr;
  int devtools_drag_offset_ = 0;
  double devtools_right_split_ = .56;
  double devtools_left_split_ = .56;
  double devtools_bottom_split_ = .55;
  CefRefPtr<CefBrowser> docked_devtools_;
  int32_t docked_devtools_tab_ = -1;
  unsigned devtools_generation_ = 0;
  DevToolsDock devtools_dock_ = DevToolsDock::right;
  bool devtools_menu_installed_ = false;
  bool bookmark_menu_visible_ = false;
  struct QueuedNavigation {
    std::string url;
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result;
  };
  std::map<int32_t, BrowserTab> browser_tabs_;
  static inline std::map<HWND, FlutterWindow*> browser_windows_;
  // Dart assigns local IDs upward from zero. Moved tabs use the high range.
  static inline int32_t next_moved_tab_ = INT32_MAX;
  struct TabStripBounds {
    double left = 0, top = 0, right = 0, bottom = 0;
  } tab_strip_bounds_;
  HWND tab_drag_target_ = nullptr;
  std::map<int32_t, std::wstring> dropped_pdf_paths_;
  bool IsDroppedPdfUrl(int32_t id, const CefString& url) const;
  // Only documents explicitly opened in this tab can be reloaded or
  // revisited through its navigation history.
  std::map<int32_t, std::set<std::wstring>> local_html_paths_;
  bool IsApprovedHtmlUrl(int32_t id, const CefString& url) const;
  std::map<int32_t, std::string> pending_browser_tabs_;
  std::map<int32_t, QueuedNavigation> queued_navigations_;
  ULONGLONG queued_navigation_tick_ = 0;
  std::shared_ptr<int> browser_lifetime_;
  int32_t active_browser_tab_ = 0;
  bool browser_fullscreen_ = false;
  LONG_PTR browser_windowed_style_ = 0;
  WINDOWPLACEMENT browser_windowed_placement_{sizeof(WINDOWPLACEMENT)};
  bool bookmarks_bar_visible_ = false;
  int quick_transfer_right_ = 0;
  int quick_transfer_top_ = 0;
  bool quick_transfer_drop_ = false;
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> browser_channel_;
  bool flutter_first_frame_ready_ = false;
  std::vector<std::string> pending_external_urls_;
  std::vector<std::string> pending_partial_files_;

  // The project to run.
  flutter::DartProject project_;
  const bool start_maximized_;
  const bool private_window_;
  CefRefPtr<CefRequestContext> private_context_;
  CefRefPtr<CefBrowser> bergamot_browser_;
  CefRefPtr<CefRegistration> bergamot_registration_;
  bool bergamot_opening_ = false;
  ULONGLONG flutter_controller_start_tick_ = 0;
  ULONGLONG flutter_controller_ready_tick_ = 0;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;
  std::shared_ptr<QuarkLoginWindow> quark_login_;
  std::shared_ptr<DouyinWebView> douyin_;
  std::string douyin_request_id_;
  HANDLE ed2k_job_ = nullptr;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
