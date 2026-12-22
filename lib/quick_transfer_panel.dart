import 'dart:io';
import 'dart:math';

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'quick_transfer.dart';
import 'quick_transfer_protocol.dart';
import 'quick_transfer_radar.dart';
import 'quick_transfer_source_preview.dart';
import 'task_folder.dart';
import 'transfer_format.dart';

class QuickTransferPanel extends StatefulWidget {
  const QuickTransferPanel({
    super.key,
    required this.controller,
    required this.readClipboardFiles,
    this.onOpenPartial,
  });

  final QuickTransferController controller;
  final Future<List<String>> Function() readClipboardFiles;
  final ValueChanged<String>? onOpenPartial;

  @override
  State<QuickTransferPanel> createState() => _QuickTransferPanelState();
}

class QuickTransferResizeHandle extends StatefulWidget {
  const QuickTransferResizeHandle({
    super.key,
    required this.width,
    required this.minWidth,
    required this.maxWidth,
    required this.onResize,
  });

  final double width;
  final double minWidth;
  final double maxWidth;
  final ValueChanged<double> onResize;

  @override
  State<QuickTransferResizeHandle> createState() =>
      _QuickTransferResizeHandleState();
}

class _QuickTransferResizeHandleState extends State<QuickTransferResizeHandle> {
  ({double x, double width})? _drag;
  bool _hovered = false;
  bool _focused = false;

  void _resize(double value) {
    final width = value.clamp(widget.minWidth, widget.maxWidth);
    if (width != widget.width) widget.onResize(width);
  }

  void _endDrag() => setState(() => _drag = null);

