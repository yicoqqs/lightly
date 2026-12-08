#pragma once

#include <cstddef>
#include <functional>
#include <string>
#include <utility>

#include "include/cef_browser.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_parser.h"

namespace lightly {

class PageTranslationObserver : public CefDevToolsMessageObserver {
 public:
  using Callback = std::function<void(std::string)>;
  static constexpr size_t kMaxScriptBytes = 2 * 1024 * 1024;

  static CefRefPtr<CefRegistration> Evaluate(CefRefPtr<CefBrowserHost> host,
                                             std::string script,
                                             Callback callback,
                                             bool await_promise = false,
                                             bool isolated = true) {
    CefRefPtr<PageTranslationObserver> observer =
        new PageTranslationObserver(std::move(script), std::move(callback),
                                    await_promise);
    auto registration = host->AddDevToolsMessageObserver(observer);
    if (!registration) return nullptr;
    if (isolated) {
      observer->message_id_ = host->ExecuteDevToolsMethod(0, "Page.getFrameTree", nullptr);
    } else {
      observer->EvaluateScript(host);
    }
    return observer->message_id_ != 0 ? registration : nullptr;
  }

 private:
  enum class Step { kFrame, kWorld, kEvaluate };

  PageTranslationObserver(std::string script, Callback callback, bool await_promise)
      : script_(std::move(script)), callback_(std::move(callback)),
        await_promise_(await_promise) {}

  void Finish(std::string result = {}) {
    script_.clear();
    if (auto callback = std::exchange(callback_, {})) callback(std::move(result));
  }

  void EvaluateScript(CefRefPtr<CefBrowserHost> host, int context = 0) {
    auto params = CefDictionaryValue::Create();
    if (context) params->SetInt("contextId", context);
    params->SetString("expression", std::exchange(script_, {}));
    params->SetBool("returnByValue", true);
    params->SetBool("awaitPromise", await_promise_);
    step_ = Step::kEvaluate;
    message_id_ = host->ExecuteDevToolsMethod(0, "Runtime.evaluate", params);
  }

  void OnDevToolsMethodResult(CefRefPtr<CefBrowser> browser, int message_id,
                             bool success, const void* result,
                             size_t result_size) override {
    if (message_id != message_id_ || !callback_) return;
    if (!success || !result || result_size > kMaxScriptBytes) return Finish();
    auto value = CefParseJSON(CefString(std::string(
        static_cast<const char*>(result), result_size)), JSON_PARSER_RFC);
    if (!value || value->GetType() != VTYPE_DICTIONARY) return Finish();
    const auto data = value->GetDictionary();
    if (step_ == Step::kFrame) {
      const auto tree = data->GetDictionary("frameTree");
      const auto frame = tree ? tree->GetDictionary("frame") : nullptr;
      if (!frame || frame->GetString("id").empty()) return Finish();
      auto params = CefDictionaryValue::Create();
      params->SetString("frameId", frame->GetString("id"));
      params->SetString("worldName", "LightlyPageTranslation");
      step_ = Step::kWorld;
      message_id_ = browser->GetHost()->ExecuteDevToolsMethod(0, "Page.createIsolatedWorld", params);
    } else if (step_ == Step::kWorld) {
      const auto context = data->GetInt("executionContextId");
      if (context <= 0) return Finish();
      EvaluateScript(browser->GetHost(), context);
    } else {
      const auto evaluated = data->GetDictionary("result");
      if (!evaluated || data->HasKey("exceptionDetails")) return Finish();
      return Finish(evaluated->GetString("value").ToString());
    }
    if (message_id_ == 0) Finish();
  }

  void OnDevToolsAgentDetached(CefRefPtr<CefBrowser>) override { Finish(); }

  Step step_ = Step::kFrame;
  int message_id_ = 0;
  std::string script_;
  Callback callback_;
  const bool await_promise_;
  IMPLEMENT_REFCOUNTING(PageTranslationObserver);
};

}  // namespace lightly
