import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'cast_preparation.dart';
import 'cast_server.dart' show CastTranscode, CastTranscodeResolution;
import 'cast_video_format.dart';
import 'dlna_cast.dart';
import 'video_playlist.dart';
import 'native_dialog.dart';

class CastDevicePicker extends StatefulWidget {
  const CastDevicePicker({
    super.key,
    required this.recent,
    required this.onDevice,
    this.current,
    this.onWirelessDisplay,
    this.onRemote,
  });

  final CastDevice? recent;
  final CastDevice? current;
  final Future<String?> Function(CastDevice, CastPreparation) onDevice;
  final Future<String?> Function()? onWirelessDisplay;
  final VoidCallback? onRemote;

  @override
  State<CastDevicePicker> createState() => _CastDevicePickerState();
}

class _CastDevicePickerState extends State<CastDevicePicker> {
  final _devices = <CastDevice>[];
  StreamSubscription<CastDevice>? _search;
  bool _connecting = false;
  String _status = '正在搜索附近设备…';
  CastPreparation? _preparation;

  @override
  void initState() {
    super.initState();
    _scan();
  }

  void _scan() {
    unawaited(_search?.cancel());
    _devices.clear();
    if (widget.current case final current?) _devices.add(current);
    _status = '正在搜索附近设备…';
    var failed = false;
    _search = DlnaDiscovery()
        .discover(recent: widget.recent)
        .listen(
          (device) {
            if (!_devices.contains(device)) setState(() => _devices.add(device));
          },
          onError: (Object _) => failed = true,
          onDone: () => setState(() {
            _status = _devices.any((device) => device != widget.current)
                ? '请选择投屏设备'
                : failed
                ? '搜索失败，请重试'
                : widget.current != null
                ? '暂未找到其他在线设备'
                : widget.onWirelessDisplay != null
                ? '未找到 DLNA 设备。请确认电脑和电视连接同一局域网，并开启电视的投屏接收。'
                : '暂未找到在线设备';
          }),
        );
  }

  Future<void> _connect(CastDevice device) async {
    if (_connecting) return;
    unawaited(_search?.cancel());
    setState(() {
      _connecting = true;
      _status = '正在连接 ${device.name}…';
    });
    final preparation = CastPreparation((message) {
      if (mounted && _preparation != null) setState(() => _status = message);
    });
    _preparation = preparation;
    final error = await widget.onDevice(device, preparation);
    _preparation = null;
    if (mounted && error != null) {
      setState(() {
        _connecting = false;
        _status = error;
      });
    }
  }

  @override
  void dispose() {
    final preparation = _preparation;
    _preparation = null;
    preparation?.cancel();
    unawaited(_search?.cancel());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListView(
    shrinkWrap: true,
    padding: const EdgeInsets.symmetric(vertical: 4),
    children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
        child: Semantics(
          liveRegion: true,
          child: Text(_status, style: Theme.of(context).textTheme.bodySmall),
        ),
      ),
      if (_connecting && widget.current == null && _preparation?.canCancel == true)
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            icon: const Icon(Icons.close, size: 16),
            onPressed: () => _preparation?.cancel(),
            label: Text(_preparation?.accepted == true ? '取消并停止本次投屏' : '取消准备'),
          ),
        ),
      for (final device in _devices)
        ListTile(
          dense: true,
          minTileHeight: 34,
          leading: Icon(device == widget.current ? Icons.cast_connected : Icons.cast, size: 17),
          title: Text(
            device == widget.current
                ? '${device.name} · 当前设备'
                : device == widget.recent
                ? '${device.name} · 上次使用'
                : device.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          onTap: _connecting || device == widget.current
              ? null
              : () => unawaited(_connect(device)),
        ),
      Wrap(
        children: [
          TextButton(
            onPressed: _connecting ? null : () => setState(_scan),
            child: const Text('重新搜索'),
          ),
          if (widget.onRemote case final open?)
            TextButton(onPressed: _connecting ? null : open, child: const Text('投屏遥控')),
          if (widget.onWirelessDisplay case final openDisplay?)
            TextButton(
              onPressed: _connecting
                  ? null
                  : () async {
                      final error = await openDisplay();
                      if (mounted && error != null) {
                        setState(() => _status = error);
                      }
                    },
              child: const Text('Windows 无线显示'),
            ),
        ],
      ),
    ],
  );
}

class CastStartDialog extends StatefulWidget {
  const CastStartDialog({super.key, required this.onDevice, this.recordId});

  final String? recordId;

  final Future<String?> Function(BuildContext, CastDevice, CastPreparation) onDevice;

  @override
  State<CastStartDialog> createState() => _CastStartDialogState();
}

class _CastStartDialogState extends State<CastStartDialog> {
  bool _connecting = false;

