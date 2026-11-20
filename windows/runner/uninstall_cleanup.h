#ifndef CLEAR_DOWNLOAD_UNINSTALL_CLEANUP_H_
#define CLEAR_DOWNLOAD_UNINSTALL_CLEANUP_H_

#include <string>

namespace uninstall_cleanup {
bool IsOwnedCredential(const std::wstring& target);
// Removes only known application-owned files/cache directories. Downloaded
// files and unrecognized paths are retained. Reparse points are never followed.
bool RemoveOwnedProfile(const std::wstring& root);
bool RemoveTreeNoFollow(const std::wstring& path);
}  // namespace uninstall_cleanup

#endif
