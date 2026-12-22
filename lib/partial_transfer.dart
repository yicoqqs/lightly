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
      final path = await engine.call('preparePartial', [gid]) as String;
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
              send ? '已加入快传，请在传输完成前保持暂停' : '只需复制选中的 .clear-part 文件，复制完成前请保持暂停',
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
      final dir = file.parent.path;
      final manifest = Map<String, dynamic>.from(
        await engine.call('inspectPartial', [file.path]) as Map,
      );
      if (!mounted) return;
      final name = manifest['name'] as String;
      final done = manifest['completed'] as int;
      final total = manifest['total'] as int;
      final original = manifest['source'] as String?;
      var url = original ?? '';
      final form = GlobalKey<FormState>();
      final ok = await showAppDialog<bool>(
        context: context,
        useRootNavigator: false,
        builder: (ctx) => WindowAlertDialog(
          title: const Text('继续未完成的下载'),
          constraints: const BoxConstraints.tightFor(width: 520),
          scrollable: true,
          content: Form(
            key: form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(name, style: Theme.of(ctx).textTheme.titleMedium),
                const SizedBox(height: 12),
                LinearProgressIndicator(value: done / total),
                const SizedBox(height: 8),
                Text(
                  '已下载 ${formatTransferBytes(done)} / ${formatTransferBytes(total)} · ${(100 * done / total).toStringAsFixed(1)}%',
                ),
                const SizedBox(height: 12),
                Text('在原位置接续，临时文件将重命名。保存目录为 $dir'),
                const SizedBox(height: 12),
                if (original == null) const Text('未携带原下载链接，请粘贴同一文件的新直链。'),
                TextFormField(
                  initialValue: url,
                  autofocus: original == null,
                  autocorrect: false,
                  enableSuggestions: false,
                  keyboardType: TextInputType.url,
                  decoration: const InputDecoration(labelText: '下载直链'),
                  onChanged: (s) => url = s.trim(),
                  validator: (_) {
                    final u = Uri.tryParse(url);
                    if (u == null ||
                        !const {'http', 'https'}.contains(u.scheme) ||
                        u.host.isEmpty ||
                        u.userInfo.isNotEmpty) {
                      return '请提供有效的 HTTP 或 HTTPS 下载直链';
                    }
                    return null;
                  },
                ),
                const SizedBox(height: 12),
                Text(
                  manifest['checksums'] == null
                      ? '旧文件没有分段校验值，需要从下载源核对已下载的内容。'
                      : '确认文件版本后，智能模式可边下载边校验，严格模式先校验再续传。完成前会检查完整文件并补下载损坏的部分。',
                ),
                const Text('请只接续自己或可信设备的文件。'),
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
                if (form.currentState!.validate()) Navigator.pop(ctx, true);
              },
              child: const Text('继续下载'),
            ),
          ],
        ),
      );
      if (!mounted || ok != true) return;
      final id = _newSubmissionId();
      final gid =
          await engine.call('addPortable', [
                [url],
                {
                  'dir': dir,
                  'out': name,
                  'split': '${settings.connections}',
                  'submissionId': id,
                  'partialPath': file.path,
                  'portable': manifest,
                  if (manifest['sha256'] != null) 'sha256': manifest['sha256'],
                },
              ])
              as String;
      if (!mounted) return;
      final task = DownloadTask(url, 'HTTP 文件')
        ..gid = gid
        ..submissionId = id
        ..filename = name
        ..downloadDirectory = dir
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
