#include "browser_host.h"

#include "../../native/cef_favicon_download.h"
#include "../../native/cef_tab_media.h"
#include "../../native/cef_tab_screenshot.h"
#include "../../native/cef_web_popup.h"
#include "../../native/cef_page_translation.h"
#include "../../native/cef_extension_urls.h"
#include "browser_device_preview.h"
#include "cef_devtools_client.h"
#include "web_video_controls.h"
#include "include/cef_client.h"
#include "include/cef_command_ids.h"
#include "include/cef_navigation_entry.h"
#include "include/cef_parser.h"
#include "include/cef_request_context.h"

#include <gdk/gdkx.h>
#include <glib/gstdio.h>
#include <X11/Xlib.h>
#include <X11/Xutil.h>
#include <X11/extensions/shape.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <limits>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

namespace {

bool WebUrl(const std::string& address) {
  CefURLParts parts;
  if (!CefParseURL(address, parts)) return false;
  const auto scheme = CefString(&parts.scheme).ToString();
  return (scheme == "http" || scheme == "https") && parts.host.length != 0 &&
         parts.username.length == 0 && parts.password.length == 0;
}

bool PageUrl(const std::string& address) {
  constexpr std::string_view source = "view-source:";
  return address.starts_with(source) ? WebUrl(address.substr(source.size())) : WebUrl(address);
}

void Put(FlValue* map, const char* key, std::string value) {
  fl_value_set_string_take(map, key, fl_value_new_string(value.c_str()));
}

void Put(FlValue* map, const char* key, int value) {
  fl_value_set_string_take(map, key, fl_value_new_int(value));
}

void Put(FlValue* map, const char* key, bool value) {
  fl_value_set_string_take(map, key, fl_value_new_bool(value));
}

void Put(FlValue* map, const char* key, double value) {
  fl_value_set_string_take(map, key, fl_value_new_float(value));
}

FlValue* Value(FlValue* map, const char* key) {
  return map && fl_value_get_type(map) == FL_VALUE_TYPE_MAP
      ? fl_value_lookup_string(map, key) : nullptr;
}

int Integer(FlValue* map, const char* key, int default_value = 0) {
  auto* value = Value(map, key);
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_INT
      ? fl_value_get_int(value) : default_value;
}

double Number(FlValue* map, const char* key) {
  auto* value = Value(map, key);
  if (value && fl_value_get_type(value) == FL_VALUE_TYPE_FLOAT) return fl_value_get_float(value);
  return Integer(map, key);
}

std::optional<bool> Boolean(FlValue* map, const char* key) {
  auto* value = Value(map, key);
  if (value && fl_value_get_type(value) == FL_VALUE_TYPE_BOOL) return fl_value_get_bool(value);
  return std::nullopt;
}

std::string String(FlValue* map, const char* key) {
  auto* value = Value(map, key);
  return value && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
      ? fl_value_get_string(value) : "";
}

void Respond(FlMethodCall* call, FlValue* result = nullptr) {
  g_autoptr(FlValue) value = result;
  fl_method_call_respond_success(call, value, nullptr);
}

FlValue* TransferPathsFromUris(gchar** uris) {
  auto* paths = fl_value_new_list();
  for (size_t i = 0; uris && uris[i] && i < 5000; ++i) {
    g_autofree gchar* host = nullptr;
    g_autofree gchar* path = g_filename_from_uri(uris[i], &host, nullptr);
    if (!path || (host && g_ascii_strcasecmp(host, "localhost") != 0)) continue;
    g_autofree gchar* name = g_filename_to_utf8(path, -1, nullptr, nullptr, nullptr);
    if (name) fl_value_append_take(paths, fl_value_new_string(name));
  }
  return paths;
}

class Surface;

struct TabRoute {
  Surface* surface;
  int id;
};

class TabBrowserApp final : public CefApp, public CefRenderProcessHandler {
 public:
  CefRefPtr<CefRenderProcessHandler> GetRenderProcessHandler() override { return this; }

  void OnBrowserCreated(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefDictionaryValue> extra) override {
    if (extra && extra->GetBool(lightly::kTabMediaOption)) {
      media_browsers_.insert(browser->GetIdentifier());
    }
  }

  void OnBrowserDestroyed(CefRefPtr<CefBrowser> browser) override {
    media_browsers_.erase(browser->GetIdentifier());
  }

  void OnContextCreated(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                        CefRefPtr<CefV8Context> context) override {
    if (media_browsers_.contains(browser->GetIdentifier())) {
      lightly::InstallTabMedia(frame, context);
    }
  }

 private:
  std::set<int> media_browsers_;
  IMPLEMENT_REFCOUNTING(TabBrowserApp);
};

Surface* download_surface = nullptr;
CefWindowHandle staging_window = kNullWindowHandle;

CefWindowHandle BrowserStagingWindow() {
  if (staging_window != kNullWindowHandle) return staging_window;
  auto* display = cef_get_xdisplay();
  if (!display) return kNullWindowHandle;
  // Keep the parent unmapped so the window manager never sees a browser
  // window as a top-level client while it waits to be embedded.
  staging_window = XCreateSimpleWindow(display, DefaultRootWindow(display),
                                       0, 0, 1, 1, 0, 0, 0);
  // CEF issues XCB requests on the shared connection, bypassing Xlib's buffer.
  XFlush(display);
  return staging_window;
}

enum class DevToolsDock { right, bottom, left, window };

const char* DockName(DevToolsDock dock) {
  switch (dock) {
    case DevToolsDock::left: return "left";
    case DevToolsDock::bottom: return "bottom";
    case DevToolsDock::window: return "window";
    case DevToolsDock::right: return "right";
  }
  return "right";
}

DevToolsDock ReadDevToolsDock() {
  g_autofree gchar* path = g_build_filename(g_get_user_data_dir(), "ClearDownload",
                                           "devtools-dock", nullptr);
  g_autofree gchar* contents = nullptr;
  if (g_file_get_contents(path, &contents, nullptr, nullptr)) {
    const std::string_view dock(contents);
    if (dock == "left") return DevToolsDock::left;
    if (dock == "bottom") return DevToolsDock::bottom;
    if (dock == "window") return DevToolsDock::window;
  }
  return DevToolsDock::right;
}

constexpr int kInspectElement = MENU_ID_USER_FIRST;

class Client final : public CefClient,
                     public CefLifeSpanHandler,
                     public CefLoadHandler,
                     public CefDisplayHandler,
                     public CefDownloadHandler,
                     public CefKeyboardHandler,
                     public CefContextMenuHandler,
                     public CefFrameHandler,
                     public CefFocusHandler,
                     public CefRequestHandler {
 public:
  explicit Client(std::shared_ptr<TabRoute> route) : route_(std::move(route)) {}
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
  CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override { return this; }
  CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override { return this; }
  CefRefPtr<CefFrameHandler> GetFrameHandler() override { return this; }
  CefRefPtr<CefFocusHandler> GetFocusHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override;
  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override;
  void OnAddressChange(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame,
                       const CefString&) override;
  void OnTitleChange(CefRefPtr<CefBrowser>, const CefString& title) override;
  void OnLoadingStateChange(CefRefPtr<CefBrowser>, bool loading, bool, bool) override;
  void OnLoadingProgressChange(CefRefPtr<CefBrowser>, double progress) override;
  void OnLoadStart(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, TransitionType) override;
  void OnLoadEnd(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, int status) override;
  void OnFrameDetached(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame) override;
  void OnGotFocus(CefRefPtr<CefBrowser>) override;
  void OnFaviconURLChange(CefRefPtr<CefBrowser> browser,
                          const std::vector<CefString>& urls) override;
  bool OnProcessMessageReceived(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame,
                                CefProcessId source,
                                CefRefPtr<CefProcessMessage> message) override;
  void OnLoadError(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame,
                   ErrorCode code, const CefString&, const CefString& url) override;
  void OnFullscreenModeChange(CefRefPtr<CefBrowser>, bool fullscreen) override;
  void OnBeforeDevToolsPopup(CefRefPtr<CefBrowser>, CefWindowInfo& info,
                             CefRefPtr<CefClient>& client, CefBrowserSettings&,
                             CefRefPtr<CefDictionaryValue>&, bool*) override;
  bool OnPreKeyEvent(CefRefPtr<CefBrowser>, const CefKeyEvent& event,
                     CefEventHandle, bool*) override;
  void OnBeforeContextMenu(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
                           CefRefPtr<CefContextMenuParams>,
                           CefRefPtr<CefMenuModel> menu) override;
  bool OnContextMenuCommand(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
                            CefRefPtr<CefContextMenuParams> params, int command,
                            EventFlags) override;
  bool OnOpenURLFromTab(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
                        const CefString& url, cef_window_open_disposition_t disposition,
                        bool user_gesture) override;
  bool OnBeforeBrowse(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame,
                      CefRefPtr<CefRequest> request, bool, bool) override;
  bool OnBeforePopup(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, int,
                     const CefString& url, const CefString&,
                     cef_window_open_disposition_t disposition, bool user_gesture,
                     const CefPopupFeatures&, CefWindowInfo&, CefRefPtr<CefClient>&,
                     CefBrowserSettings&, CefRefPtr<CefDictionaryValue>&,
                     bool*) override;
  bool OnBeforeDownload(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem> item,
                        const CefString& name,
                        CefRefPtr<CefBeforeDownloadCallback>) override;

 private:
  void UpdateMedia(CefRefPtr<CefFrame> frame, bool playing);

  std::shared_ptr<TabRoute> route_;
  CefRefPtr<lightly::WebPopupClient> web_popups_;
  std::set<std::string> playing_frames_;
  unsigned favicon_request_ = 0;
  IMPLEMENT_REFCOUNTING(Client);
};

class Surface {
 public:
  Surface(GtkWindow* window, FlView* view, bool downloads, bool private_window)
      : window_(window), view_(view), private_window_(private_window),
        engine_(FL_ENGINE(g_object_ref(fl_view_get_engine(view)))) {
    if (downloads) download_surface = this;
    if (private_window) {
      context_ = CefRequestContext::CreateContext(CefRequestContextSettings(), nullptr);
    }
    auto* messenger = fl_engine_get_binary_messenger(engine_);
    g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
    channel_ = fl_method_channel_new(messenger, "clear_download/browser",
                                     FL_METHOD_CODEC(codec));
    fl_method_channel_set_method_call_handler(channel_, Handle, this, nullptr);
    file_channel_ = fl_method_channel_new(messenger, "clear_download/linux_files",
                                          FL_METHOD_CODEC(codec));
    fl_method_channel_set_method_call_handler(file_channel_, HandleFile, this, nullptr);
    g_signal_connect(view_, "drag-motion", G_CALLBACK(+[](
        GtkWidget*, GdkDragContext* drag, int x, int y, guint time,
        gpointer data) -> gboolean {
      const bool allowed = static_cast<Surface*>(data)->IsQuickTransferDrop(x, y);
      gdk_drag_status(drag, allowed ? GDK_ACTION_COPY : static_cast<GdkDragAction>(0), time);
      return TRUE;
    }), this);
    g_signal_connect(view_, "drag-data-received", G_CALLBACK(+[](
        GtkWidget*, GdkDragContext* drag, int x, int y, GtkSelectionData* selection,
        guint, guint time, gpointer data) {
      auto* self = static_cast<Surface*>(data);
      g_autoptr(FlValue) paths = nullptr;
      if (self->IsQuickTransferDrop(x, y)) {
        g_auto(GStrv) uris = gtk_selection_data_get_uris(selection);
        paths = TransferPathsFromUris(uris);
      }
      const bool accepted = paths && fl_value_get_length(paths) > 0;
      if (accepted) self->Send("quickTransferDrop", paths);
      gtk_drag_finish(drag, accepted, FALSE, time);
    }), this);
    g_signal_connect(window, "size-allocate", G_CALLBACK(+[](
        GtkWidget*, GtkAllocation*, gpointer data) {
      static_cast<Surface*>(data)->Layout();
    }), this);
    g_signal_connect_after(window, "map", G_CALLBACK(+[](
        GtkWidget*, gpointer data) {
      static_cast<Surface*>(data)->Layout();
    }), this);
    g_signal_connect(window, "delete-event", G_CALLBACK(+[](
        GtkWidget*, GdkEvent*, gpointer data) -> gboolean {
      static_cast<Surface*>(data)->RequestWindowClose();
      return TRUE;
    }), this);
    g_signal_connect(window, "destroy", G_CALLBACK(+[](
        GtkWidget*, gpointer data) {
      auto* self = static_cast<Surface*>(data);
      self->DestroyMenuInput();
      self->window_ = nullptr;
      self->Close();
      if (self->file_channel_) {
        fl_method_channel_set_method_call_handler(self->file_channel_, nullptr, nullptr, nullptr);
        g_clear_object(&self->file_channel_);
      }
      if (self->channel_) {
        fl_method_channel_set_method_call_handler(self->channel_, nullptr, nullptr, nullptr);
        g_clear_object(&self->channel_);
      }
      self->ReleaseEngineWhenIdle();
    }), this);
    g_signal_connect(window, "button-press-event", G_CALLBACK(+[](
        GtkWidget*, GdkEventButton* event, gpointer data) -> gboolean {
      auto* self = static_cast<Surface*>(data);
      return event->window == self->menu_input_ && event->button <= Button3 &&
             self->DismissMenu(self->selected_);
    }), this);
    g_signal_connect(window, "window-state-event", G_CALLBACK(+[](
        GtkWidget*, GdkEventWindowState* event, gpointer data) -> gboolean {
      g_autoptr(FlValue) state =
          fl_value_new_bool((event->new_window_state & GDK_WINDOW_STATE_MAXIMIZED) != 0);
      static_cast<Surface*>(data)->Send("windowState", state);
      return FALSE;
    }), this);
  }

