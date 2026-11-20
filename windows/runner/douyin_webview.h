#ifndef RUNNER_DOUYIN_WEBVIEW_H_
#define RUNNER_DOUYIN_WEBVIEW_H_

#include <windows.h>
#include <flutter/encodable_value.h>
#include <flutter/method_result.h>

#include <memory>
#include <string>

class DouyinWebView {
 public:
  using Result = flutter::MethodResult<flutter::EncodableValue>;
  virtual ~DouyinWebView() = default;
  static std::shared_ptr<DouyinWebView> Start(
      HWND owner, const std::string& url, const std::string& script,
      std::unique_ptr<Result> result);
  virtual bool IsOpen() const = 0;
  virtual void Close() = 0;
};

#endif  // RUNNER_DOUYIN_WEBVIEW_H_
