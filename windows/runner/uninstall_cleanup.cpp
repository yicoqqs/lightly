#include "uninstall_cleanup.h"

#include <windows.h>

#include <algorithm>
#include <cwctype>
#include <iterator>
#include <string>

namespace uninstall_cleanup {
namespace {
bool Absent(DWORD error) {
  return error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND;
}

bool OwnedFile(std::wstring name) {
  std::transform(name.begin(), name.end(), name.begin(), [](wchar_t c) {
    return static_cast<wchar_t>(std::towlower(c));
  });
  constexpr const wchar_t* names[] = {
      L"bookmarks.json", L"bookmarks-bar.json", L"browser-settings.json",
      L"browser-history.json", L"video-playback-records.json", L"settings.json", L"tasks.json",
      L"sync-config.json", L"sync-device.json", L"sync-baseline.json",
      L"sync-state-v2.json", L"sync-outbox-v2.json", L"sync-pending.json",
      L"sync-run", L"passwords-changed", L"browser-data-reset"};
  for (const auto* known : names) {
    const std::wstring base(known);
    if (name == base || name == base + L".lock" || name == base + L".tmp") {
      return true;
    }
    if (name.size() > base.size() + 5 && name.compare(0, base.size() + 1, base + L".") == 0 &&
        name.compare(name.size() - 4, 4, L".tmp") == 0) {
      const auto pid = name.substr(base.size() + 1, name.size() - base.size() - 5);
      if (!pid.empty() && std::all_of(pid.begin(), pid.end(), [](wchar_t c) { return c >= L'0' && c <= L'9'; })) {
        return true;
      }
    }
  }
  return false;
}

HANDLE OpenPinnedDirectory(const std::wstring& path) {
  return CreateFileW(path.c_str(), FILE_LIST_DIRECTORY | FILE_READ_ATTRIBUTES,
                     FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_EXISTING,
                     FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT, nullptr);
}
}  // namespace

bool IsOwnedCredential(const std::wstring& target) {
  const std::wstring prefix = L"ClearDownload/BrowserPassword/";
  if (target.size() != prefix.size() + 32 || target.compare(0, prefix.size(), prefix) != 0) return false;
  return std::all_of(target.begin() + prefix.size(), target.end(), [](wchar_t c) {
    return (c >= L'0' && c <= L'9') || (c >= L'a' && c <= L'f');
  });
}

bool RemoveTreeNoFollow(const std::wstring& path) {
  const auto directory = OpenPinnedDirectory(path);
  if (directory == INVALID_HANDLE_VALUE) return Absent(GetLastError());
  BY_HANDLE_FILE_INFORMATION info{};
  if (!GetFileInformationByHandle(directory, &info)) { CloseHandle(directory); return false; }
  if ((info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0) {
    CloseHandle(directory);
    return RemoveDirectoryW(path.c_str()) != 0 || Absent(GetLastError());
  }
  if ((info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0) { CloseHandle(directory); return false; }
  WIN32_FIND_DATAW item{};
  const auto search = FindFirstFileW((path + L"\\*").c_str(), &item);
  bool ok = true;
  if (search != INVALID_HANDLE_VALUE) {
    do {
      const std::wstring name(item.cFileName);
      if (name == L"." || name == L"..") continue;
      const auto child = path + L"\\" + name;
      if ((item.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
        if (!RemoveTreeNoFollow(child)) ok = false;
      } else if (!DeleteFileW(child.c_str()) && !Absent(GetLastError())) {
        ok = false;
      }
    } while (FindNextFileW(search, &item));
    if (GetLastError() != ERROR_NO_MORE_FILES) ok = false;
    FindClose(search);
  } else if (!Absent(GetLastError())) {
    ok = false;
  }
  CloseHandle(directory);
  return ok && (RemoveDirectoryW(path.c_str()) != 0 || Absent(GetLastError()));
}

bool RemoveOwnedProfile(const std::wstring& root) {
  const auto directory = OpenPinnedDirectory(root);
  if (directory == INVALID_HANDLE_VALUE) return Absent(GetLastError());
  BY_HANDLE_FILE_INFORMATION info{};
  if (!GetFileInformationByHandle(directory, &info) ||
      (info.dwFileAttributes & FILE_ATTRIBUTE_REPARSE_POINT) != 0 ||
      (info.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) == 0) {
    CloseHandle(directory);
    return false;
  }
  WIN32_FIND_DATAW item{};
  const auto search = FindFirstFileW((root + L"\\*").c_str(), &item);
  bool ok = true;
  if (search != INVALID_HANDLE_VALUE) {
    do {
      const std::wstring name(item.cFileName);
      const auto path = root + L"\\" + name;
      if ((item.dwFileAttributes & FILE_ATTRIBUTE_DIRECTORY) != 0) {
        if (_wcsicmp(name.c_str(), L"CefBrowser") == 0 && !RemoveTreeNoFollow(path)) ok = false;
      } else if (OwnedFile(name) && !DeleteFileW(path.c_str()) && !Absent(GetLastError())) {
        ok = false;
      }
    } while (FindNextFileW(search, &item));
    if (GetLastError() != ERROR_NO_MORE_FILES) ok = false;
    FindClose(search);
  } else if (!Absent(GetLastError())) {
    ok = false;
  }
  CloseHandle(directory);
  // The remaining directory may contain downloaded or user-created files.
  // An empty directory can be removed; a nonempty directory is retained.
  RemoveDirectoryW(root.c_str());
  return ok;
}
}  // namespace uninstall_cleanup