  ~Surface() {
    window_lifetime_.reset();
    if (window_update_source_) g_source_remove(window_update_source_);
    if (window_destroy_source_) g_source_remove(window_destroy_source_);
    if (engine_release_source_) g_source_remove(engine_release_source_);
    g_clear_object(&file_channel_);
    g_clear_object(&channel_);
    g_clear_object(&engine_);
  }

  void Ready(int id, CefRefPtr<CefBrowser> browser) {
    auto it = tabs_.find(id);
    if (it == tabs_.end()) {
      browser->GetHost()->CloseBrowser(true);
      return;
    }
    auto& tab = it->second;
    tab.browser = browser;
    if (closing_ || tab.closing) {
      tab.close_sent = true;
      browser->GetHost()->CloseBrowser(true);
      return;
    }
    UpdateWindowAfterCallback();
    browser->GetMainFrame()->LoadURL(tab.url);
  }

  void Closed(int id) {
    if (devtools_tab_ == id) CloseDevTools();
    if (const auto it = tabs_.find(id); it != tabs_.end()) {
      if (!it->second.closing) {
        g_autoptr(FlValue) closed = fl_value_new_int(id);
        Send("tabClosed", closed);
      }
      tabs_.erase(it);
    }
    if (closing_ && CanDestroy()) UpdateWindowAfterCallback();
  }

  void Publish(int id, double progress = -1) {
    if (closing_) return;
    g_autoptr(FlValue) state = State(id, progress);
    if (state) Send("state", state);
  }

  bool AllowsPageUrl(const std::string& url) const {
    return PageUrl(url) ||
           (!private_window_ && lightly::IsExtensionManagementUrl(url));
  }

  void Address(int id, std::string url) {
    auto it = tabs_.find(id);
    if (it == tabs_.end() || !AllowsPageUrl(url)) return;
    auto& tab = it->second;
    if (tab.url != url) ResetTabImages(tab);
    tab.url = std::move(url);
    tab.failed = false;
    Publish(id);
  }

  void Title(int id, const CefString& title) {
    auto it = tabs_.find(id);
    if (it == tabs_.end()) return;
    it->second.title = title.ToString();
    Publish(id);
  }

  void Error(int id, int code, const CefString& url) {
    auto it = tabs_.find(id);
    if (it == tabs_.end() || code == ERR_ABORTED) return;
    it->second.url = url.ToString();
    it->second.failed = true;
    it->second.error = code;
    if (id == selected_) preview_region_.reset();
    Layout();
    Publish(id);
  }

  void Fullscreen(int id, bool enabled) {
    if (!window_ || id != selected_ || fullscreen_ == enabled) return;
    fullscreen_ = enabled;
    preview_region_.reset();
    if (enabled) gtk_window_fullscreen(window_);
    else gtk_window_unfullscreen(window_);
    Layout();
  }

  void OpenLink(const std::string& url, cef_window_open_disposition_t disposition) {
    if (!WebUrl(url)) return;
    if (disposition == CEF_WOD_NEW_WINDOW || disposition == CEF_WOD_NEW_POPUP ||
        disposition == CEF_WOD_OFF_THE_RECORD) {
      OpenBrowserWindow(url, private_window_ || disposition == CEF_WOD_OFF_THE_RECORD);
      return;
    }
    g_autoptr(FlValue) request = fl_value_new_map();
    Put(request, "url", url);
    Put(request, "background", disposition == CEF_WOD_NEW_BACKGROUND_TAB);
    Send("openWebLink", request);
  }

  bool DismissMenu(int id) {
    if (id != selected_ || menu_regions_.empty()) return false;
    Send("dismissBookmarkMenus", nullptr);
    return true;
  }

  void Download(const std::string& url, const std::string& name) {
    if (download_surface) download_surface->downloads_.emplace_back(url, name);
  }

  void ShowViewSource(int id, const std::string& url) {
    if (selected_ != id || !WebUrl(url)) return;
    g_autoptr(FlValue) address = fl_value_new_string(("view-source:" + url).c_str());
    Send("viewSource", address);
  }

  void Audio(int id, bool playing) {
    const auto it = tabs_.find(id);
    if (it == tabs_.end() || it->second.closing) return;
    it->second.playing_audio = playing;
    g_autoptr(FlValue) state = fl_value_new_map();
    Put(state, "id", id);
    Put(state, "playing", playing);
    Send("tabAudio", state);
  }

  void Favicon(int id, const std::string& url, std::string icon) {
    const auto it = tabs_.find(id);
    if (it == tabs_.end() || it->second.url != url || it->second.failed) return;
    it->second.favicon = std::move(icon);
    Publish(id);
  }

  void RequestTabPreview(int id) {
    const auto it = tabs_.find(id);
    if (it == tabs_.end()) return;
    auto& tab = it->second;
    if (!tab.browser || tab.closing || tab.failed || tab.browser->IsLoading()) return;
    const auto frame = tab.browser->GetMainFrame();
    if (!frame || !frame->IsValid() || !PageUrl(frame->GetURL().ToString())) return;
    const auto now = g_get_monotonic_time();
    if (tab.preview_requested && now - tab.preview_requested < G_TIME_SPAN_SECOND) return;
    tab.preview_requested = now;
    const auto url = tab.url;
    const auto browser_id = tab.browser->GetIdentifier();
    tab.preview_registration = lightly::TabScreenshotObserver::Capture(tab.browser->GetHost(), 45,
        [route = tab.route, url, browser_id](std::string image) {
          auto* owner = route->surface;
          if (owner->closing_ || image.empty()) return;
          const auto it = owner->tabs_.find(route->id);
          if (it == owner->tabs_.end()) return;
          auto& current = it->second;
          if (!current.browser || current.browser->GetIdentifier() != browser_id ||
              current.url != url || current.failed || current.closing) return;
          current.preview_image = std::move(image);
        });
  }

  void BeginShutdown() { Close(); }

  bool HasOpenSurface() const { return window_ || engine_ || !CanDestroy(); }

  bool CanOpenDevTools(int id) const {
    const auto it = tabs_.find(id);
    return !closing_ && id == selected_ && it != tabs_.end() && it->second.browser &&
           !it->second.closing && !it->second.failed;
  }

  void TabShortcut(int id, int key) {
    if (!CanOpenDevTools(id)) return;
    g_autoptr(FlValue) value = fl_value_new_int(key);
    Send("shortcut", value);
  }

  bool RunPageCommand(int id, int command, bool repeat = false) {
    if (!CanOpenDevTools(id)) return false;
    const auto browser = tabs_.at(id).browser;
    if (command == IDC_VIEW_SOURCE) {
      if (!repeat) {
        const auto frame = browser->GetMainFrame();
        if (frame) ShowViewSource(id, frame->GetURL().ToString());
      }
      return true;
    }
    const auto host = browser->GetHost();
    if (!host->CanExecuteChromeCommand(command)) return false;
    if (!repeat) host->ExecuteChromeCommand(command, CEF_WOD_CURRENT_TAB);
    return true;
  }

  void ConfigureDevTools(int id, CefWindowInfo& info, CefRefPtr<CefClient>& client) {
    if (!CanOpenDevTools(id)) return;
    const auto staging = BrowserStagingWindow();
    if (!staging || (devtools_tab_ == id && info.parent_window == staging && client)) return;
    CloseDevTools();
    const auto generation = ++devtools_generation_;
    devtools_tab_ = id;
    info.SetAsChild(staging, CefRect(0, 0, 1, 1));
    client = new CefDevToolsClient(
        [this, generation](CefRefPtr<CefBrowser> tools, bool created) {
          if (created) {
            devtools_instances_.insert(tools->GetIdentifier());
          } else {
            devtools_instances_.erase(tools->GetIdentifier());
          }
          UpdateWindowAfterCallback();
          if (generation != devtools_generation_) {
            if (created) tools->GetHost()->CloseBrowser(true);
            return false;
          }
          devtools_browser_ = created ? tools : nullptr;
          if (!created) {
            devtools_tab_ = -1;
            devtools_embedded_parent_ = kNullWindowHandle;
            devtools_ready_ = false;
            if (devtools_window_) gtk_widget_hide(GTK_WIDGET(devtools_window_));
          }
          SendDevToolsState();
          return created;
        },
        [this, id, generation](const std::string& command) {
          if (generation != devtools_generation_ || !CanOpenDevTools(id)) return;
          if (command == "shortcut") return TabShortcut(id, kDevToolsShortcut);
          if (command == "ready") {
            devtools_ready_ = true;
            SendDevToolsState();
          } else if (devtools_ready_) {
            if (command == "close") {
              CloseDevTools();
              Layout();
            } else if (command == "deviceToggle") {
              auto& tab = tabs_.at(id);
              SetMobilePreview(tab, !tab.device.enabled);
            } else if (command == "left") {
              SetDevToolsDock(DevToolsDock::left);
            } else if (command == "bottom") {
              SetDevToolsDock(DevToolsDock::bottom);
            } else if (command == "window") {
              SetDevToolsDock(DevToolsDock::window);
            } else if (command == "right") {
              SetDevToolsDock(DevToolsDock::right);
            }
          }
        });
  }