  @override
  Widget build(BuildContext context) {
    final manager = CastManager.instance;
    return PopScope(
      canPop: !_connecting,
      child: WindowAlertDialog(
        title: const Text('投屏到电视'),
        canClose: !_connecting,
        content: SizedBox(
          width: 360,
          height: 280,
          child: CastDevicePicker(
            recent: manager.session?.device ?? manager.lastDevice,
            onRemote: manager.session == null
                ? null
                : () => Navigator.pop(context, manager.session),
            onDevice: (device, preparation) async {
              setState(() => _connecting = true);
              String? error;
              try {
                error = await widget.onDevice(context, device, preparation);
              } on CastPreparationException catch (failure) {
                error = failure.message;
              } on CastTranscodeFailed catch (failure) {
                error = failure.message.toString();
              } catch (_) {
                error = '无法连接设备，请检查本机和电视是否在同一局域网';
              }
              if (error != null && mounted) {
                setState(() => _connecting = false);
              }
              return error;
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: _connecting ? null : () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }
}

Future<void> _showCastDevicePicker(
  BuildContext context,
  CastSession session,
) async {
  var connecting = false;
  await showAppDialog<void>(
    context: context,
    useRootNavigator: false,
    barrierDismissible: false,
    builder: (context) => StatefulBuilder(
      builder: (context, update) => PopScope(
        canPop: !connecting,
        child: WindowAlertDialog(
          title: const Text('切换投屏设备'),
          canClose: !connecting,
          content: SizedBox(
            width: 360,
            height: 280,
            child: CastDevicePicker(
              recent: CastManager.instance.lastDevice,
              current: session.device,
              onDevice: (device, _) async {
                update(() => connecting = true);
                try {
                  await CastManager.instance.switchDevice(
                    expected: session,
                    device: device,
                  );
                  if (context.mounted) Navigator.pop(context);
                  return null;
                } catch (_) {
                  if (context.mounted) update(() => connecting = false);
                  return session.active ? '切换设备失败，请重试' : '投屏已结束';
                }
              },
            ),
          ),
          actions: [
            TextButton(
              onPressed: connecting ? null : () => Navigator.pop(context),
              child: const Text('关闭'),
            ),
          ],
        ),
      ),
    ),
  );
}

class CastRemotePage extends StatefulWidget {
  const CastRemotePage({
    super.key,
    required this.session,
    required this.onStop,
    this.isSelected = true,
    this.onMini,
    this.diagnostics,
  });

  final CastSession session;
  final Future<void> Function() onStop;
  final bool isSelected;
  final VoidCallback? onMini;
  final CastDiagnostics Function()? diagnostics;

  @override
  State<CastRemotePage> createState() => _CastRemotePageState();
}

class _CastRemotePageState extends State<CastRemotePage> {
  final _keyboardFocus = FocusNode(debugLabel: 'Cast remote');
  final _progressFocus = FocusNode(debugLabel: 'Cast progress');
  final _volumeFocus = FocusNode(debugLabel: 'Cast volume');
  late final Timer _timer;
  late CastDevice _device;
  Duration _position = Duration.zero;
  Duration? _duration;
  Duration? _televisionPosition;
  Duration? _televisionDuration;
  bool _estimatedPosition = false;
  double? _seekDrag;
  double? _seekHover;
  double? _volumeDrag;
  int? _volume;
  String? _transport;
  Future<void>? _poll;
  bool _readingVolume = false;
  bool _retryingStatus = false;
  int _missedPolls = 0;
  int _missedPositions = 0;
  String? _pendingAction;
  Future<void>? _commandDone;
  bool _stopping = false;
  int _commandRevision = 0;
  String? _error;
  VoidCallback? _retryAction;
  late String _mediaUrl;
  late String _media;

  bool get _hasVolume => widget.session.device.renderingControlUrl != null;
  bool get _controlsBusy =>
      _pendingAction != null || _stopping ||
      widget.session.switching || !widget.session.active;
  bool get _previewInterrupted =>
      widget.session.isDownloadPreview && widget.session.previewInterrupted;
  bool get _playing =>
      !_previewInterrupted && !widget.session.reachedEnd && _transport == 'PLAYING';
  bool get _canTogglePlayback =>
      !_controlsBusy && (_previewInterrupted || _transport != 'TRANSITIONING');
  bool get _canStep => !_controlsBusy &&
      ((_duration?.inMilliseconds ?? 0) > 0 || widget.session.canSetPlaybackSpeed);

  @override
  void initState() {
    super.initState();
    _device = widget.session.device;
    _mediaUrl = widget.session.mediaUrl;
    _media = widget.session.media;
    _position = widget.session.cachedSourcePosition ?? Duration.zero;
    // The remote's shortcuts take precedence over a focused slider's arrows.
    FocusManager.instance.addEarlyKeyEventHandler(_handlePlaybackKey);
    widget.session.addListener(_sessionChanged);
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (widget.isSelected) unawaited(_refresh());
    });
  }

  @override
  void didUpdateWidget(CastRemotePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.isSelected && !widget.isSelected) _commandRevision++;
    if (!oldWidget.isSelected && widget.isSelected) {
      widget.session.invalidatePoll();
      _poll = null;
      unawaited(_refresh());
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.isSelected) _keyboardFocus.requestFocus();
      });
    }
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_handlePlaybackKey);
    widget.session.removeListener(_sessionChanged);
    _timer.cancel();
    _keyboardFocus.dispose();
    _progressFocus.dispose();
    _volumeFocus.dispose();
    super.dispose();
  }

  KeyEventResult _handlePlaybackKey(KeyEvent event) {
    if (!widget.isSelected || !_keyboardFocus.hasFocus) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final toggle = key == LogicalKeyboardKey.space;
    final step = switch (key) {
      LogicalKeyboardKey.arrowLeft => -5000,
      LogicalKeyboardKey.arrowRight => 5000,
      _ => 0,
    };
    if ((!toggle && step == 0) ||
        !SingleActivator(key).accepts(event, HardwareKeyboard.instance)) {
      return KeyEventResult.ignored;
    }
    if (toggle) {
      if (!_keyboardFocus.hasPrimaryFocus && !_progressFocus.hasFocus) {
        return KeyEventResult.ignored;
      }
      if (event is KeyDownEvent && _canTogglePlayback) {
        unawaited(_togglePlayback());
      }
    } else {
      if (_volumeFocus.hasFocus) return KeyEventResult.ignored;
      if (_canStep) {
        final position = _seekDrag ?? _position.inMilliseconds.toDouble();
        unawaited(_seek(position + step));
      }
    }
    return KeyEventResult.handled;
  }

  void _sessionChanged() {
    final current = widget.session.mediaUrl;
    setState(() {
      final deviceChanged = _device != widget.session.device;
      _device = widget.session.device;
      if (deviceChanged) {
        _volume = null;
        _volumeDrag = null;
      }
      if (current == _mediaUrl) return;
      _mediaUrl = current;
      _televisionPosition = null;
      _televisionDuration = null;
      _estimatedPosition = false;
      if (_media != widget.session.media) {
        _media = widget.session.media;
        _position = widget.session.cachedSourcePosition ?? Duration.zero;
        _duration = null;
        _transport = null;
        _seekDrag = null;
      }
      _error = null;
      _retryAction = null;
      _missedPolls = 0;
      _missedPositions = 0;
    });
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    if (!widget.isSelected || _controlsBusy) return;
    if (_poll case final pending?) return pending;
    final poll = Completer<void>();
    _poll = poll.future;
    final current = _mediaUrl;
    final revision = _commandRevision;
    bool canApply() =>
        mounted && widget.isSelected && !_controlsBusy && current == _mediaUrl &&
        revision == _commandRevision;
    try {
      final session = widget.session;
      final position = session.pollPosition().then<CastPositionInfo?>(
        (info) => info,
        onError: (Object _, StackTrace _) => null,
      );
      final transport = await session.pollTransport();
      if (!canApply()) return;
      setState(() {
        _transport = transport;
        _missedPolls = 0;
      });
      if (_hasVolume && !session.restoringSettings) unawaited(_refreshVolume(session, canApply));
      final info = await position;
      if (!canApply()) return;
      setState(() {
        if (info?.position != null || transport == 'TRANSITIONING') {
          _missedPositions = 0;
        } else if (_missedPositions < 2) {
          _missedPositions++;
        }
        _duration = info?.duration ?? _duration;
        if (_previewInterrupted) {
          // A renderer can reset its clock to zero when the preview stalls.
          _position = session.cachedSourcePosition ?? _position;
        } else {
          _position = session.reachedEnd
              ? _duration ?? info?.position ?? _position
              : info?.position ?? _position;
        }
        _televisionPosition = info?.televisionPosition;
        _televisionDuration = info?.televisionDuration;
        _estimatedPosition = info?.estimated ?? _estimatedPosition;
      });
    } catch (_) {
      if (canApply() && _missedPolls < 2) {
        setState(() => _missedPolls++);
      }
    } finally {
      if (identical(_poll, poll.future)) _poll = null;
      poll.complete();
    }
  }

  Future<void> _refreshVolume(CastSession session, bool Function() canApply) async {
    if (_readingVolume) return;
    _readingVolume = true;
    int? volume;
    try {
      volume = await session.pollVolume();
    } catch (_) {
      // Volume queries are optional even when transport is available.
    } finally {
      _readingVolume = false;
      if (canApply()) setState(() => _volume = volume);
    }
  }

  Future<void> _retryStatus() async {
    if (_retryingStatus || _controlsBusy) return;
    _keyboardFocus.requestFocus();
    widget.session.invalidatePoll();
    setState(() => _retryingStatus = true);
    try {
      await _refresh();
    } finally {
      if (mounted) setState(() => _retryingStatus = false);
    }
  }

  Future<void> _run(
    Future<void> Function() action, {
    required String status,
    String error = '电视未响应，请重试',
    bool waitBeforeStop = true,
  }) async {
    if (_controlsBusy) return;
    final revision = ++_commandRevision;
    final command = waitBeforeStop ? Completer<void>() : null;
    _commandDone = command?.future;
    setState(() {
      _pendingAction = status;
      _error = null;
      _retryAction = null;
    });
    try {
      await action();
    } catch (failure) {
      if (mounted && revision == _commandRevision && widget.session.active) {
        setState(() {
          _error = switch (failure) {
            CastPlaybackSpeedUnsupported() => '这台电视不支持所选投屏倍速',
            CastTranscodeFailed(:final message) => message.toString(),
            _ => error,
          };
          _retryAction = () {
            _keyboardFocus.requestFocus();
            unawaited(_run(
              action,
              status: status,
              error: error,
              waitBeforeStop: waitBeforeStop,
            ));
          };
        });
      }
    } finally {
      _commandDone = null;
      command?.complete();
      if (mounted) {
        setState(() => _pendingAction = null);
        widget.session.invalidatePoll();
        _poll = null;
        unawaited(_refresh());
      }
    }
  }

  Future<void> _stop() async {
    final session = widget.session;
    if (_stopping || !session.active) return;
    final onStop = widget.onStop;
    final commandDone = session.switching ? null : _commandDone;
    _commandRevision++;
    setState(() {
      _stopping = true;
      _error = null;
      _retryAction = null;
    });
    try {
      // A standalone Play or Seek must finish before Stop. The cast manager
      // already coordinates cancellation and cleanup for stream changes.
      if (commandDone != null) await commandDone;
      if (session.active) await onStop();
    } catch (_) {
      if (mounted) {
        setState(() {
          _error = '无法停止投屏，请重试';
          _retryAction = () => unawaited(_stop());
        });
      }
    } finally {
      if (mounted) {
        setState(() => _stopping = false);
        unawaited(_refresh());
      }
    }
  }

  Future<void> _showPlaylist() async {
    final session = widget.session;
    if (_controlsBusy) return;
    await _run(session.refreshPlaylist, status: '正在更新播放列表…');
    if (!mounted || !session.active || session.playlist == null) return;
    await showAppDialog<void>(
      context: context,
      builder: (_) => FloatingDialogFrame(
        title: const Text('播放列表'),
        constraints: const BoxConstraints.tightFor(width: 560),
        closeTooltip: '关闭播放列表',
        child: _CastPlaylistSheet(session: session),
      ),
    );
  }

  Future<void> _togglePlayback() {
    if (_previewInterrupted) return _retryPreview();
    final playing = !_playing;
    return _run(() async {
      if (playing) {
        await widget.session.resume();
      } else {
        await widget.session.pause();
      }
      if (mounted && !_stopping && widget.session.active) {
        setState(() => _transport = playing ? 'PLAYING' : 'PAUSED_PLAYBACK');
      }
    }, status: playing ? '正在继续播放…' : '正在暂停…');
  }

  Future<void> _retryPreview() {
    _keyboardFocus.requestFocus();
    final source = widget.session.cachedSourcePosition ?? _position;
    return _seek(source.inMilliseconds.toDouble());
  }

  Future<void> _changeStream(
    Future<void> Function() action, {
    required String status,
    required String error,
  }) {
    final preview = widget.session.isDownloadPreview;
    return _run(
      action,
      status: preview ? '$status · 等待下载数据…' : '$status…',
      error: preview ? '$error，请检查下载进度后重试' : '$error，请重试',
    );
  }

  Future<void> _seek(double milliseconds) {
    final limit = _duration?.inMilliseconds;
    var target = milliseconds.round();
    if (target < 0) target = 0;
    if (limit != null && limit > 0 && target > limit) target = limit;
    final position = Duration(milliseconds: target);
    return _changeStream(() async {
      Duration? actual;
      try {
        actual = await widget.session.seek(position);
        if (actual == null && widget.session.active) {
          throw StateError('电视未确认跳转');
        }
      } finally {
        if (mounted) {
          setState(() {
            _position = actual ?? _position;
            _seekDrag = null;
          });
        }
      }
    },
      status: '正在跳转到 ${_clock(position)}',
      error: '无法调整投屏进度',
    );
  }

  String _clock(Duration value) {
    final minutes = value.inMinutes;
    final seconds = (value.inSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  Widget _progressSlider(double position, double max, bool busy) =>
      LayoutBuilder(
        builder: (context, constraints) {
          final width = constraints.maxWidth;
          final inset = (width / 4).clamp(0.0, 24.0);
          final trackWidth = width - 2 * inset;
          final hover = _seekHover;
          final rtl = Directionality.of(context) == TextDirection.rtl;
          final theme = Theme.of(context);
          final colors = theme.colorScheme;
          final labelWidth = width.clamp(0.0, 80.0);

          void preview(double x) {
            if (trackWidth <= 0) return;
            final fraction = ((x - inset) / trackWidth).clamp(0.0, 1.0);
            if (_seekHover != fraction) setState(() => _seekHover = fraction);
          }

          return MouseRegion(
            onEnter: (event) => preview(event.localPosition.dx),
            onHover: (event) => preview(event.localPosition.dx),
            onExit: (_) {
              if (_seekHover != null) setState(() => _seekHover = null);
            },
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                Slider(
                  focusNode: _progressFocus,
                  padding: EdgeInsets.symmetric(horizontal: inset, vertical: 14),
                  max: max > 0 ? max : 1,
                  value: position,
                  semanticFormatterCallback: (value) =>
                      '原片进度 ${_clock(Duration(milliseconds: value.round()))}',
                  onChanged: busy || max <= 0
                      ? null
                      : (value) => setState(() {
                          _seekDrag = value;
                          if (_seekHover != null) {
                            _seekHover = rtl ? 1 - value / max : value / max;
                          }
                        }),
                  onChangeEnd: busy || max <= 0 ? null : _seek,
                ),
                if (hover != null && max > 0)
                  Positioned(
                    bottom: 36,
                    left: (inset + hover * trackWidth - labelWidth / 2).clamp(
                      0.0,
                      width - labelWidth,
                    ),
                    width: labelWidth,
                    child: IgnorePointer(
                      child: Center(
                        child: Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                          decoration: BoxDecoration(
                            color: colors.inverseSurface,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: Text(
                            _clock(
                              Duration(
                                milliseconds: (max * (rtl ? 1 - hover : hover)).round(),
                              ),
                            ),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: colors.onInverseSurface,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          );
        },
      );

  String _metric(double value) =>
      value.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');

  Widget _remoteMenu<T extends Enum>({
    required IconData icon,
    required String tooltip,
    required String label,
    required T current,
    required List<T> choices,
    required String Function(T) title,
    required ValueChanged<T> onSelected,
    required bool busy,
    double width = 148,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final foreground = busy ? theme.disabledColor : colors.onSurfaceVariant;
    final radius = BorderRadius.circular(12);
    return PopupMenuButton<T>(
      tooltip: tooltip,
      enabled: !busy,
      position: PopupMenuPosition.under,
      offset: const Offset(0, 5),
      borderRadius: radius,
      menuPadding: const EdgeInsets.all(5),
      constraints: BoxConstraints(minWidth: width, maxWidth: 260),
      color: colors.surfaceContainerLowest,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      shadowColor: colors.shadow.withValues(alpha: 0.3),
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: colors.outlineVariant),
      ),
      onSelected: (value) {
        if (value != current) onSelected(value);
      },
      itemBuilder: (_) => [
        for (final value in choices)
          PopupMenuItem<T>(
            value: value,
            height: 40,
            padding: EdgeInsets.zero,
            child: Semantics(
              selected: current == value,
              child: Ink(
                decoration: BoxDecoration(
                  borderRadius: radius,
                  color: current == value ? colors.primaryContainer : null,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          title(value),
                          style: theme.textTheme.bodyMedium?.copyWith(
                            color: current == value ? colors.onPrimaryContainer : colors.onSurface,
                            fontWeight: current == value ? FontWeight.w600 : FontWeight.w400,
                          ),
                        ),
                      ),
                      const SizedBox(width: 10),
                      SizedBox.square(
                        dimension: 18,
                        child: current == value
                            ? Icon(Icons.check_rounded, size: 18, color: colors.onPrimaryContainer)
                            : null,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
      child: Ink(
        decoration: BoxDecoration(
          color: colors.surfaceContainerLow,
          border: Border.all(color: colors.outlineVariant),
          borderRadius: radius,
        ),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 16, color: foreground),
            const SizedBox(width: 4),
            Text(label, style: theme.textTheme.labelMedium?.copyWith(color: foreground)),
            const SizedBox(width: 2),
            Icon(Icons.keyboard_arrow_down_rounded, size: 16, color: foreground),
          ],
        ),
      ),
    );
  }

  Widget _speedControls(CastSession session, bool busy) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Wrap(
      alignment: WrapAlignment.center,
      spacing: 6,
      runSpacing: 6,
      children: [
        _remoteMenu<CastPlaybackSpeed>(
          icon: Icons.speed_rounded,
          tooltip: '调整投屏倍速',
          label: '倍速 ${session.playbackSpeed.label}',
          current: session.playbackSpeed,
          choices: CastPlaybackSpeed.values,
          title: (speed) => speed.label,
          busy: busy,
          width: 122,
          onSelected: (speed) => _changeStream(
            () => session.setPlaybackSpeed(speed),
            status: '正在切换到 ${speed.label}',
            error: '无法调整投屏倍速',
          ),
        ),
        _remoteMenu<CastTranscodeResolution>(
          icon: Icons.high_quality_outlined,
          tooltip: '调整转码分辨率',
          label: session.transcodeResolution == CastTranscodeResolution.source
              ? '原分辨率' : '兼容 720p',
          current: session.transcodeResolution,
          choices: CastTranscodeResolution.values,
          title: (resolution) => switch (resolution) {
            CastTranscodeResolution.compatible => '兼容模式（最高 720p）',
            CastTranscodeResolution.source => '原分辨率',
          },
          busy: busy,
          width: 212,
          onSelected: (resolution) => _changeStream(
            () => session.setTranscodeResolution(resolution),
            status: '正在应用转码分辨率',
            error: '无法切换转码分辨率',
          ),
        ),
        if (session.sourceHdr != null)
          _remoteMenu<CastHdrMode>(
            icon: Icons.hdr_on_rounded,
            tooltip: 'HDR 模式',
            label: session.hdrMode == CastHdrMode.auto ? 'HDR 自动' : session.hdrMode.label,
            current: session.hdrMode,
            choices: CastHdrMode.values,
            title: (mode) => mode.label,
            busy: busy,
            onSelected: (mode) => _changeStream(
              () => session.setHdrMode(mode),
              status: '正在切换 HDR 模式',
              error: '无法切换 HDR 模式',
            ),
          ),
      ],
    ),
  );

  Widget _sourceFormat(CastSession session, TextStyle? style) =>
      FutureBuilder<CastVideoFormat?>(
        future: session.videoFormat,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return Text('正在读取源视频信息…', style: style);
          }
          final format = snapshot.data;
          if (!hasCastVideoDetails(format)) {
            return Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  session.isDownloadPreview ? '预览参数暂不可用，请稍后重试' : '暂时无法读取视频参数',
                  style: style,
                ),
                TextButton.icon(
                  onPressed: session.active && !session.switching
                      ? () => setState(session.retryVideoFormat)
                      : null,
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('重新读取'),
                ),
              ],
            );
          }
          const unknown = '暂不可用';
          final width = format?.width;
          final height = format?.height;
          final fps = format?.fps;
          final bitrate = format?.bitrate;
          final resolution = width != null && height != null
              ? '$width × $height'
              : unknown;
          final frameRate = fps == null ? unknown : '${_metric(fps)} fps';
          final rate = switch (bitrate) {
            null => unknown,
            >= 1000000 => '${_metric(bitrate / 1000000)} Mbps',
            _ => '${_metric(bitrate / 1000)} kbps',
          };
          final bitrateLabel = format?.totalBitrate == true ? '总码率' : '码率';
          return Wrap(
            spacing: 12,
            runSpacing: 4,
            children: [
              Text('分辨率 $resolution', style: style),
              Text('帧率 $frameRate', style: style),
              Text('$bitrateLabel $rate', style: style),
            ],
          );
        },
      );

  Widget _castDetails(CastSession session, ThemeData theme, {bool expanded = false}) {
    final transcode = session.streamTranscode;
    final configuredWidth = transcode?.maxVideoWidth;
    final configuredFps = transcode?.videoFrameRate;
    final speed = configuredFps != null && session.active && _playing
        ? session.transcodeSpeed
        : null;
    final streamDescription = switch (session.webMode) {
      WebCastMode.direct => '电视直接读取视频源',
      WebCastMode.original => '电脑转发原始视频',
      null when configuredFps != null => '电脑实时转码',
      null when session.transcodesAudioOnly => '原画转发，音频转 AAC',
      null => '原画转发',
    };
    final diagnostics = widget.diagnostics?.call();
    final tvPosition = _televisionPosition;
    final tvDuration = _televisionDuration;
    final tvClock = tvPosition == null
        ? '电视暂未上报计时'
        : '${_estimatedPosition ? '转码流计时（估算）' : '电视计时'} '
              '${_clock(tvPosition)}'
              '${tvDuration != null && tvDuration > Duration.zero
                  ? ' / ${_clock(tvDuration)}'
                  : ''}';
    final style = theme.textTheme.bodySmall;
    return ExpansionTile(
      key: PageStorageKey('cast-details-$expanded'),
      initiallyExpanded: expanded,
      tilePadding: EdgeInsets.zero,
      childrenPadding: const EdgeInsets.only(bottom: 8),
      expandedCrossAxisAlignment: CrossAxisAlignment.start,
      title: const Text('投屏详情'),
      subtitle: Text(streamDescription, style: style),
      children: [
        Text('源视频', style: theme.textTheme.labelMedium),
        if (widget.isSelected)
          Builder(builder: (_) => _sourceFormat(session, style)),
        const SizedBox(height: 8),
        Text('推送输出', style: theme.textTheme.labelMedium),
        if (session.sourceHdr case final hdr?)
          Text('色彩  ${hdr.label} → ${transcode?.toneMaps == true
              ? 'SDR (BT.709)' : transcode?.outputHdr?.label ?? hdr.label}', style: style),
        Text(
          configuredFps == null
              ? streamDescription
              : '${configuredWidth == null
                    ? '保留源分辨率'
                    : '最高 $configuredWidth × ${CastTranscode.compatibleHeight}，保持比例'}'
                    ' · ${_metric(configuredFps)} fps',
          style: style,
        ),
        if (speed != null && speed.isFinite && speed > 0)
          Tooltip(
            message: 'FFmpeg 每秒生成的视频时长。低于 1× 时视频可能会缓冲。',
            child: Text('转码速度 ${_metric(speed)}×', style: style),
          ),
        const SizedBox(height: 8),
        Text(tvClock, style: style),
        if (diagnostics != null) ...[
          const SizedBox(height: 8),
          Text('设备连接', style: theme.textTheme.labelMedium),
          Text(
            diagnostics.reconnecting
                ? '正在重连 · 连续 ${diagnostics.consecutiveFailures} 次未响应'
                : diagnostics.latencyMs != null
                ? '电视状态查询耗时 ${diagnostics.latencyMs} ms'
                : '等待电视回应',
            style: style,
          ),
        ],
      ],
    );
  }

  String _statusText(CastSession session, String? previewStatus) {
    if (_stopping) return '正在停止投屏…';
    if (!session.active) return '投屏已结束';
    if (_pendingAction case final status?) return status;
    if (session.pendingEpisodeTitle case final title?) return '正在切换到 $title…';
    if (session.restoringSettings) return '已连接 · 正在恢复倍速和音量…';
    if (session.switching) return '正在更新投屏…';
    if (_retryingStatus) return '正在重新查询电视状态…';
    if (previewStatus != null) return previewStatus;
    if (widget.diagnostics?.call().reconnecting == true) return '电视暂未响应，正在重连…';
    if (_missedPolls >= 2) return '电视暂未响应';
    if (_missedPolls == 1) return '电视未响应，正在重试…';
    if (session.reachedEnd) return '播放已结束';
    final mode = session.isDownloadPreview ? '边下边看' : '正在投屏';
    return switch (_transport) {
      'PLAYING' => '$mode · 播放中',
      'PAUSED_PLAYBACK' => '$mode · 已暂停',
      'TRANSITIONING' => '正在缓冲…',
      'STOPPED' => '电视已停止播放',
      'NO_MEDIA_PRESENT' => '电视尚未加载视频',
      _ => '正在确认电视播放状态…',
    };
  }

  Widget _operationFeedback(CastSession session, ThemeData theme) {
    final interrupted = _previewInterrupted;
    final previewStatus = interrupted
        ? '边下边看 · 预览已中断'
        : session.isDownloadPreview && session.previewBuffering
        ? '边下边看 · 等待下载数据…'
        : null;
    final warning = interrupted ? null : session.restoreWarning;
    final error = session.active && !_stopping
        ? _error ?? session.playlistError ?? warning
        : null;
    final colors = theme.colorScheme;
    final showStatus = !_controlsBusy && !_retryingStatus;
    final missingPosition = _missedPositions >= 2 &&
        _missedPolls == 0 &&
        !session.reachedEnd &&
        (_transport == 'PLAYING' || _transport == 'PAUSED_PLAYBACK');
    String? message = error;
    // A stalled download can stop the TV's position reports. Querying the
    // renderer again won't restart the preview stream.
    if (showStatus && message == null && previewStatus == null) {
      if (_missedPolls >= 2) {
        message = '请检查电视与电脑是否连接到同一局域网';
      } else if (missingPosition) {
        message = '电视未返回进度，正在重试';
      }
    }
    final icon = switch (_transport) {
      _ when !session.active => Icons.cast,
      _ when message != null => Icons.warning_amber_rounded,
      _ when !showStatus => Icons.sync,
      _ when interrupted => Icons.cloud_off_outlined,
      _ when previewStatus != null => Icons.downloading_rounded,
      _ when _missedPolls > 0 => Icons.sync,
      'PLAYING' || 'PAUSED_PLAYBACK' => Icons.check_circle_outline,
      'STOPPED' || 'NO_MEDIA_PRESENT' => Icons.stop_circle_outlined,
      _ => Icons.sync,
    };
    final retry =
        _retryAction ??
        (warning == null || session.playlistError != null
            ? null
            : () => unawaited(
                _run(
                  session.retryRestore,
                  status: '正在恢复投屏设置…',
                  error: '恢复设置失败，请重试',
                  // The session serializes speed changes. Only the optional
                  // volume adjustment can still be waiting afterwards.
                  waitBeforeStop: false,
                ),
              ));
    return Semantics(
      liveRegion: true,
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(icon, size: 15, color: message == null ? colors.primary : colors.error),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  _statusText(session, previewStatus),
                  textAlign: TextAlign.center,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          if (message != null)
            Container(
              margin: const EdgeInsets.only(top: 6),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
              decoration: BoxDecoration(
                color: colors.errorContainer,
                borderRadius: BorderRadius.circular(10),
              ),
              child: Text(
                message,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(color: colors.onErrorContainer),
              ),
            ),
          if (!_controlsBusy && error != null && retry != null)
            TextButton(onPressed: retry, child: const Text('重试')),
          if (!_controlsBusy && _error == null && session.playlistError != null)
            TextButton(onPressed: _showPlaylist, child: const Text('打开播放列表'))
          else if (showStatus && error == null && interrupted)
            TextButton.icon(
              onPressed: _retryPreview,
              icon: const Icon(Icons.refresh, size: 16),
              label: const Text('从当前进度重试'),
            )
          else if (!_controlsBusy && error == null && previewStatus == null &&
              (_missedPolls >= 2 || missingPosition))
            TextButton(
              onPressed: _retryingStatus ? null : _retryStatus,
              child: const Text('重试状态'),
            ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final session = widget.session;
    final playlist = session.playlist;
    final previous = playlist?.adjacent(forward: false);
    final next = playlist?.adjacent(forward: true);
    final busy = _controlsBusy;
    final duration = _duration;
    final max = duration?.inMilliseconds.toDouble() ?? 0.0;
    final currentPosition = _seekDrag ?? _position.inMilliseconds.toDouble();
    final approximate = _estimatedPosition && _seekDrag == null ? '≈ ' : '';
    final position = currentPosition.clamp(0.0, max);
    final canStep = _canStep;
    final remote = LayoutBuilder(
      builder: (context, bounds) {
        final compact =
            bounds.maxHeight < 650 || MediaQuery.textScalerOf(context).scale(14) > 17;
        final wide = bounds.maxWidth >= 900;
        final extra = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (playlist != null) ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: busy ? null : _showPlaylist,
                icon: const Icon(Icons.playlist_play),
                label: Text(
                  '播放列表 · ${playlist.currentIndex + 1}/${playlist.items.length}'
                  ' · ${playlist.mode.label}',
                ),
              ),
              Text(
                switch (playlist.nextOnEnd) {
                  null => '列表播完后停止',
                  final next when next == playlist.currentIndex => '播完重播本集',
                  final next => '下一集 · ${playlist.items[next].name}',
                },
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall,
              ),
            ],
            _castDetails(session, theme, expanded: wide),
          ],
        );
        final controls = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: SingleChildScrollView(
                primary: false,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!compact) ...[
                      Icon(Icons.cast_connected, size: 32, color: theme.colorScheme.primary),
                      const SizedBox(height: 8),
                    ],
                    Text(
                      session.device.name,
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: compact ? theme.textTheme.titleMedium : theme.textTheme.titleLarge,
                    ),
                    _operationFeedback(session, theme),
                    Wrap(
                      alignment: WrapAlignment.center,
                      children: [
                        TextButton.icon(
                          onPressed: busy ? null : () => _showCastDevicePicker(context, session),
                          icon: const Icon(Icons.swap_horiz),
                          label: const Text('切换投屏设备'),
                        ),
                        if (widget.onMini != null)
                          TextButton.icon(
                            onPressed: busy ? null : widget.onMini,
                            icon: const Icon(Icons.picture_in_picture_alt_outlined),
                            label: const Text('迷你遥控器'),
                          ),
                      ],
                    ),
                    SizedBox(height: compact ? 4 : 16),
                    Text(
                      session.title,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.titleMedium,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 8),
                    if (session.webMode case final mode? when session.canDirectCast) ...[
                      const SizedBox(height: 16),
                      Center(
                        child: SegmentedButton<WebCastMode>(
                          segments: const [
                            ButtonSegment(value: WebCastMode.original, label: Text('原画')),
                            ButtonSegment(value: WebCastMode.direct, label: Text('直连')),
                          ],
                          selected: {mode},
                          onSelectionChanged: busy
                              ? null
                              : (selected) => _run(
                                  () => session.setWebMode(selected.single),
                                  status: '正在切换投屏方式…',
                                  error: '电视未能切换投屏模式，请重试',
                                ),
                        ),
                      ),
                    ],
                    _progressSlider(position, max, busy),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text('原片进度'),
                        const SizedBox(width: 8),
                        Flexible(
                          child: Text(
                            '$approximate${_clock(Duration(milliseconds: currentPosition.round()))}'
                            ' / ${duration == null ? '—' : _clock(duration)}',
                            textAlign: TextAlign.end,
                          ),
                        ),
                      ],
                    ),
                    SizedBox(height: compact ? 4 : 12),
                    Wrap(
                      alignment: WrapAlignment.center,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 4,
                      runSpacing: 4,
                      children: [
                        IconButton(
                          tooltip: '后退 10 秒（← 后退 5 秒）',
                          onPressed: canStep ? () => _seek(currentPosition - 10000) : null,
                          icon: const Icon(Icons.replay_10),
                        ),
                        if (playlist != null)
                          IconButton(
                            tooltip: '上一集',
                            icon: const Icon(Icons.skip_previous),
                            onPressed: busy || previous == null
                                ? null
                                : () => _run(
                                    () => session.playPlaylistItem(previous),
                                    status: '正在切换到 ${playlist.items[previous].name}…',
                                    error: '无法切换视频，请重试',
                                  ),
                          ),
                        IconButton.filled(
                          tooltip: _playing ? '暂停（空格）' : '播放（空格）',
                          iconSize: 36,
                          onPressed: _canTogglePlayback ? _togglePlayback : null,
                          icon: Icon(_playing ? Icons.pause : Icons.play_arrow),
                        ),
                        if (playlist != null)
                          IconButton(
                            tooltip: '下一集',
                            icon: const Icon(Icons.skip_next),
                            onPressed: busy || next == null
                                ? null
                                : () => _run(
                                    () => session.playPlaylistItem(next),
                                    status: '正在切换到 ${playlist.items[next].name}…',
                                    error: '无法切换视频，请重试',
                                  ),
                          ),
                        IconButton(
                          tooltip: '快进 10 秒（→ 快进 5 秒）',
                          onPressed: canStep ? () => _seek(currentPosition + 10000) : null,
                          icon: const Icon(Icons.forward_10),
                        ),
                      ],
                    ),
                    if (!compact)
                      Text(
                        '空格 播放/暂停 · ← / → 跳转 5 秒',
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodySmall,
                      ),
                    if (session.canSetPlaybackSpeed) _speedControls(session, busy),
                    if (_hasVolume) ...[
                      SizedBox(height: compact ? 0 : 10),
                      Row(
                        children: [
                          const Icon(Icons.volume_up_outlined),
                          Expanded(
                            child: Slider(
                              focusNode: _volumeFocus,
                              max: 100,
                              value: (_volumeDrag ?? _volume?.toDouble() ?? 0).clamp(0, 100),
                              semanticFormatterCallback: (value) => '电视音量 ${value.round()}%',
                              onChanged: busy || _volume == null
                                  ? null
                                  : (value) => setState(() => _volumeDrag = value),
                              onChangeEnd: (value) => _run(() async {
                                try {
                                  await widget.session.setVolume(value.round());
                                  if (mounted && !_stopping && widget.session.active) {
                                    setState(() => _volume = value.round());
                                  }
                                } finally {
                                  if (mounted) setState(() => _volumeDrag = null);
                                }
                              }, status: '正在调整电视音量…', waitBeforeStop: false),
                            ),
                          ),
                          Text(
                            _volume == null ? '设备未报告' : '${(_volumeDrag ?? _volume!).round()}%',
                          ),
                        ],
                      ),
                    ] else
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 6),
                        child: Text(
                          '音量 · 设备未报告',
                          textAlign: TextAlign.center,
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                    if (!wide) extra,
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            FilledButton.tonalIcon(
              onPressed: _stopping || !session.active ? null : _stop,
              icon: const Icon(Icons.stop_circle_outlined),
              label: const Text('停止投屏'),
            ),
          ],
        );
        return Center(
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 12, vertical: compact ? 8 : 18),
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: wide ? 800 : 400),
              child: Card(
                child: Padding(
                  padding: EdgeInsets.all(compact ? 12 : 18),
                  child: wide
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Expanded(child: controls),
                            const SizedBox(width: 28),
                            Expanded(
                              child: SingleChildScrollView(primary: false, child: extra),
                            ),
                          ],
                        )
                      : controls,
                ),
              ),
            ),
          ),
        );
      },
    );
    return Focus(
      focusNode: _keyboardFocus,
      autofocus: widget.isSelected,
      canRequestFocus: widget.isSelected,
      descendantsAreFocusable: widget.isSelected,
      skipTraversal: true,
      child: remote,
    );
  }
}

