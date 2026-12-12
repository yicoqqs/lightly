#ifndef RUNNER_WINDOWS_DEFAULT_BROWSER_H_
#define RUNNER_WINDOWS_DEFAULT_BROWSER_H_

#include <windows.h>

// Returns an error code on failure, or nullptr after opening Windows Settings.
const char* OpenDefaultBrowserSettings(HWND owner);

#endif  // RUNNER_WINDOWS_DEFAULT_BROWSER_H_
