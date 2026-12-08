#pragma once

#include <map>

#include "include/cef_client.h"
#include "include/cef_parser.h"

namespace lightly {

inline bool IsBlankPopupUrl(const CefString& url) {
  return url.empty() || url == "about:blank";
}

inline bool CanNavigateWebPopup(const CefString& url) {
  if (IsBlankPopupUrl(url)) return true;
  CefURLParts parts;
  if (!CefParseURL(url, parts)) return false;
  const CefString scheme(&parts.scheme);
  return (scheme == "http" || scheme == "https") && parts.host.length &&
         !parts.username.length && !parts.password.length;
}

inline bool NeedsWebPopupWindow(const CefString& url, const CefString& frame_name,
                                cef_window_open_disposition_t disposition,
                                const CefPopupFeatures& features) {
  const auto name = frame_name.ToString();
  return IsBlankPopupUrl(url) || disposition == CEF_WOD_NEW_POPUP ||
         features.isPopup || (!name.empty() && name.front() != '_');
}

// CEF creates these windows in the opener's request context. Their callbacks
// are independent of the opener's tab ID and Flutter window layout.
class WebPopupClient final : public CefClient,
                             public CefLifeSpanHandler,
                             public CefRequestHandler {
 public:
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    windows_.emplace(browser->GetIdentifier(), browser);
    ++open_windows_;
    if (closing_) browser->GetHost()->CloseBrowser(true);
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    open_windows_ -= static_cast<int>(windows_.erase(browser->GetIdentifier()));
  }

  bool OnBeforePopup(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame>, int,
                     const CefString& url, const CefString&,
                     cef_window_open_disposition_t, bool user_gesture,
                     const CefPopupFeatures&, CefWindowInfo&, CefRefPtr<CefClient>&,
                     CefBrowserSettings&, CefRefPtr<CefDictionaryValue>&, bool*) override {
    return closing_ || !user_gesture || !CanNavigateWebPopup(url);
  }

  bool OnBeforeBrowse(CefRefPtr<CefBrowser>, CefRefPtr<CefFrame> frame,
                      CefRefPtr<CefRequest> request, bool, bool) override {
    return frame->IsMain() && !CanNavigateWebPopup(request->GetURL());
  }

  void Close() {
    closing_ = true;
    const auto windows = windows_;
    for (const auto& entry : windows) {
      if (entry.second->IsValid()) entry.second->GetHost()->CloseBrowser(true);
    }
  }

  static bool HasOpenWindows() { return open_windows_ != 0; }

 private:
  inline static int open_windows_ = 0;
  bool closing_ = false;
  std::map<int, CefRefPtr<CefBrowser>> windows_;
  IMPLEMENT_REFCOUNTING(WebPopupClient);
};

}  // namespace lightly