  void OpenDevTools(int id, const CefPoint& point = CefPoint()) {
    if (!CanOpenDevTools(id)) return;
    const auto host = tabs_.at(id).browser->GetHost();
    CefWindowInfo info;
    CefRefPtr<CefClient> client;
    if (devtools_tab_ != id) ConfigureDevTools(id, info, client);
    host->ShowDevTools(info, client, CefBrowserSettings(), point);
  }

 private:
  struct Tab {
    CefRefPtr<CefBrowser> browser;
    std::shared_ptr<TabRoute> route;
    CefRefPtr<CefRegistration> bookmark_background_registration;
    CefRefPtr<CefRegistration> preview_registration;
    CefRefPtr<CefRegistration> translation_registration;
    CefWindowHandle embedded_parent = kNullWindowHandle;
    BrowserDevicePreview device;
    std::string url;
    std::string title;
    std::string favicon;
    std::string preview_image;
    gint64 preview_requested = 0;
    bool playing_audio = false;
    bool failed = false;
    bool closing = false;
    bool close_sent = false;
    int error = 0;
  };

  static void ResetTabImages(Tab& tab) {
    tab.favicon.clear();
    tab.preview_image.clear();
    tab.preview_requested = 0;
    tab.preview_registration = nullptr;
  }

  void OpenBrowserWindow(const std::string& url, bool private_window) {
    if (!window_ || closing_) return;
    auto* application = gtk_window_get_application(window_);
    if (!application) return;
    auto* object = G_OBJECT(application);
    // Activation reads these options synchronously when it creates the window.
    g_object_set_data(object, "lightly-secondary", GINT_TO_POINTER(1));
    g_object_set_data(object, "lightly-secondary-private", GINT_TO_POINTER(private_window));
    if (!url.empty()) {
      g_object_set_data_full(object, "lightly-secondary-url", g_strdup(url.c_str()), g_free);
    }
    g_application_activate(G_APPLICATION(application));
    g_object_set_data(object, "lightly-secondary", nullptr);
    g_object_set_data(object, "lightly-secondary-private", nullptr);
    g_object_set_data(object, "lightly-secondary-url", nullptr);
  }

  std::pair<Surface*, double> TabDropTarget(double x, double y) const;

  void ClearTabDragTarget() {
    if (auto* target = std::exchange(tab_drag_target_, nullptr)) {
      target->Send("tabDragHover", nullptr);
    }
  }

  bool MoveBrowserTab(int id, Surface& target, double x, FlValue* snapshot) {
    static int next_moved_tab = std::numeric_limits<int>::max();
    const auto requested = Boolean(snapshot, "requestedPage");
    const auto current = tabs_.find(id);
    if (id < 0 || !requested || (*requested && current == tabs_.end())) return false;
    if (current != tabs_.end()) {
      auto& tab = current->second;
      auto* target_window = target.X11Window();
      if (!target_window || !tab.browser || tab.closing || !tab.browser->IsValid()) return false;
      const auto pane = tab.browser->GetHost()->GetWindowHandle();
      if (pane == kNullWindowHandle) return false;
      auto* display = GDK_WINDOW_XDISPLAY(target_window);
      auto* gdk_display = gdk_window_get_display(target_window);
      const auto parent = GDK_WINDOW_XID(target_window);
      gdk_x11_display_error_trap_push(gdk_display);
      XUnmapWindow(display, pane);
      XReparentWindow(display, pane, parent, 0, 0);
      if (gdk_x11_display_error_trap_pop(gdk_display) != 0) {
        Layout();
        return false;
      }
      if (id == devtools_tab_) CloseDevTools();
      tab.embedded_parent = parent;
    }

    const int target_id = next_moved_tab--;
    g_autoptr(FlValue) payload = fl_value_new_map();
    for (size_t i = 0; i < fl_value_get_length(snapshot); ++i) {
      fl_value_set(payload, fl_value_get_map_key(snapshot, i), fl_value_get_map_value(snapshot, i));
    }
    Put(payload, "id", target_id);
    Put(payload, "x", x);
    if (current != tabs_.end()) {
      auto moved = tabs_.extract(current);
      moved.key() = target_id;
      auto& tab = moved.mapped();
      *tab.route = {&target, target_id};
      Put(payload, "playingAudio", tab.playing_audio);
      Put(payload, "audioMuted", tab.browser->GetHost()->IsAudioMuted());
      target.tabs_.insert(std::move(moved));
    }
    if (id == selected_) {
      selected_ = -2;
      preview_region_.reset();
      Layout();
    }
    target.Send("tabReceived", payload);
    gtk_window_present(target.window_);
    return true;
  }

  void CallTabDrag(std::string_view method, FlMethodCall* call, FlValue* args, int id) {
    if (method == "tabStripBounds") {
      tab_strip_bounds_ = {Number(args, "left"), Number(args, "top"),
                           Number(args, "right"), Number(args, "bottom")};
    } else if (method == "tabDragCancel") {
      ClearTabDragTarget();
    } else {
      const auto [target, x] = TabDropTarget(Number(args, "x"), Number(args, "y"));
      if (method == "tabDragDrop") {
        ClearTabDragTarget();
        return Respond(call, fl_value_new_bool(target && MoveBrowserTab(id, *target, x, args)));
      }
      if (tab_drag_target_ != target) ClearTabDragTarget();
      if (target) {
        tab_drag_target_ = target;
        g_autoptr(FlValue) hover = fl_value_new_map();
        Put(hover, "x", x);
        Put(hover, "pinned", Boolean(args, "pinned").value_or(false));
        target->Send("tabDragHover", hover);
      }
    }
    Respond(call);
  }

  static void Handle(FlMethodChannel*, FlMethodCall* call, gpointer user_data) {
    static_cast<Surface*>(user_data)->Call(call);
  }

  static void HandleFile(FlMethodChannel*, FlMethodCall* call, gpointer user_data) {
    auto* self = static_cast<Surface*>(user_data);
    const std::string method = fl_method_call_get_name(call);
    if (method != "folder" && method != "torrent" && method != "subtitle" && method != "pickPlaybackFile" &&
        method != "transferFolder" && method != "transferFiles") {
      fl_method_call_respond_not_implemented(call, nullptr);
      return;
    }
    if (!self->window_ || self->closing_) {
      Respond(call);
      return;
    }
    const bool folder = method == "folder" || method == "transferFolder";
    const bool subtitle = method == "subtitle";
    const bool video = method == "pickPlaybackFile";
    const bool transfer_files = method == "transferFiles";
    auto* chooser = gtk_file_chooser_native_new(
        method == "transferFolder" ? "选择文件夹" : transfer_files ? "选择要发送的文件" :
            folder ? "选择下载目录" : video ? "重新定位视频" :
            subtitle ? "打开字幕文件" : "打开种子文件", self->window_,
        folder ? GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER : GTK_FILE_CHOOSER_ACTION_OPEN,
        "选择", "取消");
    if (folder) {
      auto* args = fl_method_call_get_args(call);
      if (args && fl_value_get_type(args) == FL_VALUE_TYPE_STRING) {
        gtk_file_chooser_set_current_folder(GTK_FILE_CHOOSER(chooser),
                                            fl_value_get_string(args));
      }
    } else if (transfer_files) {
      gtk_file_chooser_set_select_multiple(GTK_FILE_CHOOSER(chooser), TRUE);
    } else {
      auto* filter = gtk_file_filter_new();
      gtk_file_filter_set_name(filter, video ? "视频文件" : subtitle ? "字幕文件" : "*.torrent");
      if (video) {
        gtk_file_filter_add_mime_type(filter, "video/*");
      } else if (subtitle) {
        for (const char* pattern : {"*.srt", "*.ass", "*.ssa", "*.vtt"}) {
          gtk_file_filter_add_pattern(filter, pattern);
        }
      } else {
        gtk_file_filter_add_pattern(filter, "*.torrent");
      }
      gtk_file_chooser_add_filter(GTK_FILE_CHOOSER(chooser), filter);
    }
    gtk_native_dialog_set_modal(GTK_NATIVE_DIALOG(chooser), TRUE);
    g_signal_connect(chooser, "response", G_CALLBACK(+[](
        GtkNativeDialog* dialog, int response, gpointer data) {
      auto* call = FL_METHOD_CALL(data);
      auto* chooser = GTK_FILE_CHOOSER(dialog);
      if (response != GTK_RESPONSE_ACCEPT) {
        Respond(call);
      } else if (gtk_file_chooser_get_select_multiple(chooser)) {
        auto* names = gtk_file_chooser_get_filenames(chooser);
        auto* paths = fl_value_new_list();
        for (auto* item = names; item; item = item->next) {
          g_autofree gchar* path = g_filename_to_utf8(static_cast<const gchar*>(item->data),
                                                     -1, nullptr, nullptr, nullptr);
          if (path) fl_value_append_take(paths, fl_value_new_string(path));
        }
        g_slist_free_full(names, g_free);
        Respond(call, paths);
      } else {
        g_autofree gchar* path = gtk_file_chooser_get_filename(chooser);
        Respond(call, path ? fl_value_new_string(path) : nullptr);
      }
      g_object_unref(call);
      g_object_unref(dialog);
    }), g_object_ref(call));
    gtk_native_dialog_show(GTK_NATIVE_DIALOG(chooser));
  }

  void Send(const char* method, FlValue* args) {
    if (!closing_) {
      fl_method_channel_invoke_method(channel_, method, args, nullptr, nullptr, nullptr);
    }
  }

  bool IsQuickTransferDrop(int x, int y) const {
    return quick_transfer_drop_ && !fullscreen_ && window_ &&
           x >= gtk_widget_get_allocated_width(GTK_WIDGET(view_)) - quick_transfer_right_ &&
           y >= quick_transfer_top_;
  }

  FlValue* State(int id, double progress) {
    auto it = tabs_.find(id);
    if (it == tabs_.end() || !it->second.browser || it->second.closing) return nullptr;
    const auto& tab = it->second;
    auto* state = fl_value_new_map();
    Put(state, "id", id);
    Put(state, "url", tab.url);
    Put(state, "title", tab.title);
    Put(state, "back", tab.browser->CanGoBack());
    Put(state, "forward", tab.browser->CanGoForward());
    Put(state, "loading", !tab.failed && tab.browser->IsLoading());
    Put(state, "failed", tab.failed);
    Put(state, "errorCode", tab.error);
    if (!tab.favicon.empty()) Put(state, "favicon", tab.favicon);
    if (!tab.failed && progress >= 0) {
      fl_value_set_string_take(state, "progress", fl_value_new_float(progress));
    }
    return state;
  }

