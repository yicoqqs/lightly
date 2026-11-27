import 'dart:io';

import 'android_storage.dart';
import 'download_engine.dart';

class QuarkLoginPlatform {
  const QuarkLoginPlatform(this.engine);

  final DownloadEngine engine;
  static const _channel = androidQuarkLogin;

  Future<String?> openBrowser() => _channel.invokeMethod<String>('open');

  Future<String?> account() => Platform.isAndroid
      ? _channel.invokeMethod<String>('account')
      : engine.quarkAccount();

  Future<String?> previewCookie() => Platform.isAndroid
      ? _channel.invokeMethod<String>('previewCookie')
      : engine.quarkPreviewCookie();

  Future<String> save(String name, String cookie) async {
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('save', {
        'name': name,
        'cookie': cookie,
      });
      await engine.updateAndroidQuarkSession();
      return name;
    }
    return engine.saveQuarkAccount(name, cookie);
  }

  Future<void> clear() async {
    if (Platform.isAndroid) {
      await _channel.invokeMethod<void>('clear');
      await engine.updateAndroidQuarkSession();
    } else {
      await engine.clearQuarkAccount();
    }
  }
}
