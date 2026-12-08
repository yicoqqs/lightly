#pragma once

#include <string_view>

namespace lightly {

inline bool IsExtensionManagementUrl(std::string_view url) {
  return url == "chrome://extensions" || url.starts_with("chrome://extensions/");
}

}  // namespace lightly