  void Close() {
    if (closing_) return;
    closing_ = true;
    ClearTabDragTarget();
    if (download_surface == this) download_surface = nullptr;
    CloseDevTools();
    if (window_ && gtk_widget_get_mapped(GTK_WIDGET(window_))) {
      // Unmap before destroying the Flutter view. The Linux embedder can
      // still present a frame on its raster thread after the last GTK draw.
      gtk_widget_hide(GTK_WIDGET(window_));
      window_destroy_after_ = g_get_monotonic_time() + 200 * G_TIME_SPAN_MILLISECOND;
    }
    for (auto& entry : tabs_) entry.second.closing = true;
    UpdateWindowAfterCallback();
  }

  void RequestWindowClose() {
    if (closing_ || close_requested_) return;
    close_requested_ = true;
    struct Request {
      Surface* surface;
      std::weak_ptr<int> lifetime;
    };
    // Flutter's default delete handler quits the whole GTK application. Ask
    // this window to save first, then close it after this method reply arrives.
    fl_method_channel_invoke_method(channel_, "prepareWindowClose", nullptr, nullptr,
        +[](GObject* channel, GAsyncResult* result, gpointer data) {
          std::unique_ptr<Request> request(static_cast<Request*>(data));
          g_autoptr(FlMethodResponse) response = fl_method_channel_invoke_method_finish(
              FL_METHOD_CHANNEL(channel), result, nullptr);
          if (!request->lifetime.expired()) request->surface->Close();
        }, new Request{this, window_lifetime_});
  }

  void CloseRequestedTabs() {
    // Let CEF finish detaching the DevTools frontend before closing its target.
    if (!devtools_instances_.empty()) return;
    std::vector<CefRefPtr<CefBrowser>> browsers;
    for (auto& [id, tab] : tabs_) {
      if (!tab.closing || !tab.browser || tab.close_sent) continue;
      tab.close_sent = true;
      browsers.push_back(tab.browser);
    }
    for (auto& browser : browsers) browser->GetHost()->CloseBrowser(true);
  }

  bool CanDestroy() const { return tabs_.empty() && devtools_instances_.empty(); }

  void Destroy() {
    DestroyMenuInput();
    if (devtools_window_) gtk_widget_destroy(GTK_WIDGET(devtools_window_));
    auto* window = std::exchange(window_, nullptr);
    if (window) gtk_widget_destroy(GTK_WIDGET(window));
  }

  void DestroyAfterLastFrame() {
    const auto remaining = window_destroy_after_ - g_get_monotonic_time();
    if (remaining <= 0) {
      if (window_destroy_source_) {
        g_source_remove(window_destroy_source_);
        window_destroy_source_ = 0;
      }
      Destroy();
      return;
    }
    if (window_destroy_source_) return;
    window_destroy_source_ = g_timeout_add_full(G_PRIORITY_LOW,
        (remaining + G_TIME_SPAN_MILLISECOND - 1) / G_TIME_SPAN_MILLISECOND,
        +[](gpointer data) -> gboolean {
          auto* self = static_cast<Surface*>(data);
          self->window_destroy_source_ = 0;
          self->UpdateWindowAfterCallback();
          return G_SOURCE_REMOVE;
        }, this, nullptr);
  }

  void ReleaseEngineWhenIdle() {
    if (!engine_ || engine_release_source_) return;
    // Keep the engine alive until the GTK loop has returned from any Flutter
    // task that still holds the platform task runner lock.
    engine_release_source_ = g_idle_add_full(G_PRIORITY_LOW, +[](gpointer data) -> gboolean {
      auto* self = static_cast<Surface*>(data);
      self->engine_release_source_ = 0;
      g_clear_object(&self->engine_);
      return G_SOURCE_REMOVE;
    }, this, nullptr);
  }

  void UpdateWindowAfterCallback() {
    if (window_update_source_) return;
    // Finish CEF's native window operations before updating or destroying the
    // GTK parent on its separate X11 connection.
    window_update_source_ = g_idle_add(+[](gpointer data) -> gboolean {
      auto* self = static_cast<Surface*>(data);
      self->window_update_source_ = 0;
      self->CloseRequestedTabs();
      if (self->closing_ && self->CanDestroy()) {
        self->DestroyAfterLastFrame();
      } else {
        self->Layout();
      }
      return G_SOURCE_REMOVE;
    }, this);
  }

  GdkWindow* X11Window() const {
    auto* parent = window_ ? gtk_widget_get_window(GTK_WIDGET(window_)) : nullptr;
    return parent && GDK_IS_X11_WINDOW(parent) ? parent : nullptr;
  }

  void SendDevToolsState() {
    g_autoptr(FlValue) state = fl_value_new_map();
    Put(state, "id", devtools_browser_ ? devtools_tab_ : -1);
    Send("devtoolsState", state);
    if (!devtools_browser_ || !devtools_ready_) return;
    const auto it = tabs_.find(devtools_tab_);
    const auto* mode = it == tabs_.end() ? "desktop" : it->second.device.Mode();
    EvaluateDevToolsFrontend(devtools_browser_,
        std::string("globalThis.clearDownloadDockSide = '") + DockName(devtools_dock_) +
        "'; globalThis.clearDownloadDeviceMode = '" + mode +
        "'; globalThis.clearDownloadSyncDeviceToolbar?.();");
  }

  void CloseDevTools() {
    if (devtools_tab_ < 0) return;
    ++devtools_generation_;
    const auto id = std::exchange(devtools_tab_, -1);
    devtools_ready_ = false;
    auto tools = std::exchange(devtools_browser_, nullptr);
    if (tools) {
      if (auto* window = X11Window()) {
        const auto child = tools->GetHost()->GetWindowHandle();
        if (child != kNullWindowHandle) {
          auto* display = GDK_WINDOW_XDISPLAY(window);
          auto* gdk_display = gdk_window_get_display(window);
          gdk_x11_display_error_trap_push(gdk_display);
          XUnmapWindow(display, child);
          gdk_x11_display_error_trap_pop_ignored(gdk_display);
        }
      }
    }
    if (const auto it = tabs_.find(id); it != tabs_.end() && it->second.browser &&
        it->second.browser->IsValid()) {
      it->second.browser->GetHost()->CloseDevTools();
    } else if (tools) {
      tools->GetHost()->CloseBrowser(true);
    }
    devtools_embedded_parent_ = kNullWindowHandle;
    if (devtools_window_) gtk_widget_hide(GTK_WIDGET(devtools_window_));
    SendDevToolsState();
  }

  void SetDevToolsDock(DevToolsDock dock) {
    if (devtools_dock_ == dock) return;
    devtools_dock_ = dock;
    if (dock != DevToolsDock::window && devtools_window_) {
      gtk_widget_hide(GTK_WIDGET(devtools_window_));
    }
    g_autofree gchar* path = g_build_filename(g_get_user_data_dir(), "ClearDownload",
                                             "devtools-dock", nullptr);
    g_file_set_contents(path, DockName(dock), -1, nullptr);
    SendDevToolsState();
    Layout();
  }

  void SetMobilePreview(Tab& tab, bool enabled) {
    tab.device.enabled = enabled;
    tab.device.ApplyMode(tab.browser->GetHost());
    g_autoptr(FlValue) state = fl_value_new_map();
    Put(state, "id", selected_);
    Put(state, "enabled", enabled);
    Put(state, "width", tab.device.width);
    Put(state, "height", tab.device.height);
    Send("mobilePreviewState", state);
    SendDevToolsState();
    Layout();
  }

  void SetVideoFullscreen(Window child, bool enabled) {
    if (enabled) {
      if (fullscreen_video_ == child) return;
      fullscreen_video_ = child;
      gtk_window_fullscreen(window_);
    } else if (fullscreen_video_ == child) {
      fullscreen_video_ = None;
      gtk_window_unfullscreen(window_);
    }
  }

  void CallVideo(std::string_view method, FlMethodCall* call, FlValue* args) {
    auto* parent = X11Window();
    if (!parent) return Respond(call);
    auto* gdk_display = gdk_window_get_display(parent);
    auto* display = GDK_WINDOW_XDISPLAY(parent);
    if (method == "openVideoSurface") {
      auto* screen = gdk_x11_screen_get_xscreen(gdk_window_get_screen(parent));
      const auto child = XCreateSimpleWindow(display, GDK_WINDOW_XID(parent),
          0, 0, 2, 2, 0, 0, BlackPixelOfScreen(screen));
      // Keep input on the Flutter surface, including over mpv's child window.
      XShapeCombineRectangles(display, child, ShapeInput, 0, 0, nullptr, 0,
                              ShapeSet, Unsorted);
      video_windows_.insert(child);
      XSync(display, False);
      return Respond(call, fl_value_new_int(child));
    }

    const auto child = static_cast<Window>(Integer(args, "window"));
    if (!video_windows_.contains(child)) return Respond(call);
    gdk_x11_display_error_trap_push(gdk_display);
    if (method == "closeVideoSurface") {
      SetVideoFullscreen(child, false);
      XDestroyWindow(display, child);
      video_windows_.erase(child);
    } else if (method == "setVideoFullscreen") {
      auto* enabled = Value(args, "enabled");
      SetVideoFullscreen(child, enabled && fl_value_get_type(enabled) == FL_VALUE_TYPE_BOOL &&
                                  fl_value_get_bool(enabled));
    } else {
      const int width = std::clamp(Integer(args, "width"), 0, 32767);
      const int height = std::clamp(Integer(args, "height"), 0, 32767);
      if (!width || !height) {
        XUnmapWindow(display, child);
      } else {
        XMoveResizeWindow(display, child, Integer(args, "x"), Integer(args, "y"),
                          width, height);
        const int visible_height = height - std::clamp(Integer(args, "clipBottom"), 0, height);
        XRectangle bounds{0, 0, static_cast<unsigned short>(width),
                                static_cast<unsigned short>(visible_height)};
        XShapeCombineRectangles(display, child, ShapeBounding, 0, 0, &bounds, 1,
                                ShapeSet, Unsorted);
        const int x1 = std::clamp(Integer(args, "popupX1"), 0, width);
        const int x2 = std::clamp(Integer(args, "popupX2"), x1, width);
        const int y1 = std::clamp(Integer(args, "popupY1"), 0, visible_height);
        const int y2 = std::clamp(Integer(args, "popupY2"), y1, visible_height);
        if (x1 < x2 && y1 < y2) {
          XRectangle popup{static_cast<short>(x1), static_cast<short>(y1),
                           static_cast<unsigned short>(x2 - x1),
                           static_cast<unsigned short>(y2 - y1)};
          XShapeCombineRectangles(display, child, ShapeBounding, 0, 0, &popup, 1,
                                  ShapeSubtract, Unsorted);
        }
        XMapRaised(display, child);
      }
    }
    XFlush(display);
    gdk_x11_display_error_trap_pop_ignored(gdk_display);
    Respond(call);
  }

