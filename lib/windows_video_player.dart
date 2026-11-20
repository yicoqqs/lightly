import 'dart:async';
import 'dart:convert';
import 'dart:ffi' hide Size;
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/material.dart';

typedef _OpenNative = Int32 Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _OpenDart = int Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _ResumeNative =
    Int32 Function(
      Pointer<Utf8>,
      Pointer<Utf8>,
      Int64,
      Int64,
      Int64,
      Pointer<Utf8>,
    );
typedef _ResumeDart =
    int Function(Pointer<Utf8>, Pointer<Utf8>, int, int, int, Pointer<Utf8>);

typedef VideoTrackPreference = ({
  int? audio,
  int? subtitle,
  String? externalSubtitle,
});
typedef _PositionNative = Int64 Function(Int32);
typedef _PositionDart = int Function(int);

typedef _BoundsNative =
    Void Function(Int32, Int32, Int32, Int32, Int32, Int32, Int32);
typedef _BoundsDart = void Function(int, int, int, int, int, int, int);
typedef _CloseNative = Void Function(Int32);
typedef _CloseDart = void Function(int);
typedef _KeyNative = Void Function(Int32, Int32);
typedef _KeyDart = void Function(int, int);
typedef _ReadSpeedNative = Int32 Function(Int32);
typedef _ReadSpeedDart = int Function(int);

typedef _TracksNative = Int32 Function(Int32, Pointer<Uint8>, Int32);
typedef _TracksDart = int Function(int, Pointer<Uint8>, int);
typedef _SelectTrackNative = Void Function(Int32, Int32, Int64);
typedef _SelectTrackDart = void Function(int, int, int);
typedef _AddSubtitleNative = Void Function(Int32, Pointer<Utf8>);
typedef _AddSubtitleDart = void Function(int, Pointer<Utf8>);
typedef _SeekNative = Void Function(Int32, Int64);
typedef _SeekDart = void Function(int, int);

class WindowsVideoPlayer {
  static DynamicLibrary? _library;

  static DynamicLibrary? _load() {
    if (_library != null) return _library;

    final appDirectory = File(Platform.resolvedExecutable).parent.path;
    final libraryPath =
        '$appDirectory${Platform.pathSeparator}clear_video_player.dll';
    final mpvPath = '$appDirectory${Platform.pathSeparator}libmpv-2.dll';
    if (!File(libraryPath).existsSync() || !File(mpvPath).existsSync()) {
      return null;
    }
    return _library = DynamicLibrary.open(libraryPath);
  }

  static int _call(_OpenDart open, String media, String title) =>
      using((arena) {
        return open(
          media.toNativeUtf8(allocator: arena),
          title.toNativeUtf8(allocator: arena),
        );
      });

  static WindowsVideoTab? openTab(
    String media,
    String title, {
    required int resumeMs,
    required VideoTrackPreference? savedTracks,
    required ValueChanged<int> onProgress,
    required ValueChanged<VideoTrackPreference> onTracks,
  }) {
    final library = _load();
    if (library == null) return null;
    final open = library.lookupFunction<_ResumeNative, _ResumeDart>(
      'clear_video_open_saved_tab',
    );
    final position = library.lookupFunction<_PositionNative, _PositionDart>(
      'clear_video_tab_position',
    );
    final bounds = library.lookupFunction<_BoundsNative, _BoundsDart>(
      'clear_video_tab_geometry_for_mode',
    );
    final close = library.lookupFunction<_CloseNative, _CloseDart>(
      'clear_video_close_tab',
    );
    final key = library.lookupFunction<_KeyNative, _KeyDart>(
      'clear_video_tab_key',
    );
    final speed = library.lookupFunction<_ReadSpeedNative, _ReadSpeedDart>(
      'clear_video_tab_speed',
    );
    final setSpeed = library.lookupFunction<_KeyNative, _KeyDart>(
      'clear_video_set_tab_speed',
    );
    final id = using(
      (arena) => open(
        media.toNativeUtf8(allocator: arena),
        title.toNativeUtf8(allocator: arena),
        resumeMs,
        savedTracks?.audio ?? -1,
        savedTracks?.subtitle ?? -1,
        savedTracks?.externalSubtitle?.toNativeUtf8(allocator: arena) ??
            nullptr,
      ),
    );
    if (id <= 0) _throwError(-id);
    return WindowsVideoTab._(
      id,
      title,
      bounds,
      close,
      key,
      speed,
      setSpeed,
      position,
      onProgress,
      onTracks,
      library.lookupFunction<_TracksNative, _TracksDart>(
        'clear_video_tab_tracks',
      ),
      library.lookupFunction<_SelectTrackNative, _SelectTrackDart>(
        'clear_video_select_track',
      ),
      library.lookupFunction<_AddSubtitleNative, _AddSubtitleDart>(
        'clear_video_add_subtitle',
      ),
      library.lookupFunction<_TracksNative, _TracksDart>(
        'clear_video_tab_timeline',
      ),
      library.lookupFunction<_SeekNative, _SeekDart>('clear_video_seek_tab'),
      library.lookupFunction<_KeyNative, _KeyDart>('clear_video_tab_volume'),
      library.lookupFunction<_ReadSpeedNative, _ReadSpeedDart>(
        'clear_video_tab_fullscreen',
      ),
    );
  }

