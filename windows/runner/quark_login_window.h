#ifndef RUNNER_QUARK_LOGIN_WINDOW_H_
#define RUNNER_QUARK_LOGIN_WINDOW_H_

#include <flutter/encodable_value.h>
#include <flutter/method_result.h>
#include <windows.h>

#include <memory>

enum class LoginSite { Quark, Uc, Bilibili, Douyin };
void ReadDouyinBrowserSession(
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);
void ReadBilibiliBrowserSession(
    std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result);

class QuarkLoginWindow {
 public:
  virtual ~QuarkLoginWindow() = default;
  virtual bool IsOpen() const = 0;
  virtual void Close() = 0;

  static std::shared_ptr<QuarkLoginWindow> Open(
      HWND owner,
      std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result,
      LoginSite site);
};

#endif
