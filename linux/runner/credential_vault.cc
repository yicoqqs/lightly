#include "credential_vault.h"

#include <gio/gio.h>

#include <string_view>

namespace {

void RespondError(FlMethodCall* call, const char* message) {
  fl_method_call_respond_error(call, "linux_credential_store", message, nullptr,
                               nullptr);
}

void Complete(GObject* source, GAsyncResult* result, gpointer user_data) {
  g_autoptr(FlMethodCall) call = FL_METHOD_CALL(user_data);
  auto* child = G_SUBPROCESS(source);
  g_autoptr(GBytes) output = nullptr;
  if (!g_subprocess_communicate_finish(child, result, &output, nullptr, nullptr) ||
      !g_subprocess_get_successful(child)) {
    RespondError(call, "无法读取或保存本机凭据。请确认系统密钥环已运行并解锁。");
    return;
  }
  g_autoptr(FlJsonMessageCodec) codec = fl_json_message_codec_new();
  g_autoptr(FlValue) response = fl_message_codec_decode_message(
      FL_MESSAGE_CODEC(codec), output, nullptr);
  if (!response) {
    RespondError(call, "系统密钥环返回了无效的凭据结果。");
    return;
  }
  fl_method_call_respond_success(call, response, nullptr);
}

void Handle(FlMethodChannel*, FlMethodCall* call, gpointer) {
  const char* name = fl_method_call_get_name(call);
  const std::string_view method(name);
  if (method != "list" && method != "read" && method != "save" &&
      method != "delete" && method != "clear") {
    fl_method_call_respond_not_implemented(call, nullptr);
    return;
  }

  const char* local = g_getenv("LOCALAPPDATA");
  g_autofree gchar* profile = g_build_filename(
      local ? local : g_get_user_data_dir(), "ClearDownload", nullptr);
  g_autofree gchar* executable = g_file_read_link("/proc/self/exe", nullptr);
  if (!executable) {
    RespondError(call, "无法找到本机凭据程序。");
    return;
  }
  g_autofree gchar* bin_directory = g_path_get_dirname(executable);
  g_autofree gchar* bundled = g_build_filename(bin_directory, "clear_http_engine", nullptr);
  const char* engine = g_getenv("CLEAR_DOWNLOAD_ENGINE_PATH");
  if (!engine) engine = g_getenv("CLEAR_DOWNLOAD_HTTP_ENGINE_PATH");
  if (!engine) engine = bundled;

  g_autoptr(FlJsonMessageCodec) codec = fl_json_message_codec_new();
  auto* args = fl_method_call_get_args(call);
  g_autoptr(FlValue) empty = args ? nullptr : fl_value_new_null();
  g_autoptr(GBytes) input = fl_message_codec_encode_message(
      FL_MESSAGE_CODEC(codec), args ? args : empty, nullptr);
  if (!input) {
    RespondError(call, "无法读取凭据参数。");
    return;
  }
  const gchar* argv[] = {engine, "--browser-credentials", profile, name, nullptr};
  g_autoptr(GSubprocess) child = g_subprocess_newv(
      argv, static_cast<GSubprocessFlags>(G_SUBPROCESS_FLAGS_STDIN_PIPE |
                                           G_SUBPROCESS_FLAGS_STDOUT_PIPE |
                                           G_SUBPROCESS_FLAGS_STDERR_SILENCE),
      nullptr);
  if (!child) {
    RespondError(call, "无法启动本机凭据程序。");
    return;
  }
  // Secrets travel over pipes. Running the keyring call out of process keeps
  // the window responsive while the system asks the user to unlock it.
  g_subprocess_communicate_async(child, method == "list" || method == "clear" ? nullptr : input,
                                 nullptr, Complete, g_object_ref(call));
}

}  // namespace

void RegisterCredentialVault(FlView* view) {
  auto* messenger = fl_engine_get_binary_messenger(fl_view_get_engine(view));
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  auto* channel = fl_method_channel_new(
      messenger, "clear_download/browser_passwords", FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, Handle, nullptr, nullptr);
  g_object_set_data_full(G_OBJECT(view), "lightly-credential-vault", channel, g_object_unref);
}
