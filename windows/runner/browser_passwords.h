#ifndef RUNNER_BROWSER_PASSWORDS_H_
#define RUNNER_BROWSER_PASSWORDS_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_result.h>
#include <memory>
#include <string>

#include "include/cef_browser.h"

void RegisterBrowserPasswords(flutter::BinaryMessenger* messenger);
void CacheBrowserLoginIcon(CefRefPtr<CefBrowser> browser, const CefString& page,
                           const CefString& png);
void ShowBrowserLoginSuggestions(CefRefPtr<CefBrowser> browser,
                                 const std::string& origin, int x, int y,
                                 const std::wstring& query);
void HideBrowserLoginSuggestions(CefRefPtr<CefBrowser> browser, bool keep_pending = false);
void FillBrowserPassword(
    CefRefPtr<CefBrowser> browser, const std::string& id,
    std::weak_ptr<int> window_lifetime,
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

#endif