  static bool open(String media, String title) {
    final library = _load();
    if (library == null) return false;
    final result = _call(
      library.lookupFunction<_OpenNative, _OpenDart>('clear_video_open'),
      media,
      title,
    );
    if (result != 0) _throwError(result);
    return true;
  }

  static Never _throwError(int result) {
    switch (result) {
      case 2:
        throw StateError('无法加载 libmpv-2.dll，请检查程序目录');
      case 3:
        throw StateError('libmpv 版本与内置播放器不兼容');
      default:
        throw StateError('无法打开内置播放器');
    }
  }
}

class WindowsVideoTab {
  WindowsVideoTab._(
    this._id,
    this.title,
    this._bounds,
    this._close,
    this._key,
    this._readSpeed,
    this._setSpeed,
    this._readPosition,
    this._onProgress,
    this._onTracks,
    this._readTracks,
    this._selectTrack,
    this._addSubtitle,
    this._readTimeline,
    this._seek,
    this._setVolume,
    this._fullscreenFlags,
  ) {
    _progressTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => saveProgress(),
    );
  }

  static const speedLabels = ['0.75×', '1×', '1.25×', '1.5×', '2×'];

  final int _id;
  final String title;
  final _BoundsDart _bounds;
  final _CloseDart _close;
  final _KeyDart _key;
  final _ReadSpeedDart _readSpeed;
  final _KeyDart _setSpeed;
  final _PositionDart _readPosition;
  final ValueChanged<int> _onProgress;
  final ValueChanged<VideoTrackPreference> _onTracks;
  final _TracksDart _readTracks;
  final _SelectTrackDart _selectTrack;
  final _AddSubtitleDart _addSubtitle;
  final _TracksDart _readTimeline;
  final _SeekDart _seek;
  final _KeyDart _setVolume;
  final _ReadSpeedDart _fullscreenFlags;
  late final Timer _progressTimer;
  int _lastSavedPosition = -1;
  VideoTrackPreference? _lastSavedTracks;
  Rect _lastBounds = Rect.zero;
  int _lastClipBottom = 0;
  bool? _lastFullscreenMode;
  bool _disposed = false;

  void place(Rect bounds, {int clipBottom = 0, bool? fullscreen}) {
    if (_disposed ||
        (bounds == _lastBounds &&
            clipBottom == _lastClipBottom &&
            fullscreen == _lastFullscreenMode)) {
      return;
    }
    _lastBounds = bounds;
    _lastClipBottom = clipBottom;
    _lastFullscreenMode = fullscreen;
    _bounds(
      _id,
      bounds.left.round(),
      bounds.top.round(),
      bounds.width.round(),
      bounds.height.round(),
      clipBottom,
      fullscreen == null ? -1 : (fullscreen ? 1 : 0),
    );
  }

  void hide() => place(Rect.zero);

  int get fullscreenFlags => _disposed ? 0 : _fullscreenFlags(_id);

  void exitFullscreen() {
    if (!_disposed) _key(_id, 0x1b);
  }

  void toggleFullscreen() {
    if (!_disposed) _key(_id, 0x7a);
  }

  int get speedIndex => _disposed ? 1 : _readSpeed(_id);

  void selectSpeed(int index) {
    if (!_disposed) _setSpeed(_id, index);
  }

  String? trackSnapshot() => _readSnapshot(_readTracks);

  String? timelineSnapshot() => _readSnapshot(_readTimeline);

  void seekTo(double seconds) {
    if (!_disposed) _seek(_id, (seconds * 1000).round());
  }

  String? _readSnapshot(_TracksDart read) {
    if (_disposed) return null;
    var capacity = read(_id, nullptr, 0);
    while (capacity > 0) {
      final result = using((arena) {
        final buffer = arena<Uint8>(capacity);
        final length = read(_id, buffer, capacity);
        return (
          length: length,
          json: length > 0 && length <= capacity
              ? utf8.decode(
                  buffer.asTypedList(length - 1),
                  allowMalformed: true,
                )
              : null,
        );
      });
      if (result.length <= capacity) return result.json;
      capacity = result.length;
    }
    return null;
  }

  void selectTrack({required bool subtitle, required int id}) {
    if (!_disposed) _selectTrack(_id, subtitle ? 1 : 0, id);
  }

  void addSubtitle(String path) {
    if (!_disposed) {
      using((arena) => _addSubtitle(_id, path.toNativeUtf8(allocator: arena)));
    }
  }

  void setVolume(int level) {
    if (!_disposed) _setVolume(_id, level.clamp(0, 100));
  }

  void toggleMute() {
    if (!_disposed) _setVolume(_id, -1);
  }

  void togglePause() {
    if (!_disposed) _key(_id, 0x20);
  }

  void skip({required bool forward}) {
    if (!_disposed) _key(_id, forward ? 0x27 : 0x25);
  }

  void saveProgress() {
    if (_disposed) return;
    final position = _readPosition(_id);
    if (position >= 0 && position != _lastSavedPosition) {
      _lastSavedPosition = position;
      _onProgress(position);
    }
    final snapshot =
        jsonDecode(trackSnapshot() ?? 'null') as Map<String, dynamic>?;
    if (snapshot == null) return;
    int? audio;
    int? subtitle = 0;
    String? externalSubtitle;
    for (final track
        in (snapshot['tracks'] as List).cast<Map<String, dynamic>>()) {
      if (track['selected'] != true) continue;
      if (track['type'] == 'audio') {
        audio = track['id'] as int;
      } else if (track['type'] == 'sub') {
        externalSubtitle = track['externalPath'] as String?;
        subtitle = externalSubtitle == null ? track['id'] as int : null;
      }
    }
    final preference = (
      audio: audio,
      subtitle: subtitle,
      externalSubtitle: externalSubtitle,
    );
    if (preference != _lastSavedTracks) {
      _lastSavedTracks = preference;
      _onTracks(preference);
    }
  }

  void dispose() {
    if (_disposed) return;
    _progressTimer.cancel();
    saveProgress();
    _disposed = true;
    _close(_id);
  }
}

