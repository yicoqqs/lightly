#include <windows.h>

#include <iostream>
#include <string>

#include "uninstall_cleanup.h"

bool Exists(const std::wstring& path) { return GetFileAttributesW(path.c_str()) != INVALID_FILE_ATTRIBUTES; }
bool WriteFixture(const std::wstring& path) {
  const auto file = CreateFileW(path.c_str(), GENERIC_WRITE, 0, nullptr, CREATE_NEW, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (file == INVALID_HANDLE_VALUE) return false;
  DWORD size = 0;
  const char data[] = "fixture";
  const bool ok = WriteFile(file, data, sizeof(data), &size, nullptr) != 0;
  CloseHandle(file);
  return ok;
}

int wmain(int count, wchar_t* args[]) {
  if (count != 2) return 2;
  const std::wstring fixture(args[1]);
  // The executable only accepts isolated workspace build fixtures, never a
  // Windows user profile. No Windows credential API is linked/called here.
  if (fixture.find(L"\\build\\uninstall-cleanup-test-") == std::wstring::npos ||
      fixture.find(L"..") != std::wstring::npos || !Exists(fixture)) return 3;
  const auto profile = fixture + L"\\profile";
  const auto outside = fixture + L"\\outside";
  if (!Exists(profile + L"\\CefBrowser\\External") || !Exists(fixture + L"\\profile-link")) return 4;
  if (!WriteFixture(profile + L"\\bookmarks.json") ||
      !WriteFixture(profile + L"\\sync-config.json") ||
      !WriteFixture(profile + L"\\sync-state-v2.json.123.tmp") ||
      !WriteFixture(profile + L"\\settings.json.lock") ||
      !WriteFixture(profile + L"\\downloaded.zip") ||
      !WriteFixture(profile + L"\\Downloads\\saved.txt") ||
      !WriteFixture(profile + L"\\CefBrowser\\cookies.txt") ||
      !WriteFixture(outside + L"\\keep.txt")) return 5;

  // A redirected profile root must be refused; its target must be unchanged.
  if (uninstall_cleanup::RemoveOwnedProfile(fixture + L"\\profile-link") ||
      !Exists(outside + L"\\keep.txt")) return 6;
  if (!uninstall_cleanup::RemoveOwnedProfile(profile)) return 7;
  if (Exists(profile + L"\\bookmarks.json") || Exists(profile + L"\\sync-config.json") ||
      Exists(profile + L"\\sync-state-v2.json.123.tmp") || Exists(profile + L"\\settings.json.lock") ||
      Exists(profile + L"\\CefBrowser")) return 8;
  if (!Exists(profile + L"\\downloaded.zip") || !Exists(profile + L"\\Downloads\\saved.txt") ||
      !Exists(outside + L"\\keep.txt")) return 9;
  // Idempotence: repeated cleanup leaves retained files alone.
  if (!uninstall_cleanup::RemoveOwnedProfile(profile)) return 10;
  if (!WriteFixture(profile + L"\\browser-settings.json")) return 12;
  const auto locked = CreateFileW((profile + L"\\browser-settings.json").c_str(), GENERIC_READ,
                                 FILE_SHARE_READ, nullptr, OPEN_EXISTING, FILE_ATTRIBUTE_NORMAL, nullptr);
  if (locked == INVALID_HANDLE_VALUE) return 13;
  const bool reported_failure = !uninstall_cleanup::RemoveOwnedProfile(profile);
  CloseHandle(locked);
  if (!reported_failure || !Exists(profile + L"\\browser-settings.json") ||
      !uninstall_cleanup::RemoveOwnedProfile(profile)) return 14;
  const std::wstring prefix = L"ClearDownload/BrowserPassword/";
  if (!uninstall_cleanup::IsOwnedCredential(prefix + std::wstring(32, L'a')) ||
      !uninstall_cleanup::IsOwnedCredential(prefix + std::wstring(32, L'f')) ||
      uninstall_cleanup::IsOwnedCredential(L"OtherApp/BrowserPassword/" + std::wstring(32, L'a')) ||
      uninstall_cleanup::IsOwnedCredential(prefix + L"invalid") ||
      uninstall_cleanup::IsOwnedCredential(prefix + std::wstring(33, L'f'))) return 11;
  std::cout << "PASS: owned data removed; downloads retained; reparse targets preserved; credential scope restricted.\n";
  return 0;
}
