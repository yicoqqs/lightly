#pragma once

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

#include "include/cef_app.h"

class BrowserHost {
 public:
  static CefRefPtr<CefApp> CreateApp();
  static bool Initialize(const CefMainArgs& args, bool running_as_root,
                         CefRefPtr<CefApp> app);
  static void Shutdown();
  static void Attach(GtkWindow* window, FlView* view, bool downloads,
                     bool private_window);
};