class _CastPlaylistSheet extends StatefulWidget {
  const _CastPlaylistSheet({required this.session});

  final CastSession session;

  @override
  State<_CastPlaylistSheet> createState() => _CastPlaylistSheetState();
}

class _CastPlaylistSheetState extends State<_CastPlaylistSheet> {
  static const _rowHeight = 52.0;
  late final _scroll = ScrollController(
    initialScrollOffset: widget.session.playlist!.currentIndex * _rowHeight,
  );

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  Future<void> _select(int index) async {
    try {
      await widget.session.playPlaylistItem(index);
    } catch (_) {
      // The session exposes the error inside the open playlist.
    }
  }

  @override
  Widget build(BuildContext context) {
    final session = widget.session;
    final theme = Theme.of(context);
    return FractionallySizedBox(
      heightFactor: .72,
      child: SafeArea(
        top: false,
        child: ListenableBuilder(
          listenable: session,
          builder: (context, _) {
            final playlist = session.playlist!;
            final enabled = session.active && !session.switching;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
                  child: SegmentedButton<VideoPlaylistMode>(
                    showSelectedIcon: false,
                    segments: [
                      for (final mode in VideoPlaylistMode.values)
                        ButtonSegment(value: mode, label: Text(mode.label)),
                    ],
                    selected: {playlist.mode},
                    onSelectionChanged: enabled
                        ? (selected) => session.setPlaylistMode(selected.single)
                        : null,
                  ),
                ),
                if (session.switching || session.playlistError != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                    child: Text(
                      session.switching ? '正在切换…' : session.playlistError!,
                      style: TextStyle(
                        color: session.switching
                            ? theme.colorScheme.onSurfaceVariant
                            : theme.colorScheme.error,
                      ),
                    ),
                  ),
                Expanded(
                  child: ListView.builder(
                    controller: _scroll,
                    itemCount: playlist.items.length,
                    itemExtent: _rowHeight,
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
                    itemBuilder: (context, index) {
                      final selected = index == playlist.currentIndex;
                      final item = playlist.items[index];
                      return ListTile(
                        enabled: enabled,
                        selected: selected,
                        selectedTileColor: theme.colorScheme.primaryContainer,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(12),
                        ),
                        leading: Icon(
                          selected
                              ? Icons.cast_connected
                              : Icons.play_arrow_outlined,
                        ),
                        title: Text(
                          item.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: selected
                            ? null
                            : () => unawaited(_select(index)),
                      );
                    },
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
