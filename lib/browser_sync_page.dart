import 'package:flutter/material.dart';

import 'browser_sync.dart';
import 'native_dialog.dart';

String formatSyncTime(DateTime time) {
  final local = time.toLocal();
  String two(int value) => value.toString().padLeft(2, '0');
  return '${local.year}年${local.month}月${local.day}日 '
      '${two(local.hour)}:${two(local.minute)}:${two(local.second)}';
}

class BrowserSyncPage extends StatefulWidget {
  const BrowserSyncPage({super.key, required this.sync});
  final BrowserSync sync;

  @override
  State<BrowserSyncPage> createState() => _BrowserSyncPageState();
}

class _BrowserSyncPageState extends State<BrowserSyncPage> {
  late String _platform = widget.sync.platform;
  late bool _automatic = widget.sync.automatic;
  late final _id = TextEditingController(text: widget.sync.gistId);
  late final _token = TextEditingController(text: widget.sync.token);
  late final _password = TextEditingController(text: widget.sync.password);
  var _form = GlobalKey<FormState>();
  bool _saving = false;
  bool _showKey = false;
  String? _error;
  late bool _hydrated = widget.sync.loaded;
  final _selections = <String, String>{};
  int _seenConflictRevision = -1;
  int _seenConfigurationRevision = -1;

  @override
  void initState() {
    super.initState();
    _seenConflictRevision = widget.sync.conflictRevision;
    _seenConfigurationRevision = widget.sync.configurationRevision;
    widget.sync.addListener(_hydrate);
  }

  void _hydrate() {
    if (_seenConfigurationRevision != widget.sync.configurationRevision) {
      _seenConfigurationRevision = widget.sync.configurationRevision;
      _hydrated = false;
      _form = GlobalKey<FormState>();
      _error = null;
    }
    if (_seenConflictRevision != widget.sync.conflictRevision) {
      _seenConflictRevision = widget.sync.conflictRevision;
      _selections.clear();
    }
    if (_hydrated || !widget.sync.loaded || !mounted) return;
    _hydrated = true;
    _platform = widget.sync.platform;
    _automatic = widget.sync.automatic;
    _id.text = widget.sync.gistId;
    _token.text = widget.sync.token;
    _password.text = widget.sync.password;
  }

  @override
  void dispose() {
    widget.sync.removeListener(_hydrate);
    _id.dispose();
    _token.dispose();
    _password.dispose();
    super.dispose();
  }

