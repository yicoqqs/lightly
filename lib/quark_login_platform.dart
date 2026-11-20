import 'dart:io';

import 'package:flutter/services.dart';

import 'download_engine.dart';

class QuarkLoginPlatform {
  const QuarkLoginPlatform(this.engine);

  final DownloadEngine engine;
  static const _channel = MethodChannel('clear_download/quark_login');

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
      return name;
    }
    return engine.saveQuarkAccount(name, cookie);
  }

  Future<void> clear() => Platform.isAndroid
      ? _channel.invokeMethod<void>('clear')
      : engine.clearQuarkAccount();
}
