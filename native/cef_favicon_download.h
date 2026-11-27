#pragma once

#include "include/cef_browser.h"
#include "include/cef_image.h"
#include "include/cef_parser.h"

#include <cstdint>
#include <functional>
#include <utility>
#include <vector>

namespace lightly {

class FaviconDownload final : public CefDownloadImageCallback {
 public:
  explicit FaviconDownload(std::function<void(CefString)> done)
      : done_(std::move(done)) {}

  void OnDownloadImageFinished(const CefString&, int,
                               CefRefPtr<CefImage> image) override {
    if (!image || image->IsEmpty()) return;
    int width = 0, height = 0;
    auto png = image->GetAsPNG(1.0f, true, width, height);
    if (!png || !png->GetSize() || png->GetSize() > 65536) return;
    std::vector<uint8_t> bytes(png->GetSize());
    if (png->GetData(bytes.data(), bytes.size(), 0) == bytes.size()) {
      done_(CefBase64Encode(bytes.data(), bytes.size()));
    }
  }

 private:
  std::function<void(CefString)> done_;
  IMPLEMENT_REFCOUNTING(FaviconDownload);
};

}  // namespace lightly
