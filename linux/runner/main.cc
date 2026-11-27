#include "my_application.h"

#include "browser_host.h"
#include "include/base/cef_compiler_specific.h"
#include "include/cef_app.h"

#include <X11/Xlib.h>
#include <unistd.h>

namespace {

bool ConfirmRootLaunch() {
  XInitThreads();
  if (!gtk_init_check(nullptr, nullptr)) {
    g_printerr("以 root 启动「轻」需要图形会话和 --allow-root 启动参数。\n");
    return false;
  }

  auto* dialog = gtk_message_dialog_new(
      nullptr, GTK_DIALOG_MODAL, GTK_MESSAGE_WARNING, GTK_BUTTONS_CANCEL,
      "%s", "以 root 身份打开「轻」？");
  gtk_window_set_title(GTK_WINDOW(dialog), "轻 · root 启动");
  gtk_message_dialog_format_secondary_text(
      GTK_MESSAGE_DIALOG(dialog), "%s", "此模式会关闭 Chromium 的浏览器沙箱。");
  gtk_dialog_add_button(GTK_DIALOG(dialog), "以 root 身份打开", GTK_RESPONSE_ACCEPT);
  gtk_dialog_set_default_response(GTK_DIALOG(dialog), GTK_RESPONSE_CANCEL);
  const bool accepted = gtk_dialog_run(GTK_DIALOG(dialog)) == GTK_RESPONSE_ACCEPT;
  gtk_widget_destroy(dialog);
  return accepted;
}

}  // namespace

// CEF's forked Linux subprocesses can replace the inherited stack guard.
NO_STACK_PROTECTOR int main(int argc, char** argv) {
  const CefMainArgs cef_args(argc, argv);
  const auto cef_app = BrowserHost::CreateApp();
  const int subprocess_exit = CefExecuteProcess(cef_args, cef_app, nullptr);
  if (subprocess_exit >= 0) return subprocess_exit;

  // The browser pane is an X11 child window, including on XWayland desktops.
  gdk_set_allowed_backends("x11");
  // Chromium otherwise disables the GTK 3 OpenGL probe that Flutter needs.
  g_setenv("GDK_GL", "", FALSE);
  const bool running_as_root = geteuid() == 0;
  if (running_as_root && !g_strv_contains(argv + 1, "--allow-root") &&
      !ConfirmRootLaunch()) return 1;

  g_setenv("LOCALAPPDATA", g_get_user_data_dir(), FALSE);
  g_setenv("USERPROFILE", g_get_home_dir(), FALSE);
  if (const auto* downloads = g_get_user_special_dir(G_USER_DIRECTORY_DOWNLOAD)) {
    g_autofree gchar* directory = g_build_filename(downloads, "ClearDownload", nullptr);
    g_setenv("CLEAR_DOWNLOAD_DEFAULT_DIR", directory, FALSE);
  }
  if (!BrowserHost::Initialize(cef_args, running_as_root, cef_app)) return 1;
  g_autoptr(MyApplication) app = my_application_new();
  const int status = g_application_run(G_APPLICATION(app), argc, argv);
  BrowserHost::Shutdown();
  return status;
}
