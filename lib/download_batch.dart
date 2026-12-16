part of 'main.dart';

class _DownloadBatch {
  _DownloadBatch(this.label, List<DownloadTask> tasks)
    : targets = tasks.toSet();

  final String label;
  final Set<DownloadTask> targets;
  final quarkRetries = <String, QuarkShareRetry>{};
  final failures = <({String name, String reason})>[];
  int finished = 0;

  void failed(DownloadTask task, Object error) {
    final reason = switch (error) {
      StateError() => error.message,
      FileSystemException() => error.message,
      _ => error.toString(),
    };
    failures.add((name: task.displayName, reason: reason));
  }

  Widget progress() => Semantics(
    liveRegion: true,
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '正在$label · $finished / ${targets.length} 项'
          '${failures.isEmpty ? '' : ' · 失败 ${failures.length} 项'}',
        ),
        const SizedBox(height: 6),
        LinearProgressIndicator(value: finished / targets.length),
      ],
    ),
  );

  SnackBar result(BuildContext owner, {required bool saved}) => SnackBar(
    content: Text(
      '$label完成，成功 ${finished - failures.length} 项'
      '${failures.isEmpty ? '' : '，失败 ${failures.length} 项'}'
      '${saved ? '' : '。任务历史未保存，请检查本地数据目录'}',
    ),
    action: failures.isEmpty
        ? null
        : SnackBarAction(
            label: '失败明细',
            onPressed: () {
              if (!owner.mounted) return;
              showAppDialog<void>(
                context: owner,
                useRootNavigator: false,
                builder: (context) => WindowAlertDialog(
                  title: Text('$label失败 · ${failures.length} 项'),
                  content: SizedBox(
                    width: 440,
                    height: min(300.0, failures.length * 82.0),
                    child: ListView.builder(
                      itemCount: failures.length,
                      itemBuilder: (context, index) {
                        final item = failures[index];
                        return ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(item.name),
                          subtitle: Text(item.reason),
                        );
                      },
                    ),
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(context),
                      child: const Text('关闭'),
                    ),
                  ],
                ),
              );
            },
          ),
  );
}
