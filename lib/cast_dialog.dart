import 'dart:async';

import 'package:flutter/material.dart';

import 'cast_server.dart' show CastTranscodeResolution;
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
  final Future<String?> Function(CastDevice) onDevice;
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
    final error = await widget.onDevice(device);
    if (mounted && error != null) {
      setState(() {
        _connecting = false;
        _status = error;
      });
    }
  }

  @override
  void dispose() {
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
        child: Text(_status, style: Theme.of(context).textTheme.bodySmall),
      ),
      for (final device in _devices)
        ListTile(
          dense: true,
          minTileHeight: 34,
          leading: Icon(
            device == widget.current ? Icons.cast_connected : Icons.cast,
            size: 17,
          ),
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
            TextButton(
              onPressed: _connecting ? null : open,
              child: const Text('投屏遥控'),
            ),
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
  const CastStartDialog({super.key, required this.onDevice});

  final Future<String?> Function(BuildContext, CastDevice) onDevice;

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
            onDevice: (device) async {
              setState(() => _connecting = true);
              String? error;
              try {
                error = await widget.onDevice(context, device);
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
              onDevice: (device) async {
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
  });

  final CastSession session;
  final Future<void> Function() onStop;

  @override
  State<CastRemotePage> createState() => _CastRemotePageState();
}

class _CastRemotePageState extends State<CastRemotePage> {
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
  bool _playing = true;
  bool _polling = false;
  bool _busy = false;
  int _commandRevision = 0;
  String? _error;
  late String _mediaUrl;
  late String _media;

  bool get _hasVolume => widget.session.device.renderingControlUrl != null;
  bool get _controlsBusy =>
      _busy || widget.session.switching || !widget.session.active;

  @override
  void initState() {
    super.initState();
    _device = widget.session.device;
    _mediaUrl = widget.session.mediaUrl;
    _media = widget.session.media;
    widget.session.addListener(_sessionChanged);
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_refresh());
    });
  }

  @override
  void dispose() {
    widget.session.removeListener(_sessionChanged);
    _timer.cancel();
    super.dispose();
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
        _position = Duration.zero;
        _duration = null;
        _playing = true;
        _seekDrag = null;
      }
      _error = null;
    });
    unawaited(_refresh());
  }

  Future<void> _refresh() async {
    if (_polling || _controlsBusy) return;
    _polling = true;
    final current = _mediaUrl;
    final revision = _commandRevision;
    try {
      final session = widget.session;
      final (info, transport) = await (
        session.positionInfo(),
        session.transportState(),
      ).wait;
      if (!mounted ||
          _controlsBusy ||
          current != _mediaUrl ||
          revision != _commandRevision) {
        return;
      }
      setState(() {
        _position = info.position ?? _position;
        _duration = info.duration ?? _duration;
        _televisionPosition = info.televisionPosition;
        _televisionDuration = info.televisionDuration;
        _estimatedPosition = info.estimated;
        _playing =
            transport != 'PAUSED_PLAYBACK' &&
            transport != 'STOPPED' &&
            transport != 'NO_MEDIA_PRESENT';
      });
      if (_hasVolume) {
        final volume = await session.getVolume();
        if (mounted &&
            !_controlsBusy &&
            current == _mediaUrl &&
            revision == _commandRevision &&
            volume != null) {
          setState(() => _volume = volume);
        }
      }
    } catch (_) {
      // The next poll can recover from a transient TV connection failure.
    } finally {
      _polling = false;
    }
  }

  Future<void> _run(
    Future<void> Function() action, {
    String error = '电视未响应，请重试',
  }) async {
    if (_controlsBusy) return;
    _commandRevision++;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } on CastPlaybackSpeedUnsupported {
      if (mounted) setState(() => _error = '这台电视不支持所选投屏倍速');
    } on CastTranscodeFailed catch (failure) {
      if (mounted) setState(() => _error = failure.message.toString());
    } catch (_) {
      if (mounted) setState(() => _error = error);
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        unawaited(_refresh());
      }
    }
  }

  Future<void> _showPlaylist() async {
    final session = widget.session;
    await _run(session.refreshPlaylist);
    if (!mounted || !session.active || session.playlist == null) return;
    final native = await openWindowsDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (_) => FloatingDialogFrame(
        title: const Text('播放列表'),
        constraints: const BoxConstraints.tightFor(width: 560),
        closeTooltip: '关闭播放列表',
        child: _CastPlaylistSheet(session: session, showHeader: false),
      ),
    );
    if (native != null) {
      await native.result;
      return;
    }
    if (!mounted || !session.active || session.playlist == null) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      useSafeArea: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (context) => _CastPlaylistSheet(session: session),
    );
  }

  Future<void> _seek(double milliseconds) => _run(() async {
    final limit = _duration?.inMilliseconds;
    var target = milliseconds.round();
    if (target < 0) target = 0;
    if (limit != null && limit > 0 && target > limit) target = limit;
    Duration? actual;
    try {
      actual = await widget.session.seek(Duration(milliseconds: target));
    } finally {
      if (mounted) {
        setState(() {
          _position = actual ?? _position;
          _seekDrag = null;
        });
      }
    }
  }, error: '无法调整投屏进度，请重试');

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
                  padding: EdgeInsets.symmetric(horizontal: inset, vertical: 14),
                  max: max > 0 ? max : 1,
                  value: position,
                  semanticFormatterCallback: (value) =>
                      '播放进度 ${_clock(Duration(milliseconds: value.round()))}',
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

  Widget _menuLabel(IconData icon, String label) => Padding(
    padding: const EdgeInsets.all(8),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 18),
        const SizedBox(width: 6),
        Text(label),
        const Icon(Icons.arrow_drop_down, size: 20),
      ],
    ),
  );

  Widget _speedControls(CastSession session, bool busy) => Wrap(
    alignment: WrapAlignment.center,
    children: [
      PopupMenuButton<CastPlaybackSpeed>(
        tooltip: '调整投屏倍速',
        enabled: !busy,
        initialValue: session.playbackSpeed,
        onSelected: (speed) => _run(
          () => session.setPlaybackSpeed(speed),
          error: '无法调整投屏倍速，请重试',
        ),
        itemBuilder: (_) => [
          for (final speed in CastPlaybackSpeed.values)
            CheckedPopupMenuItem(
              value: speed,
              checked: speed == session.playbackSpeed,
              child: Text(speed.label),
            ),
        ],
        child: _menuLabel(
          Icons.speed,
          '倍速 ${session.playbackSpeed.label}'
          '${session.transcodesAudioOnly
              ? ' · 音频转 AAC'
              : session.transcodesVideo
              ? ' · 实时转码'
              : ''}',
        ),
      ),
      PopupMenuButton<CastTranscodeResolution>(
        tooltip: '调整转码分辨率',
        enabled: !busy,
        initialValue: session.transcodeResolution,
        onSelected: (resolution) => _run(
          () => session.setTranscodeResolution(resolution),
          error: '无法切换转码分辨率，请重试',
        ),
        itemBuilder: (_) => [
          for (final resolution in CastTranscodeResolution.values)
            CheckedPopupMenuItem(
              value: resolution,
              checked: resolution == session.transcodeResolution,
              child: Text(switch (resolution) {
                CastTranscodeResolution.compatible => '兼容模式（最高 720p）',
                CastTranscodeResolution.source => '原分辨率',
              }),
            ),
        ],
        child: _menuLabel(
          Icons.high_quality_outlined,
          switch (session.transcodeResolution) {
            CastTranscodeResolution.compatible => '兼容 720p',
            CastTranscodeResolution.source => '原分辨率',
          },
        ),
      ),
    ],
  );

  Widget _videoFormat(CastSession session, TextStyle? style) =>
      FutureBuilder<CastVideoFormat?>(
        future: session.videoFormat,
        builder: (context, snapshot) {
          if (snapshot.connectionState != ConnectionState.done) {
            return Text('正在读取投屏信息…', textAlign: TextAlign.center, style: style);
          }
          final format = snapshot.data;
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
            alignment: WrapAlignment.center,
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
    final sourceLabel = session.usesSoftwareSpeed
        ? (_estimatedPosition && _seekDrag == null ? '原片进度（估算） ' : '原片进度 ')
        : '';
    final position = currentPosition.clamp(0.0, max);
    final canStep = !busy && (max > 0 || session.canSetPlaybackSpeed);
    final televisionPosition = _televisionPosition;
    final televisionDuration = _televisionDuration;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 360),
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Icon(
                    Icons.cast_connected,
                    size: 36,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(height: 12),
                  Text(
                    session.device.name,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleLarge,
                  ),
                  Text(
                    !session.active
                        ? '投屏已结束'
                        : session.switching
                        ? '正在切换…'
                        : _playing
                        ? '正在投屏 · 播放中'
                        : '正在投屏 · 已暂停',
                    textAlign: TextAlign.center,
                  ),
                  Center(
                    child: TextButton.icon(
                      onPressed: busy
                          ? null
                          : () => _showCastDevicePicker(context, session),
                      icon: const Icon(Icons.swap_horiz),
                      label: const Text('切换投屏设备'),
                    ),
                  ),
                  const SizedBox(height: 20),
                  Text(
                    session.title,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleMedium,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 8),
                  _videoFormat(session, theme.textTheme.bodySmall),
                  if (session.webMode case final mode?) ...[
                    if (session.canDirectCast) ...[
                      const SizedBox(height: 16),
                      Center(
                        child: SegmentedButton<WebCastMode>(
                          segments: const [
                            ButtonSegment(
                              value: WebCastMode.original,
                              label: Text('原画'),
                            ),
                            ButtonSegment(
                              value: WebCastMode.direct,
                              label: Text('直连'),
                            ),
                          ],
                          selected: {mode},
                          onSelectionChanged: busy
                              ? null
                              : (selected) => _run(
                                  () => session.setWebMode(selected.single),
                                  error: '电视未能切换投屏模式，请重试',
                                ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    Text(
                      switch (mode) {
                        WebCastMode.direct => '电视直接读取视频源',
                        WebCastMode.original => session.canDirectCast
                            ? 'Windows 转发原始视频'
                            : '当前视频需由 Windows 提供播放地址',
                      },
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall,
                    ),
                  ],
                  _progressSlider(position, max, busy),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        '$sourceLabel'
                        '${_clock(Duration(milliseconds: currentPosition.round()))}',
                      ),
                      Text(duration == null ? '—' : _clock(duration)),
                    ],
                  ),
                  if (session.usesSoftwareSpeed)
                    Text(
                      televisionPosition == null
                          ? '电视计时未上报'
                          : '电视计时${_estimatedPosition ? '（估算）' : ''} '
                                '${_clock(televisionPosition)}'
                                '${televisionDuration != null && televisionDuration > Duration.zero
                                    ? ' / ${_clock(televisionDuration)}'
                                    : ''}',
                      style: theme.textTheme.bodySmall,
                    ),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      IconButton(
                        tooltip: '后退 10 秒',
                        onPressed: canStep
                            ? () => _seek(currentPosition - 10000)
                            : null,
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
                                  error: '无法切换视频，请重试',
                                ),
                        ),
                      IconButton.filled(
                        tooltip: _playing ? '暂停' : '继续播放',
                        iconSize: 36,
                        onPressed: busy
                            ? null
                            : () => _run(() async {
                                final playing = !_playing;
                                if (playing) {
                                  await widget.session.resume();
                                } else {
                                  await widget.session.pause();
                                }
                                if (mounted) setState(() => _playing = playing);
                              }),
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
                                  error: '无法切换视频，请重试',
                                ),
                        ),
                      IconButton(
                        tooltip: '快进 10 秒',
                        onPressed: canStep
                            ? () => _seek(currentPosition + 10000)
                            : null,
                        icon: const Icon(Icons.forward_10),
                      ),
                    ],
                  ),
                  if (session.canSetPlaybackSpeed)
                    _speedControls(session, busy),
                  if (playlist != null) ...[
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: busy ? null : _showPlaylist,
                      icon: const Icon(Icons.playlist_play),
                      label: Text(
                        '播放列表 · ${playlist.currentIndex + 1}/${playlist.items.length}',
                      ),
                    ),
                  ],
                  if (_hasVolume) ...[
                    const SizedBox(height: 16),
                    Row(
                      children: [
                        const Icon(Icons.volume_up_outlined),
                        Expanded(
                          child: Slider(
                            max: 100,
                            value: (_volumeDrag ?? _volume?.toDouble() ?? 0)
                                .clamp(0, 100),
                            semanticFormatterCallback: (value) =>
                                '电视音量 ${value.round()}%',
                            onChanged: busy || _volume == null
                                ? null
                                : (value) =>
                                      setState(() => _volumeDrag = value),
                            onChangeEnd: (value) => _run(() async {
                              try {
                                await widget.session.setVolume(value.round());
                                if (mounted) {
                                  setState(() => _volume = value.round());
                                }
                              } finally {
                                if (mounted) setState(() => _volumeDrag = null);
                              }
                            }),
                          ),
                        ),
                        Text(
                          _volume == null
                              ? '–'
                              : '${(_volumeDrag ?? _volume!).round()}%',
                        ),
                      ],
                    ),
                  ],
                  if ((_error ?? session.playlistError) case final error?)
                    Text(
                      error,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  const SizedBox(height: 16),
                  FilledButton.tonalIcon(
                    onPressed: busy ? null : () => _run(widget.onStop),
                    icon: const Icon(Icons.stop_circle_outlined),
                    label: const Text('停止投屏'),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _CastPlaylistSheet extends StatefulWidget {
  const _CastPlaylistSheet({required this.session, this.showHeader = true});

  final CastSession session;
  final bool showHeader;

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
                if (widget.showHeader)
                  Padding(
                    padding: const EdgeInsets.only(left: 20, right: 12),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text('播放列表', style: theme.textTheme.titleLarge),
                        ),
                        IconButton(
                          tooltip: '关闭播放列表',
                          onPressed: () => Navigator.pop(context),
                          icon: const Icon(Icons.close),
                        ),
                      ],
                    ),
                  ),
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    16,
                    widget.showHeader ? 0 : 12,
                    16,
                    8,
                  ),
                  child: SegmentedButton<VideoPlaylistMode>(
                    showSelectedIcon: false,
                    segments: const [
                      ButtonSegment(
                        value: VideoPlaylistMode.sequential,
                        label: Text('顺序播放'),
                      ),
                      ButtonSegment(
                        value: VideoPlaylistMode.repeat,
                        label: Text('循环播放'),
                      ),
                      ButtonSegment(
                        value: VideoPlaylistMode.shuffle,
                        label: Text('随机播放'),
                      ),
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
