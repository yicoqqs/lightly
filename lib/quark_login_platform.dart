import 'package:flutter/services.dart';

import 'download_engine.dart';

const quarkLoginChannel = MethodChannel('clear_download/quark_login');

class QuarkLoginPlatform {
  const QuarkLoginPlatform(this.engine);

  final DownloadEngine engine;

  Future<String?> openBrowser() => quarkLoginChannel.invokeMethod<String>('open');
  Future<String?> account() => engine.quarkAccount();
  Future<String?> previewCookie() => engine.quarkPreviewCookie();
  Future<String> save(String name, String cookie) =>
      engine.saveQuarkAccount(name, cookie);
  Future<void> clear() => engine.clearQuarkAccount();
}