class WindowsVideoSurface extends StatefulWidget {
  const WindowsVideoSurface({
    super.key,
    required this.tab,
    required this.visible,
    this.overlay,
    this.fullscreen = false,
  });

  final WindowsVideoTab tab;
  final bool visible;
  final Widget? overlay;
  final bool fullscreen;

  @override
  State<WindowsVideoSurface> createState() => _WindowsVideoSurfaceState();
}

class _WindowsVideoSurfaceState extends State<WindowsVideoSurface> {
  final _overlayKey = GlobalKey();
  bool _geometryScheduled = false;

  void _reportGeometry() {
    if (_geometryScheduled) return;
    _geometryScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _geometryScheduled = false;
      if (!mounted) return;
      if (!widget.visible) {
        widget.tab.hide();
        return;
      }
      final surface = context.findRenderObject();
      if (surface is! RenderBox || !surface.hasSize) return;
      final scale = MediaQuery.devicePixelRatioOf(context);
      final origin = surface.localToGlobal(Offset.zero);
      final overlay = _overlayKey.currentContext?.findRenderObject();
      final clip = overlay is RenderBox && overlay.hasSize
          ? (overlay.size.height * scale).ceil()
          : 0;
      widget.tab.place(
        Rect.fromLTWH(
          origin.dx * scale,
          origin.dy * scale,
          surface.size.width * scale,
          surface.size.height * scale,
        ),
        clipBottom: clip,
        fullscreen: widget.fullscreen,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        _reportGeometry();
        return Stack(
          fit: StackFit.expand,
          children: [
            const ColoredBox(color: Color(0xff000000)),
            if (widget.overlay case final overlay?)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: NotificationListener<SizeChangedLayoutNotification>(
                  onNotification: (_) {
                    _reportGeometry();
                    return false;
                  },
                  child: SizeChangedLayoutNotifier(
                    key: _overlayKey,
                    child: overlay,
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}

class WindowsVideoTrackPanel extends StatefulWidget {
  const WindowsVideoTrackPanel({
    super.key,
    required this.tab,
    required this.subtitles,
  });

  final WindowsVideoTab tab;
  final bool subtitles;

  @override
  State<WindowsVideoTrackPanel> createState() => _WindowsVideoTrackPanelState();
}

class _WindowsVideoTrackPanelState extends State<WindowsVideoTrackPanel> {
  late final Timer _refresh;
  String? _snapshot;
  bool _choosing = false;

  @override
  void initState() {
    super.initState();
    _snapshot = widget.tab.trackSnapshot();
    _refresh = Timer.periodic(const Duration(milliseconds: 500), (_) {
      final next = widget.tab.trackSnapshot();
      if (next != _snapshot) setState(() => _snapshot = next);
    });
  }

  @override
  void dispose() {
    _refresh.cancel();
    super.dispose();
  }

  Future<void> _chooseSubtitle() async {
    setState(() => _choosing = true);
    try {
      const script = r"""
Add-Type -AssemblyName System.Windows.Forms
$dialog = New-Object System.Windows.Forms.OpenFileDialog
$dialog.Filter = 'Subtitles (*.srt;*.ass;*.ssa;*.vtt)|*.srt;*.ass;*.ssa;*.vtt'
if ($dialog.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
  [Console]::Out.Write([Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($dialog.FileName)))
}
""";
      final result = await Process.run('powershell.exe', [
        '-NoProfile',
        '-STA',
        '-Command',
        script,
      ]);
      if (result.exitCode != 0) throw StateError('无法打开字幕文件选择器');
      final encoded = (result.stdout as String).trim();
      if (mounted && encoded.isNotEmpty) {
        widget.tab.addSubtitle(utf8.decode(base64Decode(encoded)));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('无法打开字幕文件')));
      }
    } finally {
      if (mounted) setState(() => _choosing = false);
    }
  }

  String _label(Map<String, dynamic> track) {
    final title = track['title'] as String;
    final language = track['language'] as String;
    final name = title.isNotEmpty
        ? title
        : '${widget.subtitles ? '字幕' : '音轨'} ${track['id']}';
    return language.isEmpty ? name : '$name · $language';
  }

  @override
  Widget build(BuildContext context) {
    final data = jsonDecode(_snapshot ?? 'null') as Map<String, dynamic>?;
    if (data == null) {
      return const Padding(
        padding: EdgeInsets.fromLTRB(12, 0, 12, 8),
        child: Text('正在读取媒体轨道…', textAlign: TextAlign.right),
      );
    }
    final tracks = (data['tracks'] as List<dynamic>)
        .cast<Map<String, dynamic>>()
        .where((track) => track['type'] == (widget.subtitles ? 'sub' : 'audio'))
        .toList();
    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 144),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        child: Wrap(
          alignment: WrapAlignment.end,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 8,
          runSpacing: 4,
          children: [
            if (widget.subtitles)
              ChoiceChip(
                label: const Text('关闭字幕'),
                selected: !tracks.any((track) => track['selected'] == true),
                onSelected: (_) =>
                    widget.tab.selectTrack(subtitle: true, id: 0),
              ),
            for (final track in tracks)
              ChoiceChip(
                label: Text(_label(track), overflow: TextOverflow.ellipsis),
                selected: track['selected'] == true,
                onSelected: (_) => widget.tab.selectTrack(
                  subtitle: widget.subtitles,
                  id: track['id'] as int,
                ),
              ),
            if (widget.subtitles)
              TextButton.icon(
                onPressed: _choosing ? null : _chooseSubtitle,
                icon: const Icon(Icons.file_open_outlined),
                label: const Text('加载字幕文件'),
              ),
            if (widget.subtitles && data['subtitleError'] == true)
              const Text('无法加载所选字幕'),
            if (!widget.subtitles && tracks.isEmpty) const Text('暂无可选音轨'),
          ],
        ),
      ),
    );
  }
}

class WindowsVideoTimeline extends StatefulWidget {
  const WindowsVideoTimeline({
    super.key,
    required this.tab,
    required this.onRetry,
    required this.canStartOver,
    required this.actions,
  });

