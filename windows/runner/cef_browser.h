#ifndef RUNNER_CEF_BROWSER_H_
#define RUNNER_CEF_BROWSER_H_

#include "include/cef_app.h"
#include "include/cef_auth_callback.h"
#include "include/cef_browser.h"
#include "include/cef_request_context.h"

#include <cstdint>
#include <functional>
#include <string>

CefRefPtr<CefApp> CreateCefApp();
struct CefInitializationTiming {
  ULONGLONG engine_start = 0;
  ULONGLONG engine_end = 0;
  ULONGLONG context_end = 0;
  double main_thread_cpu_ms = -1;
  double process_cpu_ms = -1;
  ULONGLONG read_operations = 0;
  ULONGLONG read_bytes = 0;
  ULONGLONG write_operations = 0;
  ULONGLONG write_bytes = 0;
  bool io_measured = false;
};
bool InitializeCef(const CefMainArgs& args, CefRefPtr<CefApp> app, void* sandbox,
                   CefInitializationTiming& timing);
void DeferCefInitialization(std::function<bool()> initialize);
bool IsCefInitialized();
// Keeps Chromium's own password manager off before any browser process starts.
void PrepareBrowserProfile();
void ShutdownCef();
CefRefPtr<CefRequestContext> BrowserContext(bool persistent);
CefRefPtr<CefFrame> GetLiveBrowserMainFrame(const CefRefPtr<CefBrowser>& browser);
int64_t PendingCefCertificateRequest(const CefRefPtr<CefBrowser>& browser);
bool ContinueCefCertificateRequest(const CefRefPtr<CefBrowser>& browser, int64_t request);

using NavigationFilter = std::function<bool(const CefString&)>;
using BrowserMessage = std::function<void(std::string)>;
using BrowserDownload = std::function<void(std::string, std::string)>;
struct BrowserNativeDownloadUpdate {
  int64_t id = 0;
  std::string status;
  std::string path;
  std::string address;
  std::string name;
  int64_t received = 0;
  int64_t total = 0;
  int64_t speed = 0;
};
using BrowserNativeDownload = std::function<void(const BrowserNativeDownloadUpdate&)>;
bool ControlCefBrowserDownload(int64_t id, const std::string& action);
using BrowserOpenLink = std::function<void(const CefString&, cef_window_open_disposition_t)>;
using BrowserTranslationComparison =
    std::function<bool(CefRefPtr<CefBrowser>, bool execute)>;
using BrowserCastCommand = std::function<void(
    std::string frame_id, std::string page_url, std::string command)>;
using DevToolsPopup = std::function<void(CefWindowInfo&, CefRefPtr<CefClient>&,
                                         bool*)>;
using BrowserState = std::function<void(CefRefPtr<CefBrowser>, const CefString* title,
                                        const CefString* favicon, double progress,
                                        const CefString& failed_url, int error_code)>;
using BrowserLogin = std::function<void(CefRefPtr<CefBrowser>,
                                        const std::string& username,
                                        const std::string& password)>;
using BrowserHttpAuth = std::function<bool(
    CefRefPtr<CefBrowser>, const std::string& origin, CefRefPtr<CefAuthCallback>)>;
CefRefPtr<CefBrowser> OpenCefBrowser(
    HWND parent, const CefString& url, CefRefPtr<CefRequestContext> context,
    NavigationFilter allow_navigation, bool redirect_popups = false,
    const std::wstring& script = {}, BrowserMessage on_message = {},
    BrowserState on_state = {}, BrowserDownload on_download = {},
    DevToolsPopup on_devtools = {}, std::function<void()> on_open_passwords = {},
    BrowserLogin on_login = {});
bool OpenCefTabAsync(
    HWND parent, CefRefPtr<CefRequestContext> context,
    NavigationFilter allow_navigation, BrowserState on_state,
    BrowserDownload on_download, BrowserCastCommand on_cast_command,
    DevToolsPopup on_devtools,
    std::function<void()> on_open_passwords, BrowserLogin on_login,
    std::function<void(CefRefPtr<CefBrowser>)> on_created,
    std::function<void(double)> on_first_paint,
    std::function<void(CefRefPtr<CefBrowser>, bool)> on_audio_changed,
    std::function<void(const CefString&)> on_view_source,
    std::function<void(CefRefPtr<CefBrowser>, bool)> on_fullscreen,
    BrowserOpenLink on_open_link,
    std::function<void(int)> on_closed,
    std::function<void(CefRefPtr<CefBrowser>, const CefString&)> on_document_changed,
    BrowserTranslationComparison on_translation_comparison,
    BrowserHttpAuth on_http_auth = {},
    BrowserNativeDownload on_native_download = {},
    bool allow_native_download_control = false);
void ClearCefSiteStorage(HWND parent, CefRefPtr<CefRequestContext> context,
                         std::string origin, std::function<void(bool)> done);
void OpenBergamotBrowser(const std::wstring& model_path,
                         std::function<void(CefRefPtr<CefBrowser>)> ready);
void ResizeCefBrowser(HWND parent, CefRefPtr<CefBrowser> browser);
void DownloadSiteIcon(CefRefPtr<CefBrowser> browser, const CefString& url,
                      std::function<void(CefString)> done);

#endif
