import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'browser_chrome.dart';
import 'floating_dialog.dart';

class BrowserAboutDialog extends StatefulWidget {
  const BrowserAboutDialog({super.key});

  @override
  State<BrowserAboutDialog> createState() => _BrowserAboutDialogState();
}

class _BrowserAboutDialogState extends State<BrowserAboutDialog> {
  bool? _copied;

  Future<void> _copyVersion(String name, String? build) async {
    final version = build == null ? name : '$name+$build';
    try {
      await Clipboard.setData(ClipboardData(text: version));
      if (mounted) setState(() => _copied = true);
    } on Exception {
      if (mounted) setState(() => _copied = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return WindowAlertDialog(
      title: Text(BrowserCommand.about.label),
      constraints: const BoxConstraints.tightFor(width: 360),
      scrollable: true,
      contentPadding: const EdgeInsets.all(24),
      content: Row(
        children: [
          Image.asset(
            'assets/red-pony-swallow.png',
            width: 52,
            height: 52,
            excludeFromSemantics: true,
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '版本 ${appBuildName ?? '未知'}',
                  style: theme.textTheme.titleMedium,
                ),
                if (appBuildNumber case final number?) ...[
                  const SizedBox(height: 4),
                  Text(
                    '构建号 $number',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (appBuildName case final name?)
            IconButton(
              tooltip: switch (_copied) {
                true => '版本号已复制',
                false => '复制失败，点击重试',
                null => '复制版本号',
              },
              onPressed: () => _copyVersion(name, appBuildNumber),
              icon: Icon(switch (_copied) {
                true => Icons.check_rounded,
                false => Icons.error_outline,
                null => Icons.content_copy_rounded,
              }, size: 20),
            ),
        ],
      ),
    );
  }
}
