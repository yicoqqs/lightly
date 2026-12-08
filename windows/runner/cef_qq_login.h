#ifndef RUNNER_CEF_QQ_LOGIN_H_
#define RUNNER_CEF_QQ_LOGIN_H_

#include "include/cef_request_context.h"
#include "include/cef_request_context_handler.h"

namespace lightly {

class QqLoginRequestContextHandler final : public CefRequestContextHandler {
 public:
  void OnRequestContextInitialized(
      CefRefPtr<CefRequestContext> context) override {
    constexpr char preference[] = "proxy_override_rules";
    if (!context->CanSetPreference(preference)) return;

    const auto current = context->GetPreference(preference);
    if (!current || current->GetType() != VTYPE_LIST) return;
    const auto rules = current->GetList();

    // Add a single destination rule so Chromium still follows the Windows
    // proxy for other requests and retains existing proxy rule priorities.
    const auto destinations = CefListValue::Create();
    destinations->SetString(0, "https://localhost.ptlogin2.qq.com");
    const auto proxy_list = CefListValue::Create();
    proxy_list->SetString(0, "DIRECT");
    const auto direct = CefDictionaryValue::Create();
    direct->SetList("DestinationMatchers", destinations);
    direct->SetList("ProxyList", proxy_list);
    for (size_t i = 0; i < rules->GetSize(); ++i) {
      const auto rule = rules->GetDictionary(i);
      if (rule && rule->IsEqual(direct)) return;
    }
    rules->SetDictionary(rules->GetSize(), direct);
    CefString error;
    context->SetPreference(preference, current, error);
  }

 private:
  IMPLEMENT_REFCOUNTING(QqLoginRequestContextHandler);
};

}  // namespace lightly

#endif  // RUNNER_CEF_QQ_LOGIN_H_
