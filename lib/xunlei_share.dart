import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'cloud_share.dart';

Future<void> openXunleiShare(BuildContext context, CloudShare share) async {
  if (!context.mounted) return;
  const channel = MethodChannel('clear_download/explorer');
  try {
    await channel.invokeMethod<void>('openXunleiShare', {
      'id': share.id,
      'passcode': share.passcode ?? '',
    });
  } catch (error) {
    if (error is! PlatformException && error is! MissingPluginException) {
      rethrow;
    }
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text('无法打开迅雷分享页，请检查系统浏览器后重试。')));
  }
}
