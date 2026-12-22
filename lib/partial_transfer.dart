part of 'main.dart';

extension _PartialTransfer on _DownloadHomeState {
  Future<void> _sharePartial(DownloadTask task, {required bool send}) async {
    final gid = task.gid;
    if (gid == null || task.pendingAction != null) return;
    _updatePartial(() => task.pendingAction = '正在保存续传进度…');
    try {
      if (task.state == 'active' || task.state == 'waiting') {
        await engine.pause(gid);
        task.state = 'paused';
        task.downloadBytesPerSecond = 0;
        await persistHistory();
      }
      final policy = await engine.call('partialLinkPolicy', [gid]) as Map;
      if (!mounted) return;
      final mode = policy['mode'];
      final include = mode == 'confirm'
          ? await showPartialExportDialog(context, policy['host'] as String)
          : false;
      if (!mounted || include == null) return;
      final path =
          await engine.call('preparePartial', [
                gid,
                if (mode != 'legacy')
                  {
                    'includeSource': include,
                    'generation': policy['generation'],
                  },
              ])
              as String;
      if (!mounted) return;
      if (send) {
        await BrowserHome.sendPartial(context, path);
      } else {
        await openTaskFolder(task, output: path);
      }
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              mode == 'legacy'
                  ? '旧版引擎可能未携带链接，传输完成前请保持暂停。'
                  : mode == 'private' || (mode == 'confirm' && !include)
                  ? '仅携带进度，接收端可能需要补填链接。传输完成前请保持暂停。'
                  : send
                  ? '已加入快传，请在传输完成前保持暂停'
                  : '只需复制选中的 .clear-part 文件，复制完成前请保持暂停',
            ),
          ),
        );
      }
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('无法准备续传文件：$error')));
    } finally {
      if (mounted) _updatePartial(() => task.pendingAction = null);
    }
  }

  // A Windows drop can deliver several paths in the same frame. Keep each
  // confirmation separate, including when the quick-transfer prompt is open.
  Future<void> _openPartial([String? path]) {
    final key = (Platform.isWindows ? path?.toLowerCase() : path) ?? '';
    if (!mounted || !_pendingPartials.add(key)) return _partialDialogs;
    return _partialDialogs = _partialDialogs
        .then((_) => _confirmPartial(path))
        .whenComplete(() => _pendingPartials.remove(key));
  }

  Future<void> _confirmPartial(String? path) async {
    if (!mounted) return;
    try {
      if (path == null && Platform.isWindows) {
        const picker =
            r"Add-Type -AssemblyName System.Windows.Forms; $d=New-Object System.Windows.Forms.OpenFileDialog; $d.Filter='Lightly (*.clear-part)|*.clear-part'; if ($d.ShowDialog() -eq 'OK') { [Console]::Out.Write([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($d.FileName))) }";
        final result = await Process.run('powershell.exe', [
          '-NoProfile',
          '-STA',
          '-Command',
          picker,
        ]);
        if (result.exitCode != 0) throw StateError('无法打开文件选择器');
        path = utf8.decode(base64Decode((result.stdout as String).trim()));
      }
      if (path == null && mounted) {
        var value = '';
        path = await showAppDialog<String>(
          context: context,
          builder: (ctx) => WindowAlertDialog(
            title: const Text('打开续传文件'),
            content: TextField(
              autofocus: true,
              onChanged: (v) => value = v.trim(),
              decoration: const InputDecoration(
                labelText: '本机 .clear-part 文件路径',
              ),
            ),
            actions: [
              FilledButton(
                onPressed: () => Navigator.pop(ctx, value),
                child: const Text('打开'),
              ),
            ],
          ),
        );
      }
      if (path == null || path.isEmpty || !mounted) return;
      if (!path.toLowerCase().endsWith('.clear-part') ||
          !File(path).isAbsolute ||
          (Platform.isWindows && !RegExp(r'^[a-zA-Z]:[\\/]').hasMatch(path))) {
        throw const FormatException('请先将 .clear-part 文件复制到本地磁盘');
      }
      if (!historyLoaded) throw StateError('任务列表尚未就绪，请稍后重试');
      final file = File(path).absolute;
      final manifest = Map<String, dynamic>.from(
        await engine.call('inspectPartial', [file.path]) as Map,
      );
      final name = manifest['name'] as String;
      final done = manifest['completed'] as int;
      final total = manifest['total'] as int;
      final cached = isPartialCachePath(file.path);
      final dir = cached ? settings.directory : file.parent.path;
      String? recovered;
      if (manifest['source'] == null) {
        recovered =
            await engine.call('findPartialSource', [file.path]) as String?;
      }
      if (!mounted) return;
      final url = await showPartialResumeDialog(
        context,
        manifest: manifest,
        directory: dir,
        cached: cached,
        recovered: recovered,
      );
      if (!mounted || url == null) return;
      final input = cached
          ? await showAppDialog<File>(
              context: context,
              barrierDismissible: false,
              builder: (_) => _PartialCacheDialog(file, dir, manifest),
            )
          : file;
      if (input == null) return;
      final id = _newSubmissionId();
      final String gid;
      try {
        gid =
            await engine.call('addPortable', [
                  [url],
                  {
                    'dir': input.parent.path,
                    'out': name,
                    'split': '${settings.connections}',
                    'submissionId': id,
                    'partialPath': input.path,
                    'portable': manifest,
                    if (manifest['sha256'] != null)
                      'sha256': manifest['sha256'],
                  },
                ])
                as String;
      } catch (_) {
        // Only an unclaimed staging copy belongs to us. A successful adoption
        // has already renamed the file, even if its RPC reply was lost.
        if (input.path != file.path && await input.exists()) {
          await input.delete();
        }
        rethrow;
      }
      if (!mounted) return;
      final task = DownloadTask(url, 'HTTP 文件')
        ..gid = gid
        ..submissionId = id
        ..filename = name
        ..downloadDirectory = input.parent.path
        ..expectedSha256 = manifest['sha256'] as String?
        ..state = 'waiting'
        ..progress = done / total;
      _updatePartial(() {
        tasks.insert(0, task);
        selected = 0;
        _taskFilter = DownloadFilter.all;
      });
      await persistHistory();
      if (mounted) await refresh();
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('无法继续下载：$error')));
    }
  }
}