  void PlacePane(GdkWindow* window, CefWindowHandle child, CefWindowHandle& embedded_parent,
                 const CefRect& bounds, bool clip_menus, int scale) {
    if (child == kNullWindowHandle) return;
    auto* display = GDK_WINDOW_XDISPLAY(window);
    if (bounds.IsEmpty()) {
      XUnmapWindow(display, child);
      return;
    }
    const auto parent = GDK_WINDOW_XID(window);
    if (embedded_parent != parent) {
      auto* gdk_display = gdk_window_get_display(window);
      gdk_x11_display_error_trap_push(gdk_display);
      XReparentWindow(display, child, parent, bounds.x, bounds.y);
      if (gdk_x11_display_error_trap_pop(gdk_display) != 0) return;
      embedded_parent = parent;
    }
    XMoveResizeWindow(display, child, bounds.x, bounds.y, bounds.width, bounds.height);
    XShapeCombineMask(display, child, ShapeBounding, 0, 0, None, ShapeSet);
    if (clip_menus) {
      SubtractMenuRegions(display, child, bounds, scale);
      if (preview_region_) {
        const auto& region = *preview_region_;
        const int width = (region[2] - region[0]) * scale;
        const int height = (region[3] - region[1]) * scale;
        const int radius = std::min({14 * scale, width / 2, height / 2});
        Region rounded = XCreateRegion();
        const auto add = [&](int x, int y, int w, int h) {
          if (w <= 0 || h <= 0) return;
          XRectangle strip{static_cast<short>(x), static_cast<short>(y),
                           static_cast<unsigned short>(w), static_cast<unsigned short>(h)};
          XUnionRectWithRegion(&strip, rounded, rounded);
        };
        add(0, radius, width, height - radius * 2);
        for (int row = 0; row < radius; ++row) {
          const auto delta = radius - row - 0.5;
          const int inset = std::lround(radius - std::sqrt(radius * radius - delta * delta));
          add(inset, row, width - inset * 2, 1);
          add(inset, height - row - 1, width - inset * 2, 1);
        }
        XShapeCombineRegion(display, child, ShapeBounding, region[0] * scale - bounds.x,
                            region[1] * scale - bounds.y, rounded, ShapeSubtract);
        XDestroyRegion(rounded);
      }
    }
    XMapRaised(display, child);
  }

  void SubtractMenuRegions(Display* display, Window child, const CefRect& bounds,
                           int scale) const {
    for (const auto& region : menu_regions_) {
      const int x1 = std::clamp(region[0] * scale - bounds.x, 0, bounds.width);
      const int y1 = std::clamp(region[1] * scale - bounds.y, 0, bounds.height);
      const int x2 = std::clamp(region[2] * scale - bounds.x, x1, bounds.width);
      const int y2 = std::clamp(region[3] * scale - bounds.y, y1, bounds.height);
      if (x1 == x2 || y1 == y2) continue;
      XRectangle area{static_cast<short>(x1), static_cast<short>(y1),
                      static_cast<unsigned short>(x2 - x1),
                      static_cast<unsigned short>(y2 - y1)};
      XShapeCombineRectangles(display, child, ShapeBounding, 0, 0, &area, 1, ShapeSubtract,
                              Unsorted);
    }
  }

  void DestroyMenuInput() {
    if (!menu_input_) return;
    gdk_window_set_user_data(menu_input_, nullptr);
    if (!gdk_window_is_destroyed(menu_input_)) gdk_window_destroy(menu_input_);
    g_clear_object(&menu_input_);
  }

  void UpdateMenuInput(GdkWindow* parent, const CefRect& content, int scale) {
    if (menu_regions_.empty() || content.IsEmpty() || !CanOpenDevTools(selected_)) {
      if (menu_input_) gdk_window_hide(menu_input_);
      return;
    }
    if (!menu_input_) {
      GdkWindowAttr attributes{};
      attributes.window_type = GDK_WINDOW_CHILD;
      attributes.wclass = GDK_INPUT_ONLY;
      attributes.width = attributes.height = 1;
      attributes.event_mask = GDK_BUTTON_PRESS_MASK;
      auto* input = gdk_window_new(parent, &attributes, 0);
      if (!gdk_window_ensure_native(input)) {
        gdk_window_destroy(input);
        return;
      }
      menu_input_ = GDK_WINDOW(g_object_ref(input));
      gdk_window_set_user_data(menu_input_, GTK_WIDGET(window_));
    }
    const int x = content.x / scale;
    const int y = content.y / scale;
    const int width = std::max(1, content.width / scale);
    const int height = std::max(1, content.height / scale);
    gdk_window_move_resize(menu_input_, x, y, width, height);
    const cairo_rectangle_int_t area{0, 0, width, height};
    auto* input = cairo_region_create_rectangle(&area);
    for (const auto& region : menu_regions_) {
      const cairo_rectangle_int_t cutout{region[0] - x, region[1] - y,
                                         region[2] - region[0], region[3] - region[1]};
      if (cutout.width > 0 && cutout.height > 0) {
        cairo_region_subtract_rectangle(input, &cutout);
      }
    }
    // Keep GDK's hit testing and the X11 input shape in sync so menu clicks reach Flutter.
    gdk_window_input_shape_combine_region(menu_input_, input, 0, 0);
    cairo_region_destroy(input);
    gdk_window_show(menu_input_);
    gdk_window_raise(menu_input_);
  }

  void LayoutFloatingDevTools() {
    if (!devtools_window_ || !devtools_browser_ || devtools_dock_ != DevToolsDock::window) return;
    auto* widget = GTK_WIDGET(devtools_window_);
    auto* window = gtk_widget_get_window(widget);
    if (!window || !GDK_IS_X11_WINDOW(window)) return;
    const int scale = gtk_widget_get_scale_factor(widget);
    const CefRect bounds(0, 0, gtk_widget_get_allocated_width(widget) * scale,
                         gtk_widget_get_allocated_height(widget) * scale);
    auto* display = gdk_window_get_display(window);
    gdk_x11_display_error_trap_push(display);
    PlacePane(window, devtools_browser_->GetHost()->GetWindowHandle(),
              devtools_embedded_parent_, bounds, false, scale);
    XFlush(GDK_WINDOW_XDISPLAY(window));
    gdk_x11_display_error_trap_pop_ignored(display);
  }

  void ShowFloatingDevTools() {
    if (!devtools_window_) {
      devtools_window_ = GTK_WINDOW(gtk_window_new(GTK_WINDOW_TOPLEVEL));
      gtk_window_set_title(devtools_window_, "DevTools");
      gtk_window_set_default_size(devtools_window_, 900, 650);
      gtk_window_set_transient_for(devtools_window_, window_);
      g_signal_connect(devtools_window_, "size-allocate", G_CALLBACK(+[](
          GtkWidget*, GtkAllocation*, gpointer data) {
        static_cast<Surface*>(data)->LayoutFloatingDevTools();
      }), this);
      g_signal_connect(devtools_window_, "delete-event", G_CALLBACK(+[](
          GtkWidget*, GdkEvent*, gpointer data) -> gboolean {
        auto* self = static_cast<Surface*>(data);
        self->CloseDevTools();
        self->Layout();
        return TRUE;
      }), this);
      g_signal_connect(devtools_window_, "destroy", G_CALLBACK(+[](
          GtkWidget*, gpointer data) {
        static_cast<Surface*>(data)->devtools_window_ = nullptr;
      }), this);
    }
    if (!gtk_widget_get_visible(GTK_WIDGET(devtools_window_))) {
      gtk_window_present(devtools_window_);
    }
    LayoutFloatingDevTools();
  }

  double& SplitFraction() {
    if (devtools_dock_ == DevToolsDock::bottom) return devtools_bottom_split_;
    if (devtools_dock_ == DevToolsDock::left) return devtools_left_split_;
    return devtools_right_split_;
  }

  CefRect SplitDevTools(CefRect& page, CefRect& tools, int scale) {
    const bool bottom = devtools_dock_ == DevToolsDock::bottom;
    const bool left = devtools_dock_ == DevToolsDock::left;
    const int extent = bottom ? page.height : page.width;
    const int gap = std::min(6 * scale, std::max(0, extent - 2));
    const int available = extent - gap;
    if (available < 2) return {};
    const int minimum = std::max(1, std::min(available / 3, 180 * scale));
    const int content = std::clamp(static_cast<int>(available * SplitFraction()),
                                   minimum, available - minimum);
    tools = page;
    if (bottom) {
      page.height = content;
      tools.y += content + gap;
      tools.height = available - content;
      return {page.x, page.y + content, page.width, gap};
    }
    tools.width = available - content;
    if (left) page.x += tools.width + gap;
    else tools.x += content + gap;
    page.width = content;
    return {left ? tools.x + tools.width : page.x + content, page.y, gap, page.height};
  }

  void ResizeDevTools(int position) {
    if (!devtools_browser_ || devtools_dock_ == DevToolsDock::window || fullscreen_) return;
    auto* widget = GTK_WIDGET(window_);
    const bool bottom = devtools_dock_ == DevToolsDock::bottom;
    const int extent = bottom ? gtk_widget_get_allocated_height(widget) - top_
                              : gtk_widget_get_allocated_width(widget) - quick_transfer_right_;
    const int available = extent - 6;
    if (available <= 0) return;
    const int offset = std::clamp(position - (bottom ? top_ : 0) - 3, 0, available);
    const double fraction = offset / static_cast<double>(available);
    SplitFraction() = devtools_dock_ == DevToolsDock::left ? 1.0 - fraction : fraction;
    Layout();
  }

  void SendDevToolsSplitter(const CefRect& divider, int scale) {
    g_autoptr(FlValue) state = fl_value_new_map();
    Put(state, "id", divider.IsEmpty() ? -1 : devtools_tab_);
    Put(state, "left", divider.x / static_cast<double>(scale));
    Put(state, "top", divider.y / static_cast<double>(scale));
    Put(state, "width", divider.width / static_cast<double>(scale));
    Put(state, "height", divider.height / static_cast<double>(scale));
    Put(state, "horizontal", devtools_dock_ == DevToolsDock::bottom);
    Send("devtoolsSplitter", state);
  }

  void Layout() {
    if (closing_) return;
    auto* window = X11Window();
    if (!window) return;
    auto* widget = GTK_WIDGET(window_);
    auto* display = GDK_WINDOW_XDISPLAY(window);
    auto* gdk_display = gdk_window_get_display(window);
    const int scale = gtk_widget_get_scale_factor(widget);
    const int top = fullscreen_ ? 0 : top_ * scale;
    const int full_width = std::max(1, gtk_widget_get_allocated_width(widget) * scale);
    const int width = fullscreen_ ? full_width :
        std::max(0, full_width - quick_transfer_right_ * scale);
    const int height = std::max(1, gtk_widget_get_allocated_height(widget) * scale - top);
    CefRect page(0, top, width, height);
    CefRect divider;
    gdk_x11_display_error_trap_push(gdk_display);
    if (devtools_browser_) {
      if (devtools_dock_ == DevToolsDock::window) {
        ShowFloatingDevTools();
      } else {
        CefRect tools;
        if (!fullscreen_ && devtools_tab_ == selected_ && CanOpenDevTools(selected_)) {
          divider = SplitDevTools(page, tools, scale);
        }
        PlacePane(window, devtools_browser_->GetHost()->GetWindowHandle(),
                  devtools_embedded_parent_, tools, true, scale);
      }
    }
    SendDevToolsSplitter(divider, scale);
    for (auto& [id, tab] : tabs_) {
      if (!tab.browser || tab.closing) continue;
      const auto host = tab.browser->GetHost();
      const auto child = host->GetWindowHandle();
      if (child == kNullWindowHandle) continue;
      if (id != selected_ || tab.failed) {
        XUnmapWindow(display, child);
        continue;
      }
      if (tab.device.enabled && !fullscreen_) {
        g_autoptr(FlValue) bounds = fl_value_new_map();
        Put(bounds, "id", id);
        Put(bounds, "left", page.x / static_cast<double>(scale));
        Put(bounds, "width", page.width / static_cast<double>(scale));
        Send("mobilePreviewBounds", bounds);
        tab.device.Layout(host, scale, page);
      }
      PlacePane(window, child, tab.embedded_parent, page, true, scale);
    }
    UpdateMenuInput(window, CefRect(0, top, width, height), scale);
    XFlush(display);
    gdk_x11_display_error_trap_pop_ignored(gdk_display);
  }

