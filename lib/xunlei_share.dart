import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'cloud_share.dart';
import 'native_dialog.dart';

Future<void> showXunleiShare(
  BuildContext context,
  CloudShare share, {
  Future<bool?> Function(WidgetBuilder builder)? present,
}) async {
  Widget buildDialog(BuildContext context) => AlertDialog(
    title: const Text('迅雷网盘分享'),
    content: const Text('打开迅雷官方分享页后，可以进入文件夹并勾选文件。文件由迅雷客户端下载，下载位置以迅雷设置为准。'),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context, false),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, true),
        child: const Text('打开分享页'),
      ),
    ],
  );
  final open =
      await (present?.call(buildDialog) ??
          showAppDialog<bool>(
            context: context,
            useRootNavigator: false,
            builder: buildDialog,
          ));
  if (open != true || !context.mounted) return;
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