class _PartialCacheDialog extends StatefulWidget {
  const _PartialCacheDialog(this.file, this.directory, this.manifest);
  final File file;
  final String directory;
  final Map<String, dynamic> manifest;

  @override
  State<_PartialCacheDialog> createState() => _PartialCacheDialogState();
}

class _PartialCacheDialogState extends State<_PartialCacheDialog> {
  int progress = 0;
  bool cancelled = false;
  Object? failure;

  @override
  void initState() {
    super.initState();
    _copy();
  }

  Future<void> _copy() async {
    final source = widget.file;
    try {
      final copy = await stageCachedPartial(
        source,
        widget.directory,
        widget.manifest,
        onProgress: (done, total) {
          if (!mounted || cancelled) throw const FileSystemException('已取消复制');
          final next = done * 100 ~/ total;
          if (progress != next) setState(() => progress = next);
        },
      );
      if (!mounted || cancelled) {
        if (copy.path != source.path) await copy.delete();
        if (mounted) Navigator.pop(context);
        return;
      }
      Navigator.pop(context, copy);
    } catch (error) {
      if (!mounted) return;
      if (cancelled) {
        Navigator.pop(context);
      } else {
        setState(() => failure = error);
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: failure != null,
    child: WindowAlertDialog(
      title: Text(failure == null ? '正在复制已下载的分段' : '无法复制续传文件'),
      constraints: const BoxConstraints.tightFor(width: 460),
      canClose: failure != null,
      content: failure == null
          ? Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                LinearProgressIndicator(value: progress / 100),
                const SizedBox(height: 12),
                Text('$progress% · 原缓存文件将保留'),
              ],
            )
          : Text('$failure'),
      actions: [
        TextButton(
          onPressed: failure != null
              ? () => Navigator.pop(context)
              : cancelled
              ? null
              : () => setState(() => cancelled = true),
          child: Text(
            failure != null
                ? '关闭'
                : cancelled
                ? '正在取消…'
                : '取消',
          ),
        ),
      ],
    ),
  );
}
