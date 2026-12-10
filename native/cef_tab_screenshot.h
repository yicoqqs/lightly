#pragma once

#include <cstddef>
#include <functional>
#include <string>
#include <utility>

#include "include/cef_browser.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_parser.h"

namespace lightly {

class TabScreenshotObserver : public CefDevToolsMessageObserver {
 public:
  using Callback = std::function<void(std::string)>;

  static CefRefPtr<CefRegistration> Capture(CefRefPtr<CefBrowserHost> host,
                                            int quality, Callback callback,
                                            bool from_surface = true) {
    CefRefPtr<TabScreenshotObserver> observer =
        new TabScreenshotObserver(std::move(callback));
    auto registration = host->AddDevToolsMessageObserver(observer);
    if (!registration) return nullptr;
    auto params = CefDictionaryValue::Create();
    params->SetString("format", "jpeg");
    params->SetInt("quality", quality);
    params->SetBool("fromSurface", from_surface);
    observer->message_id_ =
        host->ExecuteDevToolsMethod(0, "Page.captureScreenshot", params);
    return observer->message_id_ != 0 ? registration : nullptr;
  }

 private:
  explicit TabScreenshotObserver(Callback callback)
      : callback_(std::move(callback)) {}

  void OnDevToolsMethodResult(CefRefPtr<CefBrowser>, int message_id,
                             bool success, const void* result,
                             size_t result_size) override {
    if (message_id != message_id_ || !callback_) return;
    auto callback = std::exchange(callback_, {});
    if (success && result && result_size <= 4 * 1024 * 1024) {
      auto data = CefParseJSON(CefString(std::string(
          static_cast<const char*>(result), result_size)), JSON_PARSER_RFC);
      if (data && data->GetType() == VTYPE_DICTIONARY) {
        callback(data->GetDictionary()->GetString("data").ToString());
        return;
      }
    }
    callback({});
  }

  void OnDevToolsAgentDetached(CefRefPtr<CefBrowser>) override {
    if (auto callback = std::exchange(callback_, {})) callback({});
  }

  int message_id_ = 0;
  Callback callback_;
  IMPLEMENT_REFCOUNTING(TabScreenshotObserver);
};

}  // namespace lightly
