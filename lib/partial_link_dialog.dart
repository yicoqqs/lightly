import 'package:flutter/material.dart';

import 'native_dialog.dart';
import 'transfer_format.dart';

Future<bool?> showPartialExportDialog(BuildContext context, String host) {
  return showAppDialog<bool>(
    context: context,
    builder: (ctx) => WindowAlertDialog(
      title: const Text('随文件携带下载链接？'),
      constraints: const BoxConstraints.tightFor(width: 460),
      scrollable: true,
      content: Text(
        '来自 $host 的链接可能含有临时授权。携带后，另一台设备可直接续传。'
        '链接会明文保存在续传文件里，拿到文件的人也可能使用它，请只发给可信设备。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('取消'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx, false),
          child: const Text('仅传进度'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, true),
          child: const Text('携带链接'),
        ),
      ],
    ),
  );
}

Uri? _sourceUri(String? value) {
  if (value == null ||
      value.contains(RegExp(r'[\x00-\x20\\]')) ||
      !(value.startsWith('https://') || value.startsWith('http://'))) {
    return null;
  }
  final uri = Uri.tryParse(value);
  if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty) return null;
  return uri;
}

Future<String?> showPartialResumeDialog(
  BuildContext context, {
  required Map<String, dynamic> manifest,
  required String directory,
  required bool cached,
  String? recovered,
}) {
  final name = manifest['name'] as String;
  final done = manifest['completed'] as int;
  final total = manifest['total'] as int;
  final source = manifest['source'] as String?;
  final original = _sourceUri(source) != null ? source : recovered;
  final uri = _sourceUri(original);
  var manual = uri == null;
  var replacement = '';
  final form = GlobalKey<FormState>();

  return showAppDialog<String>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (context, update) => WindowAlertDialog(
        title: const Text('继续未完成的下载'),
        constraints: const BoxConstraints.tightFor(width: 520),
        scrollable: true,
        content: Form(
          key: form,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(name, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 12),
              LinearProgressIndicator(value: done / total),
              const SizedBox(height: 8),
              Text(
                '已下载 ${formatTransferBytes(done)} / ${formatTransferBytes(total)} · ${(100 * done / total).toStringAsFixed(1)}%',
              ),
              const SizedBox(height: 16),
              if (cached) const Text('此文件位于临时缓存，将复制到下载目录后续传。'),
              Text('保存到 $directory'),
              const SizedBox(height: 8),
              if (uri != null) ...[
                Row(
                  children: [
                    Icon(
                      Icons.link,
                      size: 18,
                      color: Theme.of(context).colorScheme.primary,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(uri.origin, textDirection: TextDirection.ltr),
                    ),
                    TextButton(
                      onPressed: () => update(() {
                        manual = !manual;
                        replacement = '';
                      }),
                      child: Text(manual ? '使用原链接' : '更换链接'),
                    ),
                  ],
                ),
                if (source == null) const Text('已从本机的匹配任务找回下载链接。'),
              ] else
                const Text('未找到可用链接。可在原设备用新版「定位续传文件」重新复制，或在下方粘贴同一文件的直链。'),
              if (manual) ...[
                const SizedBox(height: 12),
                TextFormField(
                  autofocus: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(labelText: '下载直链'),
                  onChanged: (v) => replacement = v.trim(),
                  validator: (v) => _sourceUri(v?.trim()) == null
                      ? '请提供有效的 HTTP 或 HTTPS 下载直链'
                      : null,
                ),
              ],
              const SizedBox(height: 12),
              Text(
                manifest['checksums'] == null
                    ? '此文件缺少分段校验记录，续传前需核对已有内容。'
                    : '请只接续来自可信设备的文件。下载完成前会检查文件完整性。',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () {
              if (form.currentState!.validate()) {
                // Keep the exact signature and query encoding used by the sender.
                Navigator.pop(ctx, manual ? replacement : original);
              }
            },
            child: const Text('继续下载'),
          ),
        ],
      ),
    ),
  );
}