  final WindowsVideoTab tab;
  final Future<void> Function(bool startOver)? onRetry;
  final bool canStartOver;
  final Widget actions;

  @override
  State<WindowsVideoTimeline> createState() => _WindowsVideoTimelineState();
}

class _WindowsVideoTimelineState extends State<WindowsVideoTimeline> {
  late final Timer _timer;
  String? _snapshot;
  double? _dragPosition;
  double? _hoverFraction;
  double? _volumeDrag;
  bool _retrying = false;

  @override
  void initState() {
    super.initState();
    _snapshot = widget.tab.timelineSnapshot();
    _timer = Timer.periodic(const Duration(milliseconds: 300), (_) {
      final next = widget.tab.timelineSnapshot();
      if (_snapshot != next) setState(() => _snapshot = next);
    });
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  Future<void> _retry(bool startOver) async {
    final retry = widget.onRetry;
    if (retry == null || _retrying) return;
    setState(() => _retrying = true);
    try {
      await retry(startOver);
    } finally {
      if (mounted) setState(() => _retrying = false);
    }
  }

  Widget _playbackMessage(Map<String, dynamic>? data) {
    final phase = data?['phase'];
    final message = switch (phase) {
      'error' =>
        data?['download'] == true
            ? '播放失败。可重试，或等下载完成后再播放。'
            : '播放失败。请确认视频文件可用后重试。',
      'opening-data' => '正在等待读取视频数据…',
      'unseekable' => '视频已打开，暂时无法拖动进度。',
      _ => '正在打开视频…',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Wrap(
        spacing: 12,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text(message),
          if (phase == 'error' && widget.onRetry != null) ...[
            TextButton(
              onPressed: _retrying ? null : () => _retry(false),
              child: Text(_retrying ? '等待重试…' : '重试播放'),
            ),
            if (widget.canStartOver)
              TextButton(
                onPressed: _retrying ? null : () => _retry(true),
                child: const Text('从头播放'),
              ),
          ],
        ],
      ),
    );
  }