  Future<void> _save({bool run = false}) async {
    if (!_form.currentState!.validate()) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.sync.configure(
        newPlatform: _platform,
        newId: _id.text.trim(),
        newToken: _token.text.trim(),
        newPassword: _password.text,
        newAutomatic: _automatic,
      );
      if (run) await widget.sync.synchronize();
    } on SyncFailure catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (_) {
      if (mounted) setState(() => _error = '无法保存同步配置，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _resolve(bool local) async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (context) => WindowAlertDialog(
        title: const Text('处理同步冲突'),
        content: Text(
          local
              ? '冲突项目采用此设备的数据。远端独有且没有冲突的内容仍会合并。'
              : '冲突项目采用云端候选。本机独有且没有冲突的内容仍会合并。云端存在多个并发版本时，候选按固定顺序选择，所有设备保持一致。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认同步'),
          ),
        ],
      ),
    );
    if (confirmed == true) await widget.sync.synchronize(preferLocal: local);
  }

  Future<void> _applySelections() async {
    final selections = Map<String, String>.of(_selections);
    final confirmed = await showAppDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (context) => WindowAlertDialog(
        title: const Text('确认处理冲突'),
        content: Text(
          '按你的选择处理 ${selections.length} 项冲突，然后合并并同步其他修改。密码和会话内容始终保持隐藏。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认同步'),
          ),
        ],
      ),
    );
    if (confirmed == true && mounted) {
      await widget.sync.synchronize(resolutions: selections);
    }
  }

  Future<void> _disconnect() async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (context) => WindowAlertDialog(
        title: const Text('断开同步并清除本机数据？'),
        content: const Text(
          '将删除本机所有书签、浏览历史、网站登录密码和夸克登录会话，并将浏览器及下载设置恢复默认。\n\n同时删除全部本地同步信息，包括 Key、同步密码、设备标识、同步记录和待同步数据。\n\n此操作不可恢复。云端数据和已下载的文件不会删除。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('断开并清除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.sync.disconnect();
    } on SyncFailure catch (error) {
      if (mounted) setState(() => _error = error.message);
    } catch (_) {
      if (mounted) setState(() => _error = '断开同步未完成，请重试');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _restoreFromCloud() async {
    final confirmed = await showAppDialog<bool>(
      context: context,
      useRootNavigator: false,
      builder: (context) => WindowAlertDialog(
        title: const Text('以云端数据为准？'),
        content: const Text(
          '将按已保存的同步配置读取云端版本，恢复本机的书签、保存的密码、可同步的设置和网盘会话。'
          '本机独有的同步内容和待上传修改会被清除，此操作无法撤销。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(context, true),
            child: const Text('确认从云端恢复'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    if (widget.sync.busy) {
      setState(() => _error = '同步正在进行，请稍后再恢复');
      return;
    }
    setState(() => _error = null);
    await widget.sync.restoreFromCloud();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.sync,
    builder: (context, _) {
      final sync = widget.sync;
      final theme = Theme.of(context);
      final disabled = _saving || sync.busy || !sync.loaded;
      return SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Form(
              key: _form,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '同步',
                    style: theme.textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text('在多台设备间同步设置、书签、网站密码和夸克登录会话。', style: theme.textTheme.bodyMedium),
                  const SizedBox(height: 20),
                  Card(
                    color: Colors.white,
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          DropdownButtonFormField<String>(
                            key: ValueKey(_platform),
                            initialValue: _platform,
                            decoration: const InputDecoration(
                              labelText: '同步平台',
                            ),
                            items: const [
                              DropdownMenuItem(
                                value: 'github',
                                child: Text('GitHub Gist'),
                              ),
                              DropdownMenuItem(
                                value: 'gitee',
                                child: Text('Gitee 代码片段'),
                              ),
                            ],
                            onChanged: disabled
                                ? null
                                : (value) => setState(() => _platform = value!),
                          ),
                          const SizedBox(height: 18),
                          TextFormField(
                            controller: _token,
                            enabled: !disabled,
                            obscureText: !_showKey,
                            autocorrect: false,
                            enableSuggestions: false,
                            decoration: InputDecoration(
                              labelText: '访问 Key',
                              helperText: '需要代码片段的读取和写入权限',
                              suffixIcon: IconButton(
                                tooltip: _showKey ? '隐藏 Key' : '显示 Key',
                                onPressed: disabled
                                    ? null
                                    : () =>
                                          setState(() => _showKey = !_showKey),
                                icon: Icon(
                                  _showKey
                                      ? Icons.visibility_off_outlined
                                      : Icons.visibility_outlined,
                                ),
                              ),
                            ),
                            validator: (value) =>
                                value!.trim().isEmpty ? '请输入访问 Key' : null,
                          ),
                          const SizedBox(height: 18),
                          TextFormField(
                            controller: _id,
                            enabled: !disabled,
                            autocorrect: false,
                            decoration: const InputDecoration(
                              labelText: '代码片段 ID',
                              helperText: '填写已有代码片段的 ID',
                            ),
                            validator: (value) =>
                                RegExp(
                                  r'^[a-zA-Z0-9_-]{1,128}$',
                                ).hasMatch(value!.trim())
                                ? null
                                : '请输入代码片段 ID',
                          ),
                          const SizedBox(height: 18),
                          TextFormField(
                            controller: _password,
                            enabled: !disabled,
                            obscureText: true,
                            autocorrect: false,
                            enableSuggestions: false,
                            decoration: const InputDecoration(
                              labelText: '同步密码',
                              helperText: '所有设备填写同一个密码，至少 8 位。请妥善保存。',
                            ),
                            validator: (value) =>
                                value!.length < 8 ? '同步密码至少 8 位' : null,
                          ),
                          const SizedBox(height: 18),
                          SwitchListTile.adaptive(
                            contentPadding: EdgeInsets.zero,
                            value: _automatic,
                            onChanged: disabled
                                ? null
                                : (value) => setState(() => _automatic = value),
                            title: const Text('自动同步'),
                            subtitle: const Text(
                              '启动后同步一次；本地修改约 5 秒后同步，远端每 5 分钟检查一次',
                            ),
                          ),
                          const Divider(),
                          const Padding(
                            padding: EdgeInsets.symmetric(vertical: 12),
                            child: Text(
                              '所有设备共用一个加密同步文件。Key 和同步密码仅保存在此设备。请将使用同一同步配置的设备都升级到单文件同步版。',
                            ),
                          ),
                          Wrap(
                            spacing: 12,
                            runSpacing: 10,
                            children: [
                              FilledButton.icon(
                                onPressed: disabled
                                    ? null
                                    : () => _save(run: true),
                                icon: const Icon(Icons.sync, size: 18),
                                label: Text(
                                  sync.clearingLocalData
                                      ? '正在清除…'
                                      : sync.busy
                                      ? '正在同步…'
                                      : '立即同步',
                                ),
                              ),
                              OutlinedButton(
                                onPressed: disabled ? null : _save,
                                child: const Text('保存配置'),
                              ),
                              OutlinedButton.icon(
                                onPressed: disabled ? null : _disconnect,
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: theme.colorScheme.error,
                                ),
                                icon: sync.clearingLocalData
                                    ? const SizedBox(
                                        width: 16,
                                        height: 16,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2,
                                        ),
                                      )
                                    : const Icon(
                                        Icons.link_off_outlined,
                                        size: 18,
                                      ),
                                label: Text(
                                  sync.clearingLocalData ? '正在清除…' : '断开同步',
                                ),
                              ),
                            ],
                          ),
                          if (_error != null)
                            Padding(
                              padding: const EdgeInsets.only(top: 12),
                              child: Text(
                                _error!,
                                style: TextStyle(
                                  color: theme.colorScheme.error,
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                  const SizedBox(height: 16),
                  Card(
                    color: Colors.white,
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Semantics(liveRegion: true, child: Text(sync.status)),
                          if (sync.lastSync case final time?)
                            Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: Text('上次同步：${formatSyncTime(time)}'),
                            ),
                          if (sync.nextSync case final time?)
                            Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: Text(
                                '${sync.backingOff ? '下次自动重试' : '下次自动同步'}：${formatSyncTime(time)}',
                              ),
                            ),
                          if (sync.autoPaused)
                            const Padding(
                              padding: EdgeInsets.only(top: 8),
                              child: Text('自动同步已暂停。请处理冲突或检查配置后手动重试。'),
                            ),
                          if (sync.configured)
                            Padding(
                              padding: const EdgeInsets.only(top: 8),
                              child: OutlinedButton.icon(
                                onPressed: disabled ? null : _restoreFromCloud,
                                icon: const Icon(Icons.cloud_download_outlined),
                                label: const Text('以云端为准'),
                              ),
                            ),
                          if (sync.conflicts.isNotEmpty) ...[
                            const SizedBox(height: 12),
                            Text(
                              '有 ${sync.conflicts.length} 项冲突。同一书签、账号或设置被两端改成不同内容时，需要选择采用哪一端；其他项目仍会合并。',
                            ),
                            const SizedBox(height: 12),
                            if (sync.conflictItems.isNotEmpty) ...[
                              for (final item in sync.conflictItems)
                                Container(
                                  margin: const EdgeInsets.only(bottom: 12),
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(14),
                                    border: Border.all(
                                      color: theme.colorScheme.outlineVariant,
                                    ),
                                  ),
                                  padding: const EdgeInsets.all(12),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        item.title,
                                        style: theme.textTheme.titleSmall,
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        item.subtitle,
                                        style: theme.textTheme.bodySmall,
                                      ),
                                      RadioGroup<String>(
                                        groupValue: _selections[item.key],
                                        onChanged: (value) {
                                          if (!disabled && value != null) {
                                            setState(
                                              () =>
                                                  _selections[item.key] = value,
                                            );
                                          }
                                        },
                                        child: Column(
                                          children: [
                                            for (final option in item.options)
                                              RadioListTile<String>(
                                                value: option.id,
                                                enabled: !disabled,
                                                contentPadding: EdgeInsets.zero,
                                                title: Text(option.label),
                                                subtitle: Text(option.summary),
                                              ),
                                          ],
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              Text(
                                '已选择 ${_selections.length} / ${sync.conflictItems.length} 项',
                              ),
                              const SizedBox(height: 12),
                              FilledButton.icon(
                                onPressed:
                                    disabled ||
                                        sync.conflictItems.any(
                                          (item) => !_selections.containsKey(
                                            item.key,
                                          ),
                                        )
                                    ? null
                                    : _applySelections,
                                icon: const Icon(Icons.check, size: 18),
                                label: const Text('应用选择并同步'),
                              ),
                            ] else
                              Wrap(
                                spacing: 10,
                                children: [
                                  OutlinedButton(
                                    onPressed: disabled
                                        ? null
                                        : () => _resolve(true),
                                    child: const Text('冲突项采用本机'),
                                  ),
                                  OutlinedButton(
                                    onPressed: disabled
                                        ? null
                                        : () => _resolve(false),
                                    child: const Text('冲突项采用云端'),
                                  ),
                                ],
                              ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}
