#include "windows_default_browser.h"

#include <shellapi.h>
#include <shlobj.h>

#include <string>

namespace {
constexpr wchar_t kRegisteredApplications[] = L"Software\\RegisteredApplications";
constexpr wchar_t kClient[] = L"Software\\Clients\\StartMenuInternet\\Lightly";
constexpr wchar_t kCapabilities[] = L"Software\\Clients\\StartMenuInternet\\Lightly\\Capabilities";
constexpr wchar_t kAssociations[] = L"Software\\Clients\\StartMenuInternet\\Lightly\\Capabilities\\URLAssociations";
constexpr wchar_t kProtocol[] = L"Software\\Classes\\LightlyURL";
constexpr wchar_t kProtocolCommand[] = L"Software\\Classes\\LightlyURL\\shell\\open\\command";
constexpr wchar_t kProgId[] = L"LightlyURL";
constexpr wchar_t kDisplayName[] = L"\u8F7B";

std::wstring ReadUserValue(const wchar_t* key, const wchar_t* name) {
  DWORD bytes = 0;
  if (RegGetValueW(HKEY_CURRENT_USER, key, name, RRF_RT_REG_SZ, nullptr,
                   nullptr, &bytes) != ERROR_SUCCESS ||
      bytes < sizeof(wchar_t) || bytes > 131072) return {};
  std::wstring value(bytes / sizeof(wchar_t), L'\0');
  if (RegGetValueW(HKEY_CURRENT_USER, key, name, RRF_RT_REG_SZ, nullptr,
                   value.data(), &bytes) != ERROR_SUCCESS) return {};
  const auto end = value.find(L'\0');
  if (end == std::wstring::npos) return {};
  value.resize(end);
  return value;
}

bool HasBrowserRegistration() {
  if (ReadUserValue(kRegisteredApplications, L"Lightly") != kCapabilities ||
      ReadUserValue(kAssociations, L"http") != kProgId ||
      ReadUserValue(kAssociations, L"https") != kProgId) return false;
  const auto command = ReadUserValue(kProtocolCommand, nullptr);
  if (!command.starts_with(L'"')) return false;
  const auto end = command.find(L'"', 1);
  if (end == std::wstring::npos ||
      command.substr(end + 1) != L" --open-url \"%1\"") return false;
  const DWORD attributes = GetFileAttributesW(command.substr(1, end - 1).c_str());
  return attributes != INVALID_FILE_ATTRIBUTES && !(attributes & FILE_ATTRIBUTE_DIRECTORY);
}

bool RegisterBrowser() {
  if (HasBrowserRegistration()) return true;
  wchar_t path[32768]{};
  const DWORD length = GetModuleFileNameW(nullptr, path, ARRAYSIZE(path));
  if (!length || length >= ARRAYSIZE(path)) return false;
  const auto executable = L"\"" + std::wstring(path, length) + L"\"";
  const auto icon = executable + L",0";
  // Match the installer's ProgID. Write the registration entry last so
  // Settings only discovers the app once its URL handler is ready.
  const struct {
    std::wstring key;
    const wchar_t* name;
    std::wstring value;
  } entries[] = {
      {kClient, nullptr, kDisplayName},
      {std::wstring(kClient) + L"\\DefaultIcon", nullptr, icon},
      {std::wstring(kClient) + L"\\shell\\open\\command", nullptr, executable},
      {kCapabilities, L"ApplicationName", kDisplayName},
      {kCapabilities, L"ApplicationDescription", L"\u8F7B\u6D4F\u89C8\u5668"},
      {kCapabilities, L"ApplicationIcon", icon},
      {std::wstring(kCapabilities) + L"\\StartMenu", L"StartMenuInternet", L"Lightly"},
      {kAssociations, L"http", kProgId},
      {kAssociations, L"https", kProgId},
      {kProtocol, nullptr, L"\u8F7B\u7F51\u9875\u94FE\u63A5"},
      {kProtocol, L"URL Protocol", L""},
      {std::wstring(kProtocol) + L"\\DefaultIcon", nullptr, icon},
      {kProtocolCommand, nullptr, executable + L" --open-url \"%1\""},
      {kRegisteredApplications, L"Lightly", kCapabilities},
  };
  for (const auto& entry : entries) {
    if (RegSetKeyValueW(HKEY_CURRENT_USER, entry.key.c_str(), entry.name,
                        REG_SZ, entry.value.c_str(),
                        static_cast<DWORD>((entry.value.size() + 1) * sizeof(wchar_t))) != ERROR_SUCCESS) {
      return false;
    }
  }
  SHChangeNotify(SHCNE_ASSOCCHANGED, SHCNF_IDLIST, nullptr, nullptr);
  return true;
}
}  // namespace

const char* OpenDefaultBrowserSettings(HWND owner) {
  if (!RegisterBrowser()) return "browser_registration_failed";
  auto opened = ShellExecuteW(owner, L"open",
      L"ms-settings:defaultapps?registeredAppUser=Lightly", nullptr, nullptr, SW_SHOWNORMAL);
  if (reinterpret_cast<INT_PTR>(opened) <= 32) {
    opened = ShellExecuteW(owner, L"open", L"ms-settings:defaultapps",
                          nullptr, nullptr, SW_SHOWNORMAL);
  }
  return reinterpret_cast<INT_PTR>(opened) > 32
      ? nullptr : "default_browser_settings_unavailable";
}
