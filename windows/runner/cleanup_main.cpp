#include <windows.h>
#include <shlobj.h>
#include <shellapi.h>
#include <wincred.h>

#include <string>

#include "uninstall_cleanup.h"

namespace {
constexpr wchar_t kAppMutex[] = L"Local\\ClearDownload_7D531805_8E7B_4D22_91B3_AFE779EF8CE0";
constexpr wchar_t kCredentialMutex[] = L"Local\\ClearDownload_CredentialCleanup";

int ClearLoginCredentials() {
  const auto mutex = CreateMutexW(nullptr, FALSE, kCredentialMutex);
  if (!mutex) return 3;
  if (GetLastError() == ERROR_ALREADY_EXISTS) { CloseHandle(mutex); return 3; }
  DWORD count = 0;
  PCREDENTIALW* credentials = nullptr;
  bool ok = true;
  if (CredEnumerateW(L"ClearDownload/BrowserPassword/*", 0, &count, &credentials)) {
    for (DWORD i = 0; i < count; ++i) {
      const auto* item = credentials[i];
      if (item->Type == CRED_TYPE_GENERIC && item->TargetName &&
          uninstall_cleanup::IsOwnedCredential(item->TargetName) &&
          !CredDeleteW(item->TargetName, CRED_TYPE_GENERIC, 0) && GetLastError() != ERROR_NOT_FOUND) ok = false;
    }
    CredFree(credentials);
  } else if (GetLastError() != ERROR_NOT_FOUND) ok = false;
  CloseHandle(mutex);
  return ok ? 0 : 5;
}

int PurgeCurrentUser() {
  // Hold the same mutex as the browser, preventing it from restarting sync
  // while local configuration is being removed. Never close a user's window.
  const auto mutex = CreateMutexW(nullptr, FALSE, kAppMutex);
  if (!mutex) return 3;
  if (GetLastError() == ERROR_ALREADY_EXISTS) { CloseHandle(mutex); return 3; }
  PWSTR local = nullptr;
  if (FAILED(SHGetKnownFolderPath(FOLDERID_LocalAppData, 0, nullptr, &local))) {
    CloseHandle(mutex); return 4;
  }
  const std::wstring root = std::wstring(local) + L"\\ClearDownload";
  CoTaskMemFree(local);
  if (!uninstall_cleanup::RemoveOwnedProfile(root)) { CloseHandle(mutex); return 6; }

  const int credential_result = ClearLoginCredentials();
  CloseHandle(mutex);
  return credential_result;
}
}  // namespace

int APIENTRY wWinMain(HINSTANCE, HINSTANCE, PWSTR, int) {
  int count = 0;
  const auto args = CommandLineToArgvW(GetCommandLineW(), &count);
  const std::wstring action = args && count == 2 ? args[1] : L"";
  if (args) LocalFree(args);
  if (action == L"--purge-user-data") return PurgeCurrentUser();
  if (action == L"--clear-login-credentials") return ClearLoginCredentials();
  return 2;
}
