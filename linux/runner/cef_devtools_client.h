#ifndef RUNNER_CEF_DEVTOOLS_CLIENT_H_
#define RUNNER_CEF_DEVTOOLS_CLIENT_H_

#include "../../native/cef_devtools_dock_menu.h"
#include "include/cef_client.h"
#include "include/cef_devtools_message_observer.h"
#include "include/cef_parser.h"

#include <functional>
#include <string>
#include <utility>

inline constexpr int kDevToolsShortcut = 123;  // CEF uses the Windows key code for F12.

inline bool IsDevToolsShortcut(const CefKeyEvent& event) {
  return event.type == KEYEVENT_RAWKEYDOWN && event.windows_key_code == kDevToolsShortcut &&
         !(event.modifiers & (EVENTFLAG_CONTROL_DOWN | EVENTFLAG_SHIFT_DOWN |
                              EVENTFLAG_ALT_DOWN | EVENTFLAG_COMMAND_DOWN));
}

inline void EvaluateDevToolsFrontend(CefRefPtr<CefBrowser> browser,
                                     const std::string& script) {
  auto params = CefDictionaryValue::Create();
  params->SetString("expression", script);
  browser->GetHost()->ExecuteDevToolsMethod(0, "Runtime.evaluate", params);
}

class CefDevToolsClient final : public CefClient,
                                public CefLifeSpanHandler,
                                public CefLoadHandler,
                                public CefDevToolsMessageObserver,
                                public CefKeyboardHandler {
 public:
  using BrowserChanged = std::function<bool(CefRefPtr<CefBrowser>, bool)>;
  using Command = std::function<void(const std::string&)>;

  CefDevToolsClient(BrowserChanged browser_changed, Command command)
      : browser_changed_(std::move(browser_changed)), command_(std::move(command)) {}

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override { return this; }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    if (!browser_changed_(browser, true)) return;
    const auto host = browser->GetHost();
    registration_ = host->AddDevToolsMessageObserver(this);
    host->ExecuteDevToolsMethod(0, "Runtime.enable", nullptr);
    auto binding = CefDictionaryValue::Create();
    binding->SetString("name", kDevToolsDockBinding);
    host->ExecuteDevToolsMethod(0, "Runtime.addBinding", binding);
    auto source = CefDictionaryValue::Create();
    source->SetString("source", kDevToolsDockMenu);
    source->SetBool("runImmediately", true);
    host->ExecuteDevToolsMethod(0, "Page.addScriptToEvaluateOnNewDocument", source);
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    registration_ = nullptr;
    browser_changed_(browser, false);
  }

  void OnLoadEnd(CefRefPtr<CefBrowser> browser, CefRefPtr<CefFrame> frame, int) override {
    if (frame->IsMain() && frame->GetURL().ToString().starts_with(kDevToolsFrontendPrefix)) {
      EvaluateDevToolsFrontend(browser, kDevToolsDockMenu);
    }
  }

  void OnDevToolsEvent(CefRefPtr<CefBrowser> browser, const CefString& method,
                       const void* params, size_t size) override {
    if (method != "Runtime.bindingCalled" || !params || size > 512) return;
    const auto frame = browser->GetMainFrame();
    if (!frame || !frame->GetURL().ToString().starts_with(kDevToolsFrontendPrefix)) return;
    const auto event = CefParseJSON(std::string(static_cast<const char*>(params), size),
                                    JSON_PARSER_RFC);
    if (!event || event->GetType() != VTYPE_DICTIONARY) return;
    const auto entry = event->GetDictionary();
    if (entry->GetString("name") == kDevToolsDockBinding) {
      command_(entry->GetString("payload").ToString());
    }
  }

  bool OnPreKeyEvent(CefRefPtr<CefBrowser>, const CefKeyEvent& event,
                     CefEventHandle, bool*) override {
    if (!IsDevToolsShortcut(event)) return false;
    if (!(event.modifiers & EVENTFLAG_IS_REPEAT)) command_("shortcut");
    return true;
  }

 private:
  BrowserChanged browser_changed_;
  Command command_;
  CefRefPtr<CefRegistration> registration_;
  IMPLEMENT_REFCOUNTING(CefDevToolsClient);
};

#endif