  @override
  Widget build(BuildContext context) {
    final active = _hovered || _focused || _drag != null;
    final wider = (widget.width + 24).clamp(widget.minWidth, widget.maxWidth);
    final narrower = (widget.width - 24).clamp(
      widget.minWidth,
      widget.maxWidth,
    );
    return Semantics(
      label: '调整快传面板宽度',
      value: '${widget.width.round()} 像素',
      increasedValue: wider > widget.width ? '${wider.round()} 像素' : null,
      decreasedValue: narrower < widget.width ? '${narrower.round()} 像素' : null,
      onIncrease: wider > widget.width ? () => _resize(wider) : null,
      onDecrease: narrower < widget.width ? () => _resize(narrower) : null,
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
              _resize(wider),
          const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
              _resize(narrower),
        },
        child: Focus(
          onFocusChange: (value) => setState(() => _focused = value),
          child: MouseRegion(
            cursor: SystemMouseCursors.resizeLeftRight,
            onEnter: (_) => setState(() => _hovered = true),
            onExit: (_) => setState(() => _hovered = false),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              dragStartBehavior: DragStartBehavior.down,
              onHorizontalDragStart: (details) => setState(
                () =>
                    _drag = (x: details.globalPosition.dx, width: widget.width),
              ),
              onHorizontalDragUpdate: (details) {
                if (_drag case final drag?) {
                  _resize(drag.width + drag.x - details.globalPosition.dx);
                }
              },
              onHorizontalDragEnd: (_) => _endDrag(),
              onHorizontalDragCancel: _endDrag,
              child: SizedBox(
                width: 10,
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: ColoredBox(
                    color: active
                        ? Theme.of(context).colorScheme.primary
                        : Colors.transparent,
                    child: const SizedBox(width: 2, height: double.infinity),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _QuickTransferPanelState extends State<QuickTransferPanel> {
  final _code = TextEditingController();
  final _destinationPath = TextEditingController();
  final _ticketInput = TextEditingController();
  bool _useIpv6 = false;
  final _panelFocus = FocusNode();
  final _codeFocus = FocusNode();
  final _ticketFocus = FocusNode();
  bool _pickerOpen = false;
  bool _editingDestination = false;
  bool _readingClipboard = false;
  bool _editingTicket = false;
  String? _clipboardMessage;
  ({Object receipt, Future<List<QuickTransferEntry>?> entries})?
  _expandedHistory;

  QuickTransferController get _transfer => widget.controller;
  ColorScheme get _colors => Theme.of(context).colorScheme;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _transfer.visible && _transfer.canSelectSources) {
        _panelFocus.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _code.dispose();
    _destinationPath.dispose();
    _ticketInput.dispose();
    _panelFocus.dispose();
    _codeFocus.dispose();
    _ticketFocus.dispose();
    super.dispose();
  }

  Future<void> _pick({bool folder = false, bool destination = false}) async {
    if (_pickerOpen || _readingClipboard) return;
    if (!destination) setState(() => _clipboardMessage = null);
    _pickerOpen = true;
    final stage = _transfer.stage;
    try {
      if (destination) {
        setState(() {});
        await WidgetsBinding.instance.endOfFrame;
        if (!mounted || _transfer.stage != stage || !_transfer.visible) return;
      }
      final paths = await _pickTransferPaths(
        folder: folder,
        initial: destination ? _transfer.destination : null,
      );
      if (!mounted || _transfer.stage != stage || paths.isEmpty) return;
      if (destination) {
        _saveDestination(paths.single);
      } else {
        await _transfer.addPaths(paths);
      }
    } catch (_) {
      if (mounted) _notice('无法打开文件选择窗口');
    } finally {
      _pickerOpen = false;
      if (destination && mounted) setState(() {});
    }
  }

  Future<void> _pasteFiles() async {
    if (_readingClipboard || _pickerOpen || _transfer.choosing) return;
    setState(() {
      _readingClipboard = true;
      _clipboardMessage = null;
    });
    String? message;
    try {
      final paths = await widget.readClipboardFiles();
      if (!mounted || !_transfer.visible || !_transfer.canSelectSources) return;
      if (paths.isEmpty) {
        message = '请先在文件管理器复制文件或文件夹';
      } else {
        await _transfer.addPaths(paths);
      }
    } catch (_) {
      message = '暂时无法读取剪贴板，请再试一次';
    } finally {
      if (mounted) {
        setState(() {
          _readingClipboard = false;
          _clipboardMessage = message;
        });
      }
    }
  }

  KeyEventResult _handlePaste(FocusNode node, KeyEvent event) {
    const paste = SingleActivator(
      LogicalKeyboardKey.keyV,
      control: true,
      includeRepeats: false,
    );
    if (!_transfer.visible ||
        !_transfer.canSelectSources ||
        FocusManager.instance.primaryFocus?.context
                ?.findAncestorStateOfType<EditableTextState>() !=
            null ||
        _codeFocus.hasFocus ||
        _ticketFocus.hasFocus ||
        !paste.accepts(event, HardwareKeyboard.instance)) {
      return KeyEventResult.ignored;
    }
    _pasteFiles();
    return KeyEventResult.handled;
  }

  void _notice(String text) => ScaffoldMessenger.maybeOf(
    context,
  )?.showSnackBar(SnackBar(content: Text(text)));

  Future<void> _openFolder(String path) async {
    try {
      await openDownloadDirectory(Directory(path));
    } on IOException {
      if (mounted) _notice('无法打开保存文件夹');
    }
  }

  void _home() {
    _code.clear();
    _ticketInput.clear();
    _editingTicket = false;
    _editingDestination = false;
    _expandedHistory = null;
    _transfer.home();
  }

  Future<void> _openTicketInput() async {
    setState(() => _editingTicket = true);
    _ticketFocus.requestFocus();
    try {
      final clipboard = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      if (mounted &&
          _editingTicket &&
          _ticketInput.text.isEmpty &&
          clipboard != null &&
          clipboard.length <= quickTransferTicketLimit) {
        _ticketInput.text = clipboard.trim();
      }
    } on PlatformException {
      // The user can still enter the invitation in the field.
    }
  }

  void _connectFromTicket() {
    final ticket = _ticketInput.text.trim();
    if (ticket.isEmpty) return;
    _code.clear();
    _transfer.connectTicket(ticket);
  }

  Future<void> _beginSending() {
    _useIpv6 = false;
    return _transfer.beginSending(_code.text);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _transfer,
    builder: (context, _) {
      final stage = _transfer.stage;
      final title = switch (stage) {
        QuickTransferStage.radar => '文件快传',
        QuickTransferStage.selecting || QuickTransferStage.starting => '发送文件',
        QuickTransferStage.sharing => '本次发送',
        QuickTransferStage.history => '接收历史',
        _ => '接收文件',
      };
      final sources = _transfer.canSelectSources
          ? _transfer.sources
          : const <QuickTransferSource>[];
      final sourceByEntry = {
        for (final source in sources) source.entry: source,
      };
      return Focus(
        focusNode: _panelFocus,
        onKeyEvent: _handlePaste,
        child: Material(
          color: _colors.surface,
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border(left: BorderSide(color: _colors.outlineVariant)),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                SizedBox(
                  height: 54,
                  child: Padding(
                    padding: const EdgeInsets.only(left: 14, right: 6),
                    child: Row(
                      children: [
                        if (stage != QuickTransferStage.radar &&
                            !_transfer.active)
                          IconButton(
                            tooltip: '返回快传',
                            onPressed: _home,
                            icon: const Icon(Icons.arrow_back_rounded),
                          ),
                        Expanded(
                          child: Text(
                            title,
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                        ),
                        if (stage == QuickTransferStage.radar)
                          IconButton(
                            tooltip: '发送文件',
                            onPressed: _transfer.choosing
                                ? null
                                : sources.isEmpty
                                ? _transfer.selectFiles
                                : _beginSending,
                            icon: const Icon(Icons.send_rounded),
                          ),
                        if (stage == QuickTransferStage.radar)
                          IconButton(
                            tooltip: '接收历史',
                            onPressed: _transfer.showHistory,
                            icon: const Icon(Icons.history_rounded),
                          ),
                        IconButton(
                          tooltip: '收起快传',
                          onPressed: () => _transfer.setVisible(false),
                          icon: const Icon(Icons.close_rounded),
                        ),
                      ],
                    ),
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: CustomScrollView(
                    key: ValueKey(stage),
                    slivers: [
                      SliverPadding(
                        padding: const EdgeInsets.fromLTRB(16, 16, 16, 22),
                        sliver: SliverMainAxisGroup(
                          slivers: [
                            SliverList.list(children: _body(stage)),
                            if (_transfer.canSelectSources)
                              SliverToBoxAdapter(
                                child: _selectionControls(
                                  hasSources: sources.isNotEmpty,
                                ),
                              ),
                            if (sources.isNotEmpty)
                              QuickTransferFilePreview(
                                entries: sourceByEntry.keys.toList(),
                                title: '待发送',
                                fileFor: (entry) => sourceByEntry[entry]?.file,
                                onRemove: _transfer.choosing
                                    ? null
                                    : (entry) => _transfer.removeSource(
                                        sourceByEntry[entry]!,
                                      ),
                              ),
                            if (stage == QuickTransferStage.review) ...[
                              if (_transfer.incoming.isNotEmpty)
                                QuickTransferFilePreview(
                                  key: ObjectKey(_transfer.incoming),
                                  entries: _transfer.incoming,
                                  title: '待接收文件',
                                  readThumbnail:
                                      _transfer.readIncomingThumbnail,
                                  selected: _transfer.incomingSelection,
                                  onSelectionChanged:
                                      _transfer.canSelectIncoming
                                      ? _transfer.selectIncoming
                                      : null,
                                  maxHeight: 272,
                                ),
                              SliverList.list(children: _reviewActions()),
                            ],
                            SliverList.list(
                              children: [
                                if (sources.isNotEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 10),
                                    child: _actions([
                                      FilledButton(
                                        onPressed: _transfer.choosing
                                            ? null
                                            : _beginSending,
                                        child: const Text('开始发送'),
                                      ),
                                    ]),
                                  ),
                                if (_transfer.error case final error?
                                    when stage != QuickTransferStage.radar ||
                                        !_editingTicket)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 12),
                                    child: Semantics(
                                      liveRegion: true,
                                      child: Text(
                                        error,
                                        textAlign: TextAlign.center,
                                        style: TextStyle(color: _colors.error),
                                      ),
                                    ),
                                  ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    },
  );

  List<Widget> _body(QuickTransferStage stage) => switch (stage) {
    QuickTransferStage.radar => _radar(),
    QuickTransferStage.selecting => [_addSources()],
    QuickTransferStage.starting => _busy('正在准备发送…'),
    QuickTransferStage.sharing => _share(),
    QuickTransferStage.connecting => _busy('正在连接发送设备…'),
    QuickTransferStage.pairing => _pairing(),
    QuickTransferStage.review => [
      _heading('来自 ${_transfer.senderName ?? '附近设备'}'),
    ],
    QuickTransferStage.queued => _busy('排队中，有空位后自动接收'),
    QuickTransferStage.receiving => _progress(),
    QuickTransferStage.received => _received(),
    QuickTransferStage.history => _history(),
  };

  List<Widget> _radar() {
    final offers = _transfer.offers.toList();
    return [
      Center(
        child: Text('附近设备', style: TextStyle(color: _colors.onSurfaceVariant)),
      ),
      const SizedBox(height: 12),
      QuickTransferRadar(
        offers: offers,
        scanning: _transfer.visible && _transfer.scanning,
        onSelected: (offer) {
          _code.clear();
          _transfer.connect(offer);
        },
      ),
      const SizedBox(height: 16),
      _heading(
        offers.isEmpty
            ? (_transfer.scanning ? '正在搜索附近设备…' : '搜索已停止')
            : '发现 ${offers.length} 台发送设备',
      ),
      const SizedBox(height: 4),
      _note(offers.isEmpty ? '另一台设备开始发送后会出现在雷达上' : '点击设备查看要接收的文件'),
      if (!_transfer.scanning)
        Center(
          child: TextButton(
            onPressed: _transfer.search,
            child: const Text('重新搜索'),
          ),
        ),
      const SizedBox(height: 16),
      if (_editingTicket) ...[
        TextField(
          controller: _ticketInput,
          focusNode: _ticketFocus,
          maxLength: quickTransferTicketLimit,
          minLines: 2,
          maxLines: 3,
          decoration: InputDecoration(
            labelText: '发送方的连接信息',
            errorText: _transfer.error,
            errorMaxLines: 3,
            border: const OutlineInputBorder(),
            counterText: '',
          ),
        ),
        _actions([
          ValueListenableBuilder<TextEditingValue>(
            valueListenable: _ticketInput,
            builder: (context, value, child) => FilledButton(
              onPressed: value.text.trim().isEmpty ? null : _connectFromTicket,
              child: child!,
            ),
            child: const Text('连接'),
          ),
          TextButton(
            onPressed: () {
              _ticketInput.clear();
              setState(() => _editingTicket = false);
            },
            child: const Text('取消'),
          ),
        ]),
      ] else
        Center(
          child: TextButton.icon(
            onPressed: _openTicketInput,
            icon: const Icon(Icons.content_paste_rounded, size: 18),
            label: const Text('粘贴连接信息'),
          ),
        ),
      const SizedBox(height: 8),
      _addSources(),
    ];
  }

  Widget _addSources() {
    final textTheme = Theme.of(context).textTheme;
    final choosing = _transfer.choosing;
    final busy = choosing || _readingClipboard;
    const buttonSize = Size(0, 30);
    const buttonPadding = EdgeInsets.symmetric(horizontal: 6);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _panelFocus.requestFocus,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          color: _colors.surfaceContainerLow,
        ),
        child: CustomPaint(
          foregroundPainter: _DropZoneBorder(
            Color.lerp(_colors.outlineVariant, _colors.outline, 0.42)!,
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Column(
              children: [
                Row(
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: _colors.primaryContainer,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: SizedBox.square(
                        dimension: 28,
                        child: Icon(
                          Icons.drive_folder_upload_outlined,
                          size: 16,
                          color: _colors.onPrimaryContainer,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _readingClipboard
                            ? '正在读取剪贴板…'
                            : choosing
                            ? '正在读取所选项目…'
                            : '拖入文件或文件夹',
                        style: textTheme.titleSmall,
                      ),
                    ),
                    if (!busy) ...[
                      const SizedBox(width: 6),
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: _colors.surface,
                          border: Border.all(color: _colors.outlineVariant),
                          borderRadius: BorderRadius.circular(5),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 5,
                            vertical: 2,
                          ),
                          child: Text('Ctrl+V', style: textTheme.labelSmall),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Text(
                        '粘贴',
                        style: textTheme.labelSmall?.copyWith(
                          color: _colors.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 6),
                Row(
                  children: [
                    Expanded(
                      child: FilledButton.icon(
                        style: FilledButton.styleFrom(
                          backgroundColor: _colors.primaryContainer,
                          foregroundColor: _colors.onPrimaryContainer,
                          minimumSize: buttonSize,
                          padding: buttonPadding,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          textStyle: textTheme.labelMedium,
                        ),
                        onPressed: busy ? null : () => _pick(),
                        icon: const Icon(
                          Icons.insert_drive_file_outlined,
                          size: 15,
                        ),
                        label: const Text('选择文件'),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: OutlinedButton.icon(
                        style: OutlinedButton.styleFrom(
                          backgroundColor: _colors.surface,
                          side: BorderSide(color: _colors.outlineVariant),
                          minimumSize: buttonSize,
                          padding: buttonPadding,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          textStyle: textTheme.labelMedium,
                        ),
                        onPressed: busy ? null : () => _pick(folder: true),
                        icon: const Icon(Icons.folder_open_outlined, size: 15),
                        label: const Text('选择文件夹'),
                      ),
                    ),
                  ],
                ),
                if (_clipboardMessage case final message?)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Semantics(liveRegion: true, child: _note(message)),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _selectionControls({required bool hasSources}) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Row(
      children: [
        Expanded(
          child: TextField(
            controller: _code,
            focusNode: _codeFocus,
            maxLength: 32,
            obscureText: true,
            decoration: const InputDecoration(
              labelText: '配对码（选填）',
              border: OutlineInputBorder(),
              isDense: true,
              counterText: '',
            ),
          ),
        ),
        if (hasSources) ...[
          const SizedBox(width: 8),
          TextButton(
            onPressed: _transfer.choosing ? null : _transfer.clearSelection,
            child: const Text('清空所选'),
          ),
        ],
      ],
    ),
  );

  List<Widget> _share() {
    final ipv4 = _transfer.ipv4Invitation;
    final ipv6 = _transfer.ipv6Invitation;
    final useIpv6 = ipv6 != null && (_useIpv6 || ipv4 == null);
    final invitation = useIpv6 ? ipv6 : ipv4;
    return [
      _heading('邀请接收'),
      const SizedBox(height: 5),
      if (ipv4 != null && ipv6 != null)
        Center(
          child: SegmentedButton<bool>(
            segments: const [
              ButtonSegment(value: false, label: Text('IPv4')),
              ButtonSegment(value: true, label: Text('IPv6')),
            ],
            selected: {useIpv6},
            onSelectionChanged: (value) =>
                setState(() => _useIpv6 = value.single),
          ),
        ),
      _note(
        useIpv6 ? '接收方可粘贴 IPv6 连接信息，手机也可扫码。' : '接收方可粘贴连接信息，也可在同一网段搜索或用手机扫码。',
      ),
      if (invitation != null) ...[
        Padding(
          padding: const EdgeInsets.all(12),
          child: Center(
            child: Semantics(
              image: true,
              label: '配对二维码',
              child: CustomPaint(
                size: const Size.square(168),
                painter: _TransferQr(invitation.width, invitation.pixels),
              ),
            ),
          ),
        ),
        Center(
          child: TextButton.icon(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: invitation.ticket));
              if (mounted) _notice('已复制快传连接信息');
            },
            icon: const Icon(Icons.copy_outlined),
            label: const Text('复制连接信息'),
          ),
        ),
      ],
      if (_transfer.peers.isNotEmpty)
        Row(
          children: [
            Expanded(
              child: Text(
                '接收设备',
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
            TextButton(
              onPressed: _transfer.peers.any((peer) => peer.finished)
                  ? _transfer.clearPeerRecords
                  : null,
              child: const Text('清空记录'),
            ),
          ],
        ),
      for (final peer in _transfer.peers) _sendingPeerTile(peer),
      const SizedBox(height: 8),
      _actions([OutlinedButton(onPressed: _home, child: const Text('停止发送'))]),
    ];
  }

  Widget _sendingPeerTile(QuickTransferPeer peer) {
    final progress = peer.progress;
    final percentage = progress == null
        ? null
        : '${(progress * 100).toStringAsFixed(2)}%';
    final showProgress = progress != null || peer.status == '正在发送';
    return ListTile(
      key: ObjectKey(peer),
      dense: true,
      leading: const Icon(Icons.devices_outlined),
      title: Text(peer.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Padding(
        padding: EdgeInsets.only(bottom: showProgress ? 4 : 0),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              peer.bytes > 0
                  ? '${peer.status} · ${formatTransferBytes(peer.bytes)}'
                  : peer.status,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
            if (showProgress) ...[
              const SizedBox(height: 5),
              Row(
                children: [
                  Expanded(
                    child: LinearProgressIndicator(
                      value: progress,
                      minHeight: 4,
                      borderRadius: BorderRadius.circular(4),
                      backgroundColor: _colors.surfaceContainerHigh,
                      semanticsLabel: '${peer.name} 的发送进度',
                      semanticsValue: percentage,
                    ),
                  ),
                  if (percentage != null) ...[
                    const SizedBox(width: 8),
                    ExcludeSemantics(
                      child: Text(
                        percentage,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: _colors.primary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ],
        ),
      ),
      trailing: peer.finished
          ? IconButton(
              tooltip: '删除记录',
              visualDensity: VisualDensity.compact,
              onPressed: () => _transfer.removePeerRecord(peer),
              icon: const Icon(Icons.delete_outline_rounded),
            )
          : null,
    );
  }

  List<Widget> _pairing() => [
    _heading('输入配对码'),
    _note(_transfer.senderName ?? ''),
    const SizedBox(height: 12),
    TextField(
      controller: _code,
      autofocus: true,
      obscureText: true,
      maxLength: 32,
      onSubmitted: (value) {
        if (value.trim().isNotEmpty) _transfer.submit(value.trim());
      },
      decoration: const InputDecoration(
        labelText: '发送方的配对码',
        border: OutlineInputBorder(),
      ),
    ),
    _actions([
      FilledButton(
        onPressed: () {
          if (_code.text.trim().isNotEmpty) _transfer.submit(_code.text.trim());
        },
        child: const Text('配对连接'),
      ),
      TextButton(onPressed: _home, child: const Text('取消')),
    ]),
  ];

  List<Widget> _reviewActions() => [
    if (!_transfer.canSelectIncoming) _note('此发送端需要整批接收'),
    if (_savings(
          _transfer.canSelectIncoming
              ? _transfer.incomingSelection
              : _transfer.incoming,
        )
        case final saved when saved > 0)
      _note('续传文件仅发送已下载的部分，节省 ${formatTransferBytes(saved)}'),
    const SizedBox(height: 12),
    _destinationCard(),
    const SizedBox(height: 12),
    _actions([
      FilledButton.icon(
        onPressed: _editingDestination || !_transfer.canReceive
            ? null
            : _transfer.receiveSelected,
        icon: const Icon(Icons.download_rounded),
        label: const Text('接收文件'),
      ),
      TextButton(
        onPressed: () {
          _editingDestination = false;
          _transfer.reject();
        },
        child: const Text('取消'),
      ),
    ]),
  ];

  Widget _destinationCard() => DecoratedBox(
    decoration: BoxDecoration(
      color: _colors.surfaceContainerLow,
      border: Border.all(color: _colors.outlineVariant),
      borderRadius: BorderRadius.circular(12),
    ),
    child: Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: _colors.primaryContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Icon(
                  Icons.folder_outlined,
                  size: 18,
                  color: _colors.onPrimaryContainer,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  '保存位置',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              if (!_editingDestination)
                OutlinedButton(
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(56, 32),
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () {
                    _destinationPath.text = _transfer.destination;
                    setState(() => _editingDestination = true);
                  },
                  child: const Text('更改'),
                ),
            ],
          ),
          if (_editingDestination) ...[
            const SizedBox(height: 10),
            TextField(
              controller: _destinationPath,
              autofocus: true,
              decoration: const InputDecoration(
                labelText: '保存路径',
                border: OutlineInputBorder(),
                isDense: true,
              ),
              onSubmitted: _pickerOpen ? null : _saveDestination,
            ),
            const SizedBox(height: 4),
            Wrap(
              alignment: WrapAlignment.end,
              spacing: 6,
              children: [
                TextButton(
                  onPressed: _pickerOpen
                      ? null
                      : () => _pick(folder: true, destination: true),
                  child: Text(_pickerOpen ? '正在打开…' : '浏览…'),
                ),
                TextButton(
                  onPressed: _pickerOpen
                      ? null
                      : () => setState(() => _editingDestination = false),
                  child: const Text('取消更改'),
                ),
                FilledButton.tonal(
                  onPressed: _pickerOpen
                      ? null
                      : () => _saveDestination(_destinationPath.text),
                  child: const Text('确认目录'),
                ),
              ],
            ),
          ] else
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 42, top: 4),
              child: _destinationLabel(),
            ),
        ],
      ),
    ),
  );

  Widget _destinationLabel() {
    final separator = Platform.pathSeparator;
    final path = Platform.isWindows
        ? _transfer.destination.replaceAll('/', separator)
        : _transfer.destination;
    final style =
        (Theme.of(context).textTheme.bodyMedium ??
                DefaultTextStyle.of(context).style)
            .copyWith(color: _colors.onSurfaceVariant);
    return Tooltip(
      message: path,
      excludeFromSemantics: true,
      child: Semantics(
        label: path,
        excludeSemantics: true,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final painter = TextPainter(
              maxLines: 1,
              textDirection: TextDirection.ltr,
              textScaler: MediaQuery.textScalerOf(context),
            );
            bool fits(String value) {
              painter.text = TextSpan(text: value, style: style);
              painter.layout();
              return painter.width <= constraints.maxWidth;
            }

            var label = path;
            try {
              if (!fits(path)) {
                final parts = path
                    .split(separator)
                    .where((part) => part.isNotEmpty)
                    .toList();
                if (parts.length > 1) {
                  final root = Platform.isWindows
                      ? (path.startsWith(r'\\') ? r'\\' : '') +
                            parts.first +
                            separator
                      : separator;
                  label = parts.last;
                  for (
                    var count = min(2, parts.length - 1);
                    count > 0;
                    count--
                  ) {
                    final tail = parts
                        .skip(parts.length - count)
                        .join(separator);
                    final abbreviated = '$root…$separator$tail';
                    if (fits(abbreviated)) {
                      label = abbreviated;
                      break;
                    }
                  }
                }
              }
            } finally {
              painter.dispose();
            }
            return Text(
              label,
              style: style,
              textDirection: TextDirection.ltr,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            );
          },
        ),
      ),
    );
  }

  void _saveDestination(String path) {
    if (_transfer.updateDestination(path)) {
      setState(() => _editingDestination = false);
    }
  }

  List<Widget> _progress() {
    final total = quickTransferTotalBytes(_transfer.incoming);
    return [
      _heading('正在接收'),
      _note(_transfer.currentFile),
      const SizedBox(height: 16),
      LinearProgressIndicator(
        value: total != null && total > 0
            ? min(1, _transfer.bytes / total)
            : null,
      ),
      const SizedBox(height: 6),
      _note(
        [
          '${_transfer.completed}/${_transfer.incoming.where((item) => !item.directory).length} 个文件',
          formatTransferBytes(_transfer.bytes),
          if (_transfer.speed > 0) '${formatTransferBytes(_transfer.speed)}/s',
        ].join(' · '),
      ),
      _actions([TextButton(onPressed: _home, child: const Text('取消传输'))]),
    ];
  }

  List<Widget> _received() => [
    const Center(child: Icon(Icons.check_circle_outline_rounded, size: 34)),
    const SizedBox(height: 6),
    _heading('接收完成'),
    _note(
      '${_transfer.completed} 个文件 · ${formatTransferBytes(_transfer.bytes)}',
    ),
    if (_savings(_transfer.incoming) case final saved when saved > 0)
      _note('已跳过 ${formatTransferBytes(saved)} 未下载区域'),
    if (widget.onOpenPartial case final open?) ...[
      if (_transfer.receivedPartials.isNotEmpty) ...[
        const SizedBox(height: 16),
        _heading('可继续下载'),
        for (final path in _transfer.receivedPartials)
          ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.downloading_outlined),
            title: Text(
              File(path).uri.pathSegments.last,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            trailing: const Icon(Icons.chevron_right),
            onTap: () => open(path),
          ),
      ],
    ],
    if (_transfer.receivedFolder case final folder?) ...[
      const SizedBox(height: 10),
      _note(folder),
      const SizedBox(height: 8),
      _actions([
        FilledButton.icon(
          onPressed: () => _openFolder(folder),
          icon: const Icon(Icons.folder_open),
          label: const Text('打开文件夹'),
        ),
        TextButton(onPressed: _home, child: const Text('完成')),
      ]),
    ],
  ];

  int _savings(Iterable<QuickTransferEntry> entries) {
    var saved = 0;
    for (final entry in entries) {
      if (entry.partial case final partial?) {
        saved += partial.fileBytes - (entry.bytes ?? partial.fileBytes);
      }
    }
    return saved;
  }

  List<Widget> _history() {
    final history = _transfer.history;
    if (history.isEmpty) return [_note('暂无接收记录')];

    return [
      Align(
        alignment: AlignmentDirectional.centerEnd,
        child: TextButton(
          onPressed: _transfer.clearHistory,
          child: const Text('清空历史'),
        ),
      ),
      for (final item in history) _historyRecord(item),
    ];
  }

  Widget _historyRecord(QuickTransferReceipt item) {
    final date = item.at.toLocal();
    String twoDigits(int value) => value.toString().padLeft(2, '0');
    final timestamp =
        '${date.year.toString().padLeft(4, '0')}-${twoDigits(date.month)}-${twoDigits(date.day)} '
        '${twoDigits(date.hour)}:${twoDigits(date.minute)}:${twoDigits(date.second)}';
    final details = _expandedHistory;
    final expanded = details?.receipt == item.identity;
    void toggle() => setState(() {
      _expandedHistory = expanded
          ? null
          : (receipt: item.identity, entries: _transfer.readHistoryFiles(item));
    });

    return Column(
      key: ValueKey(item.identity),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ListTile(
          contentPadding: const EdgeInsetsDirectional.only(start: 12),
          onTap: toggle,
          title: Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(
            '${item.files} 个文件 · ${formatTransferBytes(item.bytes)}\n$timestamp',
          ),
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              IconButton(
                tooltip: expanded ? '收起文件明细' : '展开文件明细',
                visualDensity: VisualDensity.compact,
                onPressed: toggle,
                icon: Icon(
                  expanded
                      ? Icons.keyboard_arrow_down_rounded
                      : Icons.chevron_right_rounded,
                ),
              ),
              IconButton(
                tooltip: '打开文件夹',
                visualDensity: VisualDensity.compact,
                onPressed: () => _openFolder(item.folder),
                icon: const Icon(Icons.folder_open_outlined),
              ),
              IconButton(
                tooltip: '删除记录',
                visualDensity: VisualDensity.compact,
                onPressed: () => _transfer.removeHistoryRecord(item),
                icon: const Icon(Icons.delete_outline_rounded),
              ),
            ],
          ),
        ),
        if (expanded)
          Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(16, 0, 8, 8),
            child: FutureBuilder<List<QuickTransferEntry>?>(
              future: details!.entries,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return _note('正在读取文件明细…');
                }
                if (snapshot.hasError) return _note('无法读取保存目录');
                final entries = snapshot.data;
                if (entries == null) return _note('找不到原保存目录');
                if (entries.isEmpty) return _note('保存目录内暂无文件');
                return _entryList(entries);
              },
            ),
          ),
      ],
    );
  }

  List<Widget> _busy(String title) => [
    const Center(child: CircularProgressIndicator()),
    const SizedBox(height: 14),
    _heading(title),
    _actions([TextButton(onPressed: _home, child: const Text('取消'))]),
  ];

  Widget _entryList(List<QuickTransferEntry> shown) => SizedBox(
    height: min(224.0, shown.length * 36.0),
    child: ListView.builder(
      primary: false,
      itemExtent: 36,
      itemCount: shown.length,
      itemBuilder: (context, index) {
        final entry = shown[index];
        return Row(
          children: [
            Icon(
              entry.directory
                  ? Icons.folder_outlined
                  : Icons.description_outlined,
              size: 18,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Tooltip(
                message: entry.path.join('/'),
                child: Text(
                  entry.path.join('/'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            if (entry.bytes case final bytes?) Text(formatTransferBytes(bytes)),
          ],
        );
      },
    ),
  );

  Widget _heading(String text) => Text(
    text,
    textAlign: TextAlign.center,
    style: Theme.of(context).textTheme.titleSmall,
  );

  Widget _note(String text) => Text(
    text,
    textAlign: TextAlign.center,
    style: TextStyle(color: _colors.onSurfaceVariant),
  );

  Widget _actions(List<Widget> buttons) => Wrap(
    alignment: WrapAlignment.center,
    spacing: 8,
    runSpacing: 5,
    children: buttons,
  );
}

class _DropZoneBorder extends CustomPainter {
  const _DropZoneBorder(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final outline = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          (Offset.zero & size).deflate(0.5),
          const Radius.circular(11.5),
        ),
      );
    final stroke = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;
    for (final metric in outline.computeMetrics()) {
      for (var offset = 0.0; offset < metric.length; offset += 7) {
        canvas.drawPath(
          metric.extractPath(offset, min(offset + 4, metric.length)),
          stroke,
        );
      }
    }
  }

  @override
  bool shouldRepaint(_DropZoneBorder oldDelegate) => color != oldDelegate.color;
}

class _TransferQr extends CustomPainter {
  const _TransferQr(this.width, this.pixels);
  final int width;
  final String pixels;

  @override
  void paint(Canvas canvas, Size size) {
    if (width <= 0 || pixels.length != width * width) return;
    final step = size.shortestSide / (width + 8);
    canvas.drawRect(Offset.zero & size, Paint()..color = Colors.white);
    final black = Paint()
      ..color = Colors.black
      ..isAntiAlias = false;
    for (var y = 0; y < width; y++) {
      for (var x = 0; x < width; x++) {
        if (pixels.codeUnitAt(y * width + x) == 49) {
          canvas.drawRect(
            Rect.fromLTRB(
              ((x + 4) * step).roundToDouble(),
              ((y + 4) * step).roundToDouble(),
              ((x + 5) * step).roundToDouble(),
              ((y + 5) * step).roundToDouble(),
            ),
            black,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(_TransferQr oldDelegate) =>
      width != oldDelegate.width || pixels != oldDelegate.pixels;
}

Future<List<String>> _pickTransferPaths({
  required bool folder,
  String? initial,
}) async {
  if (Platform.isLinux || Platform.isMacOS) {
    const files = MethodChannel('clear_download/linux_files');
    if (folder) {
      final path = await files.invokeMethod<String>('transferFolder', initial);
      return path == null ? [] : [path];
    }
    return await files.invokeListMethod<String>('transferFiles') ?? [];
  }
  if (!Platform.isWindows) return [];
  const browser = MethodChannel('clear_download/browser');
  return await browser.invokeListMethod<String>('pickQuickTransferPaths', {
        'folder': folder,
        if (initial != null) 'initial': initial,
      }) ??
      [];
}