  bool Navigate(int id, const std::string& url) {
    if (!window_ || closing_ || id < 0 || !AllowsPageUrl(url)) return false;
    auto [it, created] = tabs_.try_emplace(id);
    auto& tab = it->second;
    if (tab.url != url) ResetTabImages(tab);
    tab.url = url;
    tab.failed = false;
    if (!created) {
      Layout();
      if (tab.browser) tab.browser->GetMainFrame()->LoadURL(url);
      return true;
    }
    auto* window = gtk_widget_get_window(GTK_WIDGET(window_));
    if (!window || !GDK_IS_X11_WINDOW(window)) {
      tabs_.erase(it);
      return false;
    }
    const auto staging_parent = BrowserStagingWindow();
    if (staging_parent == kNullWindowHandle) {
      tabs_.erase(it);
      return false;
    }
    CefWindowInfo info;
    info.SetAsChild(staging_parent, CefRect(0, 0, 1, 1));
    // Use the Chromium page menu and browser commands that the Windows runner uses.
    info.runtime_style = CEF_RUNTIME_STYLE_CHROME;
    tab.route = std::make_shared<TabRoute>(TabRoute{this, id});
    auto extra = CefDictionaryValue::Create();
    extra->SetBool(lightly::kTabMediaOption, true);
    if (!CefBrowserHost::CreateBrowser(info, new Client(tab.route), CefString(),
                                       CefBrowserSettings(), extra, context_)) {
      tabs_.erase(it);
      return false;
    }
    return true;
  }

  void CaptureBookmarkBackground(int id, FlMethodCall* call) {
    auto it = tabs_.find(id);
    if (id != selected_ || it == tabs_.end()) return Respond(call);
    auto& tab = it->second;
    if (!tab.browser || tab.failed || tab.closing) return Respond(call);
    const auto frame = tab.browser->GetMainFrame();
    if (!frame || !frame->IsValid()) return Respond(call);
    const auto url = frame->GetURL().ToString();
    const auto browser_id = tab.browser->GetIdentifier();
    auto reply = std::shared_ptr<FlMethodCall>(
        FL_METHOD_CALL(g_object_ref(call)), g_object_unref);
    tab.bookmark_background_registration = lightly::TabScreenshotObserver::Capture(
        tab.browser->GetHost(), 65,
        [this, id, url, browser_id, reply](std::string image) {
          if (closing_) return;
          const auto current = tabs_.find(id);
          if (selected_ != id || current == tabs_.end() ||
              !current->second.browser || current->second.closing ||
              current->second.failed ||
              current->second.browser->GetIdentifier() != browser_id) {
            return Respond(reply.get());
          }
          const auto frame = current->second.browser->GetMainFrame();
          Respond(reply.get(), frame && frame->IsValid() &&
                                       frame->GetURL().ToString() == url &&
                                       !image.empty()
                                   ? fl_value_new_string(image.c_str())
                                   : nullptr);
        });
    if (!tab.bookmark_background_registration) Respond(call);
  }

  void Call(FlMethodCall* call) {
    if (closing_ || !window_) {
      fl_method_call_respond_error(call, "window_closed", nullptr, nullptr, nullptr);
      return;
    }
    const std::string method = fl_method_call_get_name(call);
    auto* args = fl_method_call_get_args(call);
    const int id = Integer(args, "id", -1);
    auto it = tabs_.find(id);
    auto browser = it == tabs_.end() ? nullptr : it->second.browser;
    if (method == "navigate") {
      if (!Navigate(id, String(args, "url"))) {
        fl_method_call_respond_error(call, "invalid_address", nullptr, nullptr, nullptr);
        return;
      }
    } else if (method == "evaluatePageTranslation") {
      const auto script = String(args, "script");
      if (!browser || !browser->IsValid() || it->second.closing || script.empty() ||
          script.size() > lightly::PageTranslationObserver::kMaxScriptBytes) {
        return Respond(call);
      }
      auto reply = std::shared_ptr<FlMethodCall>(
          FL_METHOD_CALL(g_object_ref(call)), g_object_unref);
      it->second.translation_registration = lightly::PageTranslationObserver::Evaluate(
          browser->GetHost(), script, [reply](std::string value) {
            Respond(reply.get(), value.empty() ? nullptr : fl_value_new_string(value.c_str()));
          });
      if (!it->second.translation_registration) Respond(call);
      return;
    } else if (method == "tabStripBounds" || method == "tabDragUpdate" ||
               method == "tabDragDrop" || method == "tabDragCancel") {
      return CallTabDrag(method, call, args, id);
    } else if (method == "select") {
      preview_region_.reset();
      if (selected_ != id) {
        RequestTabPreview(selected_);
        CloseDevTools();
        Fullscreen(selected_, false);
      }
      selected_ = id;
      Layout();
      if (!browser) gtk_widget_grab_focus(GTK_WIDGET(view_));
    } else if (method == "setPageBounds") {
      top_ = std::max(0, Integer(args, "top", top_));
      Layout();
    } else if (method == "quickTransferClipboardFiles") {
      auto* clipboard = gtk_widget_get_clipboard(GTK_WIDGET(view_), GDK_SELECTION_CLIPBOARD);
      gtk_clipboard_request_contents(
          clipboard, gdk_atom_intern_static_string("x-special/gnome-copied-files"),
          +[](GtkClipboard* clipboard, GtkSelectionData* selection, gpointer data) {
        auto* call = FL_METHOD_CALL(data);
        const int length = gtk_selection_data_get_length(selection);
        const auto* bytes = gtk_selection_data_get_data(selection);
        if (bytes && length > 0 && length <= 8 * 1024 * 1024) {
          g_autofree gchar* text = g_strndup(reinterpret_cast<const gchar*>(bytes), length);
          g_auto(GStrv) uris = g_uri_list_extract_uris(text);
          auto* paths = TransferPathsFromUris(uris);
          if (fl_value_get_length(paths) > 0) {
            Respond(call, paths);
            g_object_unref(call);
            return;
          }
          fl_value_unref(paths);
        }
        gtk_clipboard_request_uris(clipboard, +[](GtkClipboard*, gchar** uris, gpointer data) {
          auto* call = FL_METHOD_CALL(data);
          Respond(call, TransferPathsFromUris(uris));
          g_object_unref(call);
        }, call);
      }, g_object_ref(call));
      return;
    } else if (method == "setQuickTransferLayout") {
      quick_transfer_right_ = std::clamp(Integer(args, "right", 0), 0, 32768);
      quick_transfer_top_ = std::clamp(Integer(args, "top", 0), 0, 32768);
      const bool drop = Boolean(args, "drop").value_or(false);
      if (drop != quick_transfer_drop_) {
        quick_transfer_drop_ = drop;
        if (drop) {
          GtkTargetEntry entries[] = {{const_cast<gchar*>("text/uri-list"), 0, 0}};
          gtk_drag_dest_set(GTK_WIDGET(view_), GTK_DEST_DEFAULT_DROP, entries, 1, GDK_ACTION_COPY);
          gtk_drag_dest_set_track_motion(GTK_WIDGET(view_), TRUE);
        } else {
          gtk_drag_dest_unset(GTK_WIDGET(view_));
        }
      }
      Layout();
      return Respond(call, fl_value_new_bool(true));
    } else if (method == "setBookmarkMenuRegions") {
      menu_regions_.clear();
      auto* rectangles = Value(args, "rectangles");
      if (rectangles && fl_value_get_type(rectangles) == FL_VALUE_TYPE_LIST) {
        for (size_t i = 0; i < fl_value_get_length(rectangles); ++i) {
          auto* rect = fl_value_get_list_value(rectangles, i);
          if (fl_value_get_type(rect) != FL_VALUE_TYPE_LIST ||
              fl_value_get_length(rect) < 4) continue;
          std::array<int, 4> region;
          for (size_t j = 0; j < region.size(); ++j) {
            auto* point = fl_value_get_list_value(rect, j);
            region[j] = fl_value_get_type(point) == FL_VALUE_TYPE_INT
                ? fl_value_get_int(point) : 0;
          }
          menu_regions_.push_back(region);
        }
      }
      Layout();
      return Respond(call, fl_value_new_bool(true));
    } else if (method == "tabPreviewImage") {
      RequestTabPreview(id);
      if (it != tabs_.end() && !it->second.failed && !it->second.preview_image.empty()) {
        return Respond(call, fl_value_new_string(it->second.preview_image.c_str()));
      }
    } else if (method == "setTabPreviewRegion" || method == "clearTabPreviewRegion") {
      preview_region_.reset();
      if (method == "setTabPreviewRegion") {
        const std::array<int, 4> region{Integer(args, "left"), Integer(args, "top"),
                                       Integer(args, "right"), Integer(args, "bottom")};
        if (region[0] < 0 || region[1] < 0 || region[2] <= region[0] ||
            region[3] <= region[1] || region[2] > 16000 || region[3] > 16000) {
          Layout();
          return Respond(call, fl_value_new_bool(false));
        }
        preview_region_ = region;
      }
      Layout();
      return Respond(call, fl_value_new_bool(true));
    } else if (method == "captureBookmarkBackground") {
      return CaptureBookmarkBackground(id, call);
    } else if (method == "openVideoSurface" || method == "placeVideoSurface" ||
               method == "closeVideoSurface" || method == "setVideoFullscreen") {
      return CallVideo(method, call, args);
    } else if (method == "tabState") {
      return Respond(call, State(id, -1));
    } else if (method == "toggleTabMute") {
      if (!browser || it->second.closing || !browser->IsValid()) return Respond(call);
      const auto host = browser->GetHost();
      const bool muted = !host->IsAudioMuted();
      host->SetAudioMuted(muted);
      return Respond(call, fl_value_new_bool(muted));
    } else if (method == "takeDownloads") {
      auto* items = fl_value_new_list();
      for (const auto& [url, name] : downloads_) {
        auto* item = fl_value_new_map();
        Put(item, "url", url);
        Put(item, "name", name);
        fl_value_append_take(items, item);
      }
      downloads_.clear();
      return Respond(call, items);
    } else if (method == "close") {
      if (selected_ == id) preview_region_.reset();
      if (devtools_tab_ == id) CloseDevTools();
      if (it != tabs_.end()) it->second.closing = true;
      UpdateWindowAfterCallback();
      Layout();
    } else if (method == "exit") {
      Respond(call);
      Close();
      return;
    } else if (method == "minimize") {
      gtk_window_iconify(window_);
    } else if (method == "maximize") {
      if (gtk_window_is_maximized(window_)) gtk_window_unmaximize(window_);
      else gtk_window_maximize(window_);
    } else if (method == "windowState") {
      return Respond(call, fl_value_new_bool(gtk_window_is_maximized(window_)));
    } else if (method == "dragWindow") {
      auto* device = gdk_seat_get_pointer(
          gdk_display_get_default_seat(gtk_widget_get_display(GTK_WIDGET(window_))));
      int x = 0, y = 0;
      gdk_device_get_position(device, nullptr, &x, &y);
      gtk_window_begin_move_drag(window_, 1, x, y, GDK_CURRENT_TIME);
    } else if (method == "newWindow") {
      OpenBrowserWindow({}, private_window_);
    } else if (method == "pageSource" || method == "pageSave" || method == "pagePrint") {
      const int command = method == "pageSource" ? IDC_VIEW_SOURCE
          : method == "pageSave" ? IDC_SAVE_PAGE : IDC_PRINT;
      RunPageCommand(id, command);
    } else if (method == "showDownloads") {
      if (download_surface && download_surface->window_) {
        gtk_window_present(download_surface->window_);
        download_surface->Send("showDownloads", nullptr);
      }
    } else if (method == "devtoolsToggle" || method == "devtoolsClose" ||
               method == "devtoolsResize" || method == "devtoolsLeft" ||
               method == "devtoolsBottom" || method == "devtoolsRight" ||
               method == "devtoolsWindow") {
      if (!CanOpenDevTools(id) && !(method == "devtoolsClose" && id == devtools_tab_)) {
        fl_method_call_respond_error(call, "page_unavailable", nullptr, nullptr, nullptr);
        return;
      }
      if (method == "devtoolsClose" || (method == "devtoolsToggle" && devtools_tab_ == id)) {
        CloseDevTools();
        Layout();
      } else if (method == "devtoolsResize") {
        if (devtools_tab_ == id) ResizeDevTools(Integer(args, "position"));
      } else {
        if (method == "devtoolsLeft") SetDevToolsDock(DevToolsDock::left);
        else if (method == "devtoolsBottom") SetDevToolsDock(DevToolsDock::bottom);
        else if (method == "devtoolsRight") SetDevToolsDock(DevToolsDock::right);
        else if (method == "devtoolsWindow") SetDevToolsDock(DevToolsDock::window);
        if (devtools_tab_ != id) OpenDevTools(id);
      }
    } else if (method == "mobilePortrait" || method == "mobileLandscape" ||
               method == "mobileDesktop" || method == "mobileResize" ||
               method == "mobileRotate" || method == "mobileZoom" ||
               method == "mobileNetwork" || method == "mobileSaveData") {
      if (!CanOpenDevTools(id)) {
        fl_method_call_respond_error(call, "page_unavailable", nullptr, nullptr, nullptr);
        return;
      }
      auto& tab = it->second;
      auto& device = tab.device;
      if (method == "mobileZoom" || method == "mobileNetwork" || method == "mobileSaveData") {
        if (!device.enabled) {
          fl_method_call_respond_error(call, "page_unavailable", nullptr, nullptr, nullptr);
          return;
        }
        if (method == "mobileZoom") {
          device.zoom = std::clamp(Integer(args, "zoom"), 0, 200);
          Layout();
        } else if (method == "mobileNetwork") {
          BrowserDevicePreview::SetNetwork(browser->GetHost(),
              std::clamp(Integer(args, "download", -1), -1, 1000000),
              std::clamp(Integer(args, "upload", -1), -1, 1000000),
              std::clamp(Integer(args, "latency"), 0, 60000), Integer(args, "offline") == 1);
        } else {
          BrowserDevicePreview::SetSaveData(browser->GetHost(),
              std::clamp(Integer(args, "mode"), 0, 2));
        }
      } else {
        if (method == "mobileResize") {
          const int width = Integer(args, "width");
          const int height = Integer(args, "height");
          if (width < 1 || width > 4000 || height < 1 || height > 4000) {
            fl_method_call_respond_error(call, "invalid_device_size", nullptr, nullptr, nullptr);
            return;
          }
          device.width = width;
          device.height = height;
          if (const int ratio = Integer(args, "dpr")) {
            device.pixel_ratio = std::clamp(ratio / 100.0, 1.0, 4.0);
          }
        } else if (method == "mobileRotate") {
          std::swap(device.width, device.height);
        } else if (method != "mobileDesktop") {
          const bool landscape = method == "mobileLandscape";
          device.width = landscape ? 844 : 390;
          device.height = landscape ? 390 : 844;
        }
        SetMobilePreview(tab, method != "mobileDesktop");
      }
    } else if (method == "reload" || method == "back" || method == "forward" ||
               method == "stop") {
      if (browser) {
        if (method == "reload") browser->Reload();
        else if (method == "back") browser->GoBack();
        else if (method == "forward") browser->GoForward();
        else browser->StopLoad();
      }
    } else {
      fl_method_call_respond_not_implemented(call, nullptr);
      return;
    }
    Respond(call);
  }

