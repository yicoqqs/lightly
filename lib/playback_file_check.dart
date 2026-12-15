import 'dart:io';

import 'package:flutter/material.dart';

import 'download_files.dart';
import 'native_dialog.dart';

typedef PlaybackFileCheck = ({String? identity, bool replaced});

/// The user may approve playback of a different file. This never extends
/// download cleanup permissions to a replacement at the same path.
Future<PlaybackFileCheck?> checkPlaybackFile(
  BuildContext context,
  String path,
  String? expected, {
  required bool casting,
}) async {
  if (expected == null && !casting) return (identity: null, replaced: false);
  final file = File(path);
  final current = await downloadFileIdentity(file);
  if (!context.mounted) return null;
  if (expected == null || current == expected) {
    return (identity: current, replaced: false);
  }
  final accepted = await showAppDialog<bool>(
    context: context,
    useRootNavigator: false,
    builder: (dialog) => WindowAlertDialog(
      title: Text(current == null ? '无法核对视频文件' : '视频文件已变更'),
      content: SizedBox(
        width: 410,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              file.uri.pathSegments.last,
              style: Theme.of(dialog).textTheme.titleSmall,
            ),
            const SizedBox(height: 6),
            SelectableText(path, style: Theme.of(dialog).textTheme.bodySmall),
            const SizedBox(height: 14),
            Text(
              current == null
                  ? '暂时无法确认文件身份，请检查文件是否可用。'
                  : '这个位置的视频已被修改或替换。继续后会从头${casting ? "投屏" : "播放"}，并重置这条记录的进度和投屏设置。',
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.pop(dialog, false),
          child: Text(current == null ? '关闭' : '取消'),
        ),
        if (current != null)
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: Text(casting ? '从头投屏' : '从头播放'),
          ),
      ],
    ),
  );
  if (accepted != true || !context.mounted || current == null) return null;
  if (!await matchesPlaybackFile(path, current)) {
    if (context.mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('视频文件再次变更，请重新打开')));
    }
    return null;
  }
  return (identity: current, replaced: true);
}

/// Called again after the user has spent time in the device picker.
Future<bool> matchesPlaybackFile(String path, String? expected) async =>
    expected == null || await downloadFileIdentity(File(path)) == expected;
