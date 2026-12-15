import 'package:flutter/material.dart';

import 'cast_preferences.dart';
import 'cast_recovery.dart';
import 'native_dialog.dart';

String castClock(Duration value) {
  final seconds = value.inSeconds.clamp(0, 315360000);
  String pair(int part) => part.toString().padLeft(2, '0');
  final hours = seconds ~/ 3600;
  return '${hours > 0 ? "$hours:" : ""}${pair(seconds ~/ 60 % 60)}:${pair(seconds % 60)}';
}

typedef CastCloseChoice = ({CastCloseBehavior behavior, bool remember});

class CastCloseDialog extends StatefulWidget {
  const CastCloseDialog({
    super.key,
    required this.title,
    required this.device,
    required this.detail,
  });
  final String title;
  final String device;
  final String detail;

  @override
  State<CastCloseDialog> createState() => _CastCloseDialogState();
}

class _CastCloseDialogState extends State<CastCloseDialog> {
  bool remember = false;

  void choose(CastCloseBehavior choice) =>
      Navigator.pop(context, (behavior: choice, remember: remember));

  @override
  Widget build(BuildContext context) => WindowAlertDialog(
    title: const Text('正在投屏'),
    constraints: const BoxConstraints.tightFor(width: 460),
    scrollable: true,
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _CastSummary(
          device: widget.device,
          title: widget.title,
          detail: widget.detail,
        ),
        const SizedBox(height: 16),
        const Text('后台投屏会保留当前窗口和播放列表。再次打开轻或双击系统托盘图标，就能回到遥控器。'),
        CheckboxListTile(
          value: remember,
          onChanged: (v) => setState(() => remember = v == true),
          controlAffinity: ListTileControlAffinity.leading,
          contentPadding: EdgeInsets.zero,
          dense: true,
          title: const Text('记住我的选择'),
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      TextButton(
        onPressed: () => choose(CastCloseBehavior.exit),
        child: const Text('停止并退出'),
      ),
      FilledButton(
        onPressed: () => choose(CastCloseBehavior.background),
        autofocus: true,
        child: const Text('后台继续投屏'),
      ),
    ],
  );
}

enum CastHubAction { history, file, resume, forget, wireless }

class CastHubDialog extends StatelessWidget {
  const CastHubDialog({
    super.key,
    required this.recovery,
    required this.history,
    this.startup = false,
  });
  final CastRecovery? recovery;
  final bool history;
  final bool startup;

  @override
  Widget build(BuildContext context) {
    final last = recovery;
    final theme = Theme.of(context);
    void choose(CastHubAction action) => Navigator.pop(context, action);
    return WindowAlertDialog(
      title: Text(startup ? '上次投屏未结束' : '投屏到电视'),
      constraints: const BoxConstraints.tightFor(width: 440),
      scrollable: true,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (last != null) ...[
            _CastSummary(
              device: last.device,
              title: last.title,
              detail: [
                '上次播到 ${castClock(Duration(milliseconds: last.positionMs))}',
                if (last.recordId != null) last.speed.label,
                if (last.volume != null) '音量 ${last.volume}%',
              ].join(' · '),
            ),
            const SizedBox(height: 12),
            Text(
              last.fingerprint != null
                  ? '仅当电视仍在播放同一视频时才能恢复遥控。'
                  : last.page != null
                  ? '重新选择清晰度和投屏设备后继续播放。'
                  : '选择投屏设备后从上次进度继续播放。',
            ),
          ],
          if (!startup) ...[
            if (last != null) const Divider(height: 28),
            if (history)
              ListTile(
                leading: const Icon(Icons.history),
                title: const Text('从播放记录投屏'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => choose(CastHubAction.history),
              ),
            ListTile(
              leading: const Icon(Icons.video_file_outlined),
              title: const Text('选择本地视频'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => choose(CastHubAction.file),
            ),
            ListTile(
              leading: const Icon(Icons.connected_tv),
              title: const Text('Windows 无线显示'),
              trailing: const Icon(Icons.open_in_new, size: 18),
              onTap: () => choose(CastHubAction.wireless),
            ),
            const SizedBox(height: 8),
            Text(
              '网页视频可通过播放器上的投屏按钮选择设备。',
              style: theme.textTheme.bodySmall,
              textAlign: TextAlign.center,
            ),
          ],
        ],
      ),
      actions: [
        if (last != null) ...[
          TextButton(
            onPressed: () => choose(CastHubAction.forget),
            child: const Text('忽略这次投屏'),
          ),
          if (startup)
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('稍后'),
            ),
          FilledButton.icon(
            icon: const Icon(Icons.cast, size: 18),
            label: Text(last.fingerprint == null ? '继续投屏' : '找回遥控器'),
            onPressed: () => choose(CastHubAction.resume),
          ),
        ],
      ],
    );
  }
}

class _CastSummary extends StatelessWidget {
  const _CastSummary({
    required this.title,
    required this.device,
    required this.detail,
  });
  final String title;
  final String device;
  final String detail;
  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        border: Border.all(color: theme.colorScheme.outlineVariant),
        borderRadius: BorderRadius.circular(14),
      ),
      child: Row(
        children: [
          Icon(Icons.cast_connected, color: theme.colorScheme.primary),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  device,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium,
                ),
                Text(title, maxLines: 2, overflow: TextOverflow.ellipsis),
                Text(detail, style: theme.textTheme.bodySmall),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