  GtkWindow* window_;
  GtkWindow* devtools_window_ = nullptr;
  GdkWindow* menu_input_ = nullptr;
  FlView* const view_;
  const bool private_window_;
  FlEngine* engine_;
  CefRefPtr<CefRequestContext> context_;
  FlMethodChannel* channel_ = nullptr;
  FlMethodChannel* file_channel_ = nullptr;
  guint window_update_source_ = 0;
  guint window_destroy_source_ = 0;
  guint engine_release_source_ = 0;
  gint64 window_destroy_after_ = 0;
  std::map<int, Tab> tabs_;
  CefRefPtr<CefBrowser> devtools_browser_;
  std::set<int> devtools_instances_;
  CefWindowHandle devtools_embedded_parent_ = kNullWindowHandle;
  DevToolsDock devtools_dock_ = ReadDevToolsDock();
  int devtools_tab_ = -1;
  unsigned devtools_generation_ = 0;
  bool devtools_ready_ = false;
  double devtools_left_split_ = .56;
  double devtools_right_split_ = .56;
  double devtools_bottom_split_ = .55;
  std::set<Window> video_windows_;
  Window fullscreen_video_ = None;
  std::vector<std::pair<std::string, std::string>> downloads_;
  std::vector<std::array<int, 4>> menu_regions_;
  std::optional<std::array<int, 4>> preview_region_;
  std::array<double, 4> tab_strip_bounds_{};
  Surface* tab_drag_target_ = nullptr;
  int selected_ = 0;
  int top_ = 88;
  int quick_transfer_right_ = 0;
  int quick_transfer_top_ = 0;
  bool quick_transfer_drop_ = false;
  std::shared_ptr<int> window_lifetime_ = std::make_shared<int>(0);
  bool close_requested_ = false;
  bool closing_ = false;
  bool fullscreen_ = false;
};

std::vector<std::unique_ptr<Surface>> surfaces;
guint pump = 0;

std::pair<Surface*, double> Surface::TabDropTarget(double x, double y) const {
  if (private_window_ || closing_ || fullscreen_ || fullscreen_video_ != None ||
      !std::isfinite(x) || !std::isfinite(y) || std::abs(x) > 100000 ||
      std::abs(y) > 100000) return {};
  auto* source = X11Window();
  if (!source) return {};
  auto* display = GDK_WINDOW_XDISPLAY(source);
  auto* gdk_display = gdk_window_get_display(source);
  const auto root = GDK_WINDOW_XID(gdk_screen_get_root_window(gdk_window_get_screen(source)));
  const auto source_scale = gdk_window_get_scale_factor(source);
  int screen_x = 0, screen_y = 0;
  Window child = None;
  std::pair<Surface*, double> target;
  gdk_x11_display_error_trap_push(gdk_display);
  if (XTranslateCoordinates(display, GDK_WINDOW_XID(source), root, std::lround(x * source_scale),
                            std::lround(y * source_scale), &screen_x, &screen_y, &child)) {
    // Follow the topmost X11 child through any window-manager frame to the app window.
    while (child != None) {
      const auto hit = child;
      int local_x = 0, local_y = 0;
      if (!XTranslateCoordinates(display, root, hit, screen_x, screen_y,
                                 &local_x, &local_y, &child)) break;
      const auto it = std::find_if(surfaces.begin(), surfaces.end(), [hit](const auto& surface) {
        auto* window = surface->X11Window();
        return window && GDK_WINDOW_XID(window) == hit;
      });
      if (it == surfaces.end()) continue;
      auto* surface = it->get();
      auto* window = surface->X11Window();
      if (surface == this || surface->private_window_ || surface->closing_ ||
          surface->fullscreen_ || surface->fullscreen_video_ != None ||
          (gdk_window_get_state(window) & GDK_WINDOW_STATE_ICONIFIED)) break;
      const double scale = gdk_window_get_scale_factor(window);
      const double tx = local_x / scale;
      const double ty = local_y / scale;
      const auto& bounds = surface->tab_strip_bounds_;
      if (tx >= bounds[0] && tx < bounds[2] && ty >= bounds[1] && ty < bounds[3]) {
        target = {surface, tx};
      }
      break;
    }
  }
  return gdk_x11_display_error_trap_pop(gdk_display) == 0 ? target : std::pair<Surface*, double>{};
}

void Client::OnAfterCreated(CefRefPtr<CefBrowser> browser) {
  route_->surface->Ready(route_->id, browser);
}
void Client::OnBeforeClose(CefRefPtr<CefBrowser>) {
  if (web_popups_) web_popups_->Close();
  route_->surface->Closed(route_->id);
}
void Client::OnAddressChange(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame,
                             const CefString& url) {
  if (!frame->IsMain()) return;
  auto address = url.ToString();
  if (const auto entry = browser->GetHost()->GetVisibleNavigationEntry()) {
    const auto displayed = entry->GetDisplayURL().ToString();
    if (displayed.starts_with("view-source:")) address = displayed;
  }
  route_->surface->Address(route_->id, std::move(address));
}
void Client::OnTitleChange(CefRefPtr<CefBrowser>, const CefString& title) {
  route_->surface->Title(route_->id, title);
}
void Client::OnLoadingStateChange(CefRefPtr<CefBrowser>, bool loading, bool, bool) {
  route_->surface->Publish(route_->id);
  if (!loading) route_->surface->RequestTabPreview(route_->id);
}
void Client::OnLoadingProgressChange(CefRefPtr<CefBrowser>, double progress) {
  route_->surface->Publish(route_->id, progress);
}
void Client::OnLoadStart(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, TransitionType) {
  UpdateMedia(frame, false);
}
void Client::OnLoadEnd(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame, int status) {
  const auto url = frame->GetURL();
  if (status >= 200 && status < 400 && WebUrl(url.ToString())) {
    static const auto script = std::string("{const videoInfoOnly = true;\n")
        .append(reinterpret_cast<const char*>(kWebVideoControls), sizeof(kWebVideoControls))
        .append("\n}");
    frame->ExecuteJavaScript(script, url, 1);
  }
}
void Client::OnFrameDetached(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame) {
  UpdateMedia(frame, false);
}
void Client::OnGotFocus(CefRefPtr<CefBrowser>) {
  route_->surface->DismissMenu(route_->id);
}
void Client::UpdateMedia(CefRefPtr<CefFrame> frame, bool playing) {
  if (!frame) return;
  const bool was_playing = !playing_frames_.empty();
  const auto frame_id = frame->GetIdentifier().ToString();
  if (playing) playing_frames_.insert(frame_id);
  else playing_frames_.erase(frame_id);
  if (was_playing != !playing_frames_.empty()) {
    route_->surface->Audio(route_->id, !playing_frames_.empty());
  }
}
bool Client::OnProcessMessageReceived(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame,
                                      CefProcessId source,
                                      CefRefPtr<CefProcessMessage> message) {
  if (source != PID_RENDERER || message->GetName() != lightly::kTabMediaMessage) return false;
  UpdateMedia(frame, message->GetArgumentList()->GetBool(0));
  return true;
}
void Client::OnFaviconURLChange(CefRefPtr<CefBrowser> browser,
                                const std::vector<CefString>& urls) {
  const auto icon = std::find_if(urls.begin(), urls.end(), [](const auto& value) {
    return WebUrl(value.ToString());
  });
  if (icon == urls.end()) return;
  const auto frame = browser->GetMainFrame();
  if (!frame || !frame->IsValid()) return;
  const auto page = frame->GetURL().ToString();
  const auto request = ++favicon_request_;
  browser->GetHost()->DownloadImage(*icon, true, 32, false,
      new lightly::FaviconDownload([self = CefRefPtr<Client>(this), page, request](CefString png) {
        if (self->favicon_request_ != request) return;
        self->route_->surface->Favicon(self->route_->id, page, png.ToString());
      }));
}
void Client::OnLoadError(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame,
                         ErrorCode code, const CefString&, const CefString& url) {
  if (frame->IsMain()) route_->surface->Error(route_->id, code, url);
}
void Client::OnFullscreenModeChange(CefRefPtr<CefBrowser>, bool fullscreen) {
  route_->surface->Fullscreen(route_->id, fullscreen);
}
void Client::OnBeforeDevToolsPopup(CefRefPtr<CefBrowser>, CefWindowInfo& info,
                                   CefRefPtr<CefClient>& client, CefBrowserSettings&,
                                   CefRefPtr<CefDictionaryValue>& extra, bool* use_default_window) {
  if (!route_->surface->CanOpenDevTools(route_->id)) return;
  route_->surface->ConfigureDevTools(route_->id, info, client);
  extra = nullptr;
  *use_default_window = true;
}
bool Client::OnPreKeyEvent(CefRefPtr<CefBrowser> browser, const CefKeyEvent& event,
                           CefEventHandle, bool*) {
  if (event.type != KEYEVENT_RAWKEYDOWN && event.type != KEYEVENT_KEYDOWN) return false;
  const int key = event.windows_key_code;
  if (key == 27 && route_->surface->DismissMenu(route_->id)) return true;
  if (key == 27 && browser->GetHost()->IsFullscreen()) {
    browser->GetHost()->ExitFullscreen(true);
    return true;
  }
  const bool control = event.modifiers & EVENTFLAG_CONTROL_DOWN;
  const bool shift = event.modifiers & EVENTFLAG_SHIFT_DOWN;
  const bool alt = event.modifiers & EVENTFLAG_ALT_DOWN;
  const bool repeat = event.modifiers & EVENTFLAG_IS_REPEAT;
  if (!shift && !(event.modifiers & EVENTFLAG_COMMAND_DOWN)) {
    int command = 0;
    if (control && !alt) {
      switch (key) {
        case 'U': command = IDC_VIEW_SOURCE; break;
        case 'S': command = IDC_SAVE_PAGE; break;
        case 'P': command = IDC_PRINT; break;
        case 'R': command = IDC_RELOAD; break;
      }
    } else if (alt && !control) {
      if (key == 0x25) command = IDC_BACK;
      if (key == 0x27) command = IDC_FORWARD;
    }
    if (command && route_->surface->RunPageCommand(route_->id, command, repeat)) return true;
  }
  if (event.type != KEYEVENT_RAWKEYDOWN) return false;
  const bool app_shortcut = control && !(event.modifiers & (EVENTFLAG_ALT_DOWN | EVENTFLAG_COMMAND_DOWN)) &&
      (shift ? key == 'A' || key == 'T' || key == 'B' || key == 'O'
             : key == 'N' || key == 'D' || key == 'H');
  if (!IsDevToolsShortcut(event) && !app_shortcut) return false;
  if (!repeat) route_->surface->TabShortcut(route_->id, key);
  return true;
}
void Client::OnBeforeContextMenu(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
                                 CefRefPtr<CefContextMenuParams>, CefRefPtr<CefMenuModel> menu) {
  if (!route_->surface->CanOpenDevTools(route_->id) || menu->GetIndexOf(IDC_CONTENT_CONTEXT_INSPECTELEMENT) >= 0 ||
      menu->GetIndexOf(IDC_CONTENT_CONTEXT_INSPECTELEMENT_WITH_DEVTOOLS) >= 0) return;
  if (menu->GetCount() > 0) menu->AddSeparator();
  menu->AddItem(kInspectElement, "检查元素");
}
bool Client::OnContextMenuCommand(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
                                  CefRefPtr<CefContextMenuParams> params, int command, EventFlags) {
  if (command == IDC_CONTENT_CONTEXT_OPENLINKNEWTAB ||
      command == IDC_CONTENT_CONTEXT_OPENLINKNEWWINDOW ||
      command == IDC_CONTENT_CONTEXT_OPENLINKOFFTHERECORD) {
    const auto disposition = command == IDC_CONTENT_CONTEXT_OPENLINKNEWTAB ? CEF_WOD_NEW_BACKGROUND_TAB :
        command == IDC_CONTENT_CONTEXT_OPENLINKNEWWINDOW ? CEF_WOD_NEW_WINDOW : CEF_WOD_OFF_THE_RECORD;
    route_->surface->OpenLink(params->GetLinkUrl().ToString(), disposition);
    return true;
  }
  if (command == MENU_ID_VIEW_SOURCE || command == IDC_VIEW_SOURCE) {
    route_->surface->ShowViewSource(route_->id, params->GetPageUrl().ToString());
    return true;
  }
  if (command != kInspectElement && command != IDC_CONTENT_CONTEXT_INSPECTELEMENT &&
      command != IDC_CONTENT_CONTEXT_INSPECTELEMENT_WITH_DEVTOOLS) return false;
  route_->surface->OpenDevTools(route_->id, CefPoint(params->GetXCoord(), params->GetYCoord()));
  return true;
}
bool Client::OnBeforeBrowse(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame,
                            CefRefPtr<CefRequest> request, bool, bool) {
  const auto url = request->GetURL().ToString();
  return frame->IsMain() && url != "about:blank" &&
         !route_->surface->AllowsPageUrl(url);
}

bool Client::OnOpenURLFromTab(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>,
                             const CefString& url, cef_window_open_disposition_t disposition,
                             bool user_gesture) {
  switch (disposition) {
    case CEF_WOD_NEW_BACKGROUND_TAB:
    case CEF_WOD_NEW_FOREGROUND_TAB:
    case CEF_WOD_NEW_WINDOW:
    case CEF_WOD_NEW_POPUP:
    case CEF_WOD_OFF_THE_RECORD:
      if (user_gesture) route_->surface->OpenLink(url.ToString(), disposition);
      return true;
    default:
      return false;
  }
}
bool Client::OnBeforePopup(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, int,
                           const CefString& url, const CefString& frame_name,
                           cef_window_open_disposition_t disposition, bool user_gesture,
                           const CefPopupFeatures& features, CefWindowInfo&, CefRefPtr<CefClient>& client,
                           CefBrowserSettings&, CefRefPtr<CefDictionaryValue>&, bool*) {
  if (!user_gesture) return true;
  if (lightly::NeedsWebPopupWindow(url, frame_name, disposition, features) &&
      disposition != CEF_WOD_NEW_PICTURE_IN_PICTURE) {
    if (!lightly::CanNavigateWebPopup(url)) return true;
    if (!web_popups_) web_popups_ = new lightly::WebPopupClient;
    client = web_popups_;
    return false;
  }
  route_->surface->OpenLink(url.ToString(), disposition);
  return true;
}
bool Client::OnBeforeDownload(CefRefPtr<CefBrowser>, CefRefPtr<CefDownloadItem> item,
                              const CefString& name,
                              CefRefPtr<CefBeforeDownloadCallback>) {
  if (item && item->IsValid() && WebUrl(item->GetURL().ToString())) {
    route_->surface->Download(item->GetURL().ToString(), name.ToString());
  }
  return true;
}

}  // namespace