  String _time(double position) {
    final seconds = position.toInt();
    final minutes = (seconds ~/ 60).toString().padLeft(2, '0');
    final remainder = (seconds % 60).toString().padLeft(2, '0');
    return '$minutes:$remainder';
  }

  @override
  Widget build(BuildContext context) {
    final data = jsonDecode(_snapshot ?? 'null') as Map<String, dynamic>?;
    if (data == null || data['duration'] == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _playbackMessage(data),
          Align(alignment: Alignment.centerRight, child: widget.actions),
        ],
      );
    }
    final duration = (data['duration'] as num).toDouble();
    final position = (_dragPosition ?? (data['position'] as num).toDouble())
        .clamp(0.0, duration);
    final colors = Theme.of(context).colorScheme;
    final ranges = (data['ranges'] as List<dynamic>).cast<List<dynamic>>();
    final paused = data['paused'] == true;
    final muted = data['muted'] == true;
    final volume = _volumeDrag ?? (data['volume'] as num? ?? 100).toDouble();
    final status = switch (data['phase']) {
      'fetching' => '正在获取视频数据…',
      'buffering' => '缓冲中…',
      'seeking' => '正在跳转…',
      _ => '',
    };
    final hoverTime = _hoverFraction;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 4, 14, 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              const inset = 12.0;
              final trackWidth = (constraints.maxWidth - 2 * inset).clamp(
                1.0,
                double.infinity,
              );
              return MouseRegion(
                onHover: (event) => setState(() {
                  _hoverFraction =
                      ((event.localPosition.dx - inset) / trackWidth).clamp(
                        0.0,
                        1.0,
                      );
                }),
                onExit: (_) => setState(() => _hoverFraction = null),
                child: SizedBox(
                  height: 38,
                  child: Stack(
                    children: [
                      if (hoverTime != null)
                        Positioned(
                          left: (inset + hoverTime * trackWidth - 28).clamp(
                            0.0,
                            (constraints.maxWidth - 56).clamp(
                              0.0,
                              double.infinity,
                            ),
                          ),
                          top: 0,
                          width: 56,
                          child: Text(
                            _time(hoverTime * duration),
                            textAlign: TextAlign.center,
                            style: Theme.of(context).textTheme.labelSmall,
                          ),
                        ),
                      Positioned(
                        left: inset,
                        right: inset,
                        bottom: 10,
                        height: 5,
                        child: CustomPaint(
                          painter: _BufferedTimelinePainter(
                            ranges,
                            duration,
                            colors.outlineVariant,
                            colors.onSurfaceVariant,
                            colors.primary,
                            position,
                          ),
                        ),
                      ),
                      Positioned.fill(
                        top: 12,
                        child: SliderTheme(
                          data: SliderTheme.of(
                            context,
                          ).copyWith(trackHeight: 0),
                          child: Slider(
                            padding: const EdgeInsets.symmetric(
                              horizontal: inset,
                            ),
                            max: duration,
                            value: position,
                            semanticFormatterCallback: _time,
                            onChanged: (target) =>
                                setState(() => _dragPosition = target),
                            onChangeEnd: (target) {
                              widget.tab.seekTo(target);
                              setState(() {
                                _dragPosition = null;
                                _snapshot = jsonEncode({
                                  ...data,
                                  'position': target,
                                  'phase': 'seeking',
                                });
                              });
                            },
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
          Wrap(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            runSpacing: 2,
            children: [
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  IconButton(
                    tooltip: paused ? '播放' : '暂停',
                    onPressed: widget.tab.togglePause,
                    icon: Icon(
                      paused ? Icons.play_arrow_rounded : Icons.pause_rounded,
                    ),
                  ),
                  Text('${_time(position)} / ${_time(duration)}'),
                  if (status.isNotEmpty) ...[
                    const SizedBox(width: 12),
                    Text(
                      status,
                      style: TextStyle(color: colors.onSurfaceVariant),
                    ),
                  ],
                ],
              ),
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  IconButton(
                    tooltip: muted ? '取消静音' : '静音',
                    onPressed: widget.tab.toggleMute,
                    icon: Icon(
                      muted
                          ? Icons.volume_off_outlined
                          : Icons.volume_up_outlined,
                    ),
                  ),
                  SizedBox(
                    width: 78,
                    child: Slider(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      max: 100,
                      value: volume,
                      label: '${volume.round()}%',
                      semanticFormatterCallback: (value) => '${value.round()}%',
                      onChanged: (value) {
                        setState(() => _volumeDrag = value);
                        widget.tab.setVolume(value.round());
                      },
                      onChangeEnd: (_) => setState(() => _volumeDrag = null),
                    ),
                  ),
                  widget.actions,
                ],
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _BufferedTimelinePainter extends CustomPainter {
  const _BufferedTimelinePainter(
    this.ranges,
    this.duration,
    this.background,
    this.buffered,
    this.played,
    this.position,
  );

  final List<List<dynamic>> ranges;
  final double duration;
  final Color background;
  final Color buffered;
  final Color played;
  final double position;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = background;
    canvas.drawRect(Offset.zero & size, paint);
    paint.color = buffered;
    for (final range in ranges) {
      final start = ((range[0] as num) / duration).clamp(0.0, 1.0);
      final end = ((range[1] as num) / duration).clamp(0.0, 1.0);
      canvas.drawRect(
        Rect.fromLTRB(start * size.width, 0, end * size.width, size.height),
        paint,
      );
    }
    paint.color = played;
    canvas.drawRect(
      Rect.fromLTWH(
        0,
        0,
        (position / duration).clamp(0.0, 1.0) * size.width,
        size.height,
      ),
      paint,
    );
  }

  @override
  bool shouldRepaint(_BufferedTimelinePainter oldDelegate) =>
      oldDelegate.ranges != ranges ||
      oldDelegate.duration != duration ||
      oldDelegate.background != background ||
      oldDelegate.buffered != buffered ||
      oldDelegate.played != played ||
      oldDelegate.position != position;
}