CefRefPtr<CefApp> BrowserHost::CreateApp() { return new TabBrowserApp; }

bool BrowserHost::Initialize(const CefMainArgs& args, bool running_as_root,
                             CefRefPtr<CefApp> app) {
  g_autofree gchar* executable = g_file_read_link("/proc/self/exe", nullptr);
  if (!executable) return false;
  g_autofree gchar* bundle = g_path_get_dirname(executable);
  g_autofree gchar* locales = g_build_filename(bundle, "locales", nullptr);
  g_autofree gchar* profile = g_build_filename(g_get_user_data_dir(), "ClearDownload",
                                             "CefBrowser", nullptr);
  g_autofree gchar* log_file = g_build_filename(profile, "cef.log", nullptr);
  if (g_mkdir_with_parents(profile, 0700) != 0) return false;
  CefSettings settings;
  settings.no_sandbox = running_as_root;
  settings.command_line_args_disabled = true;
  settings.persist_session_cookies = true;
  CefString(&settings.root_cache_path) = profile;
  CefString(&settings.cache_path) = profile;
  CefString(&settings.resources_dir_path) = bundle;
  CefString(&settings.locales_dir_path) = locales;
  CefString(&settings.log_file) = log_file;
  if (!CefInitialize(args, settings, app, nullptr)) return false;
  pump = g_timeout_add(10, +[](gpointer) -> gboolean {
    CefDoMessageLoopWork();
    return G_SOURCE_CONTINUE;
  }, nullptr);
  return true;
}

void BrowserHost::Shutdown() {
  if (pump != 0) g_source_remove(pump);
  // Flutter can finish the GTK application loop before the window's native
  // close callback runs. Still close DevTools and their targets before CEF
  // starts tearing down Chromium's profiles and browser information.
  for (auto& surface : surfaces) surface->BeginShutdown();
  const auto deadline = g_get_monotonic_time() + 2 * G_TIME_SPAN_SECOND;
  while ((lightly::WebPopupClient::HasOpenWindows() ||
          std::any_of(surfaces.begin(), surfaces.end(),
                      [](const auto& surface) { return surface->HasOpenSurface(); })) &&
         g_get_monotonic_time() < deadline) {
    CefDoMessageLoopWork();
    if (!g_main_context_iteration(nullptr, FALSE)) g_usleep(1000);
  }
  if (staging_window != kNullWindowHandle) {
    auto* display = cef_get_xdisplay();
    XDestroyWindow(display, staging_window);
    XFlush(display);
    staging_window = kNullWindowHandle;
  }
  // CEF can deliver the last OnBeforeClose callbacks during shutdown.
  CefShutdown();
  surfaces.clear();
}

void BrowserHost::Attach(GtkWindow* window, FlView* view, bool downloads,
                         bool private_window) {
  surfaces.push_back(std::make_unique<Surface>(window, view, downloads, private_window));
}
