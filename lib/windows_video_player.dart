import 'dart:async';
import 'dart:convert';
import 'dart:ffi' hide Size;
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:flutter/services.dart';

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
typedef VideoPlaybackHistory = ({
  int Function() resumePosition,
  VideoTrackPreference? Function() savedTracks,
  ValueChanged<int> onProgress,
  ValueChanged<VideoTrackPreference> onTracks,
});
typedef VideoPlaybackInfo = ({
  int width,
  int height,
  double bitrate,
  double fps,
  VideoPlaybackOutput output,
});
typedef VideoPlaybackOutput = ({int width, int height, double? fps});

abstract interface class DesktopVideoTab {
  String get media;
  String get title;
  int get fullscreenFlags;
  int get speedIndex;
  Duration? get currentPosition;
  Map<String, dynamic>? get timelineData;
  VideoPlaybackInfo get videoInfo;
  bool get isPlaying;
  set reportPlaybackProgress(bool enabled);

  void place(Rect bounds, {int clipBottom = 0, Rect popup = Rect.zero, bool? fullscreen});
  void hide();
  void exitFullscreen();
  void toggleFullscreen();
  void selectSpeed(int index);
  String? trackSnapshot();
  String? timelineSnapshot();
  void setPaused(bool paused);
  void seekTo(double seconds);
  void selectTrack({required bool subtitle, required int id});
  void addSubtitle(String path);
  void setVolume(int level);
  void toggleMute();
  void adjustVolume({required bool louder});
  void togglePause();
  void skip({required bool forward});
  void saveProgress();
  void dispose();
}
typedef _PositionNative = Int64 Function(Int32);
typedef _PositionDart = int Function(int);

typedef _BoundsNative =
    Void Function(Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32, Int32);
typedef _BoundsDart = void Function(int, int, int, int, int, int, int, int, int, int, int);
typedef _CloseNative = Void Function(Int32);
typedef _CloseDart = void Function(int);
typedef _KeyNative = Void Function(Int32, Int32);
typedef _KeyDart = void Function(int, int);
typedef _ReadSpeedNative = Int32 Function(Int32);
typedef _ReadSpeedDart = int Function(int);
typedef _MoveTabReply = Void Function(Int32);
typedef _MoveTabNative =
    Int32 Function(Int32, IntPtr, Pointer<NativeFunction<_MoveTabReply>>);
typedef _MoveTabDart =
    int Function(int, int, Pointer<NativeFunction<_MoveTabReply>>);

typedef _TracksNative = Int32 Function(Int32, Pointer<Uint8>, Int32);
typedef _TracksDart = int Function(int, Pointer<Uint8>, int);
typedef _SelectTrackNative = Void Function(Int32, Int32, Int64);
typedef _SelectTrackDart = void Function(int, int, int);
typedef _AddSubtitleNative = Void Function(Int32, Pointer<Utf8>);
typedef _AddSubtitleDart = void Function(int, Pointer<Utf8>);
typedef _SeekNative = Void Function(Int32, Int64);
typedef _SeekDart = void Function(int, int);

final class _NativeVideoPlaybackInfo extends Struct {
  @Int64()
  external int width;
  @Int64()
  external int height;
  @Double()
  external double bitrate;
  @Double()
  external double fps;
  @Int64()
  external int outputWidth;
  @Int64()
  external int outputHeight;
  @Double()
  external double outputFps;
}

typedef _ReadVideoInfoNative =
    Void Function(Int32, Pointer<_NativeVideoPlaybackInfo>);
typedef _ReadVideoInfoDart =
    void Function(int, Pointer<_NativeVideoPlaybackInfo>);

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
      'clear_video_tab_geometry_with_popup',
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
    final readVideoInfo = library.lookupFunction<_ReadVideoInfoNative, _ReadVideoInfoDart>(
      'clear_video_tab_details',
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
      media,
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
      library.lookupFunction<_KeyNative, _KeyDart>('clear_video_tab_set_paused'),
      library.lookupFunction<_ReadSpeedNative, _ReadSpeedDart>(
        'clear_video_tab_fullscreen',
      ),
      readVideoInfo,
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

class WindowsVideoTab implements DesktopVideoTab {
  WindowsVideoTab._(
    this._id,
    this.media,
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
    this._setPaused,
    this._fullscreenFlags,
    this._readVideoInfo,
  ) {
    _progressTimer = Timer.periodic(
      const Duration(seconds: 5),
      (_) => saveProgress(),
    );
  }

  static const speedLabels = ['0.75×', '1×', '1.25×', '1.5×', '2×'];

  final int _id;
  @override
  final String media;
  @override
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
  final _KeyDart _setPaused;
  final _ReadSpeedDart _fullscreenFlags;
  final _ReadVideoInfoDart _readVideoInfo;
  late final Timer _progressTimer;
  @override
  bool reportPlaybackProgress = true;
  int _lastSavedPosition = -1;
  VideoTrackPreference? _lastSavedTracks;
  Rect _lastBounds = Rect.zero;
  int _lastClipBottom = 0;
  Rect _lastPopup = Rect.zero;
  bool? _lastFullscreenMode;
  bool _disposed = false;
  Future<bool> _windowMove = Future.value(true);

  @override
  void place(
    Rect bounds, {
    int clipBottom = 0,
    Rect popup = Rect.zero,
    bool? fullscreen,
  }) {
    if (_disposed ||
        (bounds == _lastBounds &&
            clipBottom == _lastClipBottom &&
            popup == _lastPopup &&
            fullscreen == _lastFullscreenMode)) {
      return;
    }
    _lastBounds = bounds;
    _lastClipBottom = clipBottom;
    _lastPopup = popup;
    _lastFullscreenMode = fullscreen;
    _bounds(
      _id,
      bounds.left.round(),
      bounds.top.round(),
      bounds.width.round(),
      bounds.height.round(),
      clipBottom,
      fullscreen == null ? -1 : (fullscreen ? 1 : 0),
      popup.left.floor(),
      popup.top.floor(),
      popup.right.ceil(),
      popup.bottom.ceil(),
    );
  }

  @override
  void hide() => place(Rect.zero);

  Future<bool> moveToWindow(int window) =>
      _windowMove = _windowMove.then((_) => _moveToWindow(window));

  Future<bool> _moveToWindow(int window) async {
    if (_disposed) return false;
    final request = WindowsVideoPlayer._load()
        ?.lookupFunction<_MoveTabNative, _MoveTabDart>(
          'clear_video_move_tab_with_reply',
        );
    if (request == null) return false;
    hide();
    final result = Completer<bool>();
    final reply = NativeCallable<_MoveTabReply>.listener(
      (int moved) => result.complete(moved != 0),
    );
    try {
      if (request(_id, window, reply.nativeFunction) == 0) return false;
      return await result.future;
    } finally {
      reply.close();
    }
  }

  @override
  int get fullscreenFlags => _disposed ? 0 : _fullscreenFlags(_id);

  @override
  void exitFullscreen() {
    if (!_disposed) _key(_id, 0x1b);
  }

  @override
  void toggleFullscreen() {
    if (!_disposed) _key(_id, 0x7a);
  }

  void showPictureSettings() {
    if (!_disposed) _key(_id, 0x50); // P
  }

  @override
  int get speedIndex => _disposed ? 1 : _readSpeed(_id);

  @override
  void selectSpeed(int index) {
    if (!_disposed) _setSpeed(_id, index);
  }

  @override
  String? trackSnapshot() => _readSnapshot(_readTracks);

  @override
  String? timelineSnapshot() => _readSnapshot(_readTimeline);

  @override
  VideoPlaybackInfo get videoInfo => using((arena) {
    final result = arena<_NativeVideoPlaybackInfo>();
    if (!_disposed) _readVideoInfo(_id, result);
    final info = result.ref;
    return (
      width: info.width,
      height: info.height,
      bitrate: info.bitrate,
      fps: info.fps,
      output: (
        width: info.outputWidth,
        height: info.outputHeight,
        fps: info.outputWidth > 0 && info.outputHeight > 0 && info.outputFps >= 0
            ? info.outputFps
            : null,
      ),
    );
  });

  @override
  Duration? get currentPosition {
    final milliseconds = _disposed ? -1 : _readPosition(_id);
    return milliseconds < 0 ? null : Duration(milliseconds: milliseconds);
  }

  @override
  Map<String, dynamic>? get timelineData =>
      jsonDecode(timelineSnapshot() ?? 'null') as Map<String, dynamic>?;

  @override
  bool get isPlaying => timelineData?['paused'] == false;

  @override
  void setPaused(bool paused) {
    if (!_disposed) _setPaused(_id, paused ? 1 : 0);
  }

  @override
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

  @override
  void selectTrack({required bool subtitle, required int id}) {
    if (!_disposed) _selectTrack(_id, subtitle ? 1 : 0, id);
  }

  @override
  void addSubtitle(String path) {
    if (!_disposed) {
      using((arena) => _addSubtitle(_id, path.toNativeUtf8(allocator: arena)));
    }
  }

  @override
  void setVolume(int level) {
    if (!_disposed) _setVolume(_id, level.clamp(0, 100));
  }

  @override
  void toggleMute() {
    if (!_disposed) _setVolume(_id, -1);
  }

  @override
  void adjustVolume({required bool louder}) {
    if (!_disposed) _key(_id, louder ? 0x26 : 0x28);
  }

  @override
  void togglePause() {
    if (!_disposed) _key(_id, 0x20);
  }

  @override
  void skip({required bool forward}) {
    if (!_disposed) _key(_id, forward ? 0x27 : 0x25);
  }

  @override
  void saveProgress() {
    if (_disposed) return;
    final position = _readPosition(_id);
    if (reportPlaybackProgress && position >= 0 && position != _lastSavedPosition) {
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

  @override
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
    this.overlayVisible = true,
    this.popup,
    this.playlist,
    this.popupRight = 8,
    this.fullscreen = false,
    this.onFullscreenDockProximity,
  });

  final DesktopVideoTab tab;
  final bool visible;
  final Widget? overlay;
  final bool overlayVisible;
  final Widget? popup;
  final Widget? playlist;
  final double popupRight;
  final bool fullscreen;
  final ValueChanged<bool>? onFullscreenDockProximity;

  @override
  State<WindowsVideoSurface> createState() => _WindowsVideoSurfaceState();
}

class _WindowsVideoSurfaceState extends State<WindowsVideoSurface> {
  final _overlayKey = GlobalKey();
  final _popupKey = GlobalKey();
  Widget? _leavingPlaylist;
  bool _geometryScheduled = false;
  bool _routeCurrent = true;

  @override
  void didUpdateWidget(covariant WindowsVideoSurface oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.playlist != null || widget.popup != null || !widget.visible) {
      _leavingPlaylist = null;
    } else if (oldWidget.playlist != null) {
      _leavingPlaylist = oldWidget.playlist;
    }
  }

  void _reportGeometry() {
    if (_geometryScheduled) return;
    _geometryScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _geometryScheduled = false;
      if (!mounted) return;
      if (!widget.visible || !_routeCurrent) {
        widget.tab.hide();
        return;
      }
      final surface = context.findRenderObject();
      if (surface is! RenderBox || !surface.hasSize) return;
      final scale = MediaQuery.devicePixelRatioOf(context);
      final origin = surface.localToGlobal(Offset.zero);
      final viewport = Offset.zero & surface.size;
      final overlay = _visibleBounds(_overlayKey, origin, viewport);
      final popup = _visibleBounds(_popupKey, origin, viewport);
      widget.tab.place(
        Rect.fromLTWH(
          origin.dx * scale,
          origin.dy * scale,
          surface.size.width * scale,
          surface.size.height * scale,
        ),
        clipBottom: (overlay.height * scale).ceil(),
        popup: Rect.fromLTRB(
          popup.left * scale,
          popup.top * scale,
          popup.right * scale,
          popup.bottom * scale,
        ),
        fullscreen: widget.fullscreen,
      );
    });
  }

  Rect _visibleBounds(GlobalKey key, Offset origin, Rect viewport) {
    final box = key.currentContext?.findRenderObject();
    if (box is! RenderBox || !box.hasSize) return Rect.zero;
    final bounds = (box.localToGlobal(Offset.zero) - origin) & box.size;
    final visible = bounds.intersect(viewport);
    return visible.isEmpty ? Rect.zero : visible;
  }

  Widget _drawerContent({
    required bool open,
    required Widget child,
  }) => IgnorePointer(
    ignoring: !open,
    child: ExcludeFocus(
      excluding: !open,
      child: ExcludeSemantics(excluding: !open, child: child),
    ),
  );

  Widget _trackPopup(Widget popup) =>
      SizeChangedLayoutNotifier(key: _popupKey, child: popup);

  Widget _buildPopup(Duration duration) {
    final menu = widget.popup;
    final playlist = widget.playlist ?? _leavingPlaylist;
    final open = widget.playlist != null;
    return Align(
      alignment: Alignment.bottomRight,
      child: menu != null
          ? Padding(
              padding: EdgeInsets.only(right: widget.popupRight),
              child: _trackPopup(menu),
            )
          : TweenAnimationBuilder<double>(
              tween: Tween(begin: 0, end: open ? 1 : 0),
              duration: duration,
              curve: Curves.easeInOutCubic,
              onEnd: () {
                final leaving = _leavingPlaylist;
                if (leaving == null) return;
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted && identical(leaving, _leavingPlaylist)) {
                    setState(() => _leavingPlaylist = null);
                  }
                });
              },
              child: playlist == null
                  ? null
                  : _trackPopup(
                      SizedBox(height: double.infinity, child: playlist),
                    ),
              builder: (context, value, child) {
                if (child == null) return const SizedBox.shrink();
                _reportGeometry();
                return FractionalTranslation(
                  translation: Offset(1 - value, 0),
                  child: _drawerContent(open: open, child: child),
                );
              },
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // Native video sits above Flutter. Keep tab dialogs accessible while open.
    _routeCurrent = ModalRoute.isCurrentOf(context) ?? true;
    MediaQuery.devicePixelRatioOf(context);
    final duration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 220);
    return LayoutBuilder(
      builder: (context, constraints) {
        _reportGeometry();
        final surface = ClipRect(
          child: Stack(
            fit: StackFit.expand,
            children: [
              GestureDetector(
                supportedDevices: const {PointerDeviceKind.mouse},
                behavior: HitTestBehavior.opaque,
                onTap: widget.visible ? widget.tab.togglePause : null,
                onDoubleTap: widget.visible ? widget.tab.toggleFullscreen : null,
                child: const ColoredBox(color: Colors.black),
              ),
              Positioned.fill(
                child: NotificationListener<SizeChangedLayoutNotification>(
                  onNotification: (_) {
                    _reportGeometry();
                    return false;
                  },
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(child: _buildPopup(duration)),
                      if (widget.overlay case final overlay?)
                        TweenAnimationBuilder<double>(
                          tween: Tween(end: widget.overlayVisible ? 1 : 0),
                          duration: duration,
                          curve: Curves.easeInOutCubic,
                          child: SizedBox(
                            width: double.infinity,
                            child: overlay,
                          ),
                          builder: (context, value, child) {
                            _reportGeometry();
                            return SizeChangedLayoutNotifier(
                              key: _overlayKey,
                              child: Align(
                                alignment: Alignment.topCenter,
                                heightFactor: value,
                                child: _drawerContent(
                                  open: widget.overlayVisible,
                                  child: child!,
                                ),
                              ),
                            );
                          },
                        ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
        final updateDock = widget.onFullscreenDockProximity;
        if (updateDock == null) return surface;
        return MouseRegion(
          onEnter: (event) => updateDock(
            event.localPosition.dy >= constraints.maxHeight - 12,
          ),
          onHover: (event) {
            final overlay = _overlayKey.currentContext?.findRenderObject();
            final height = overlay is RenderBox && overlay.hasSize
                ? overlay.size.height
                : 0.0;
            updateDock(event.localPosition.dy >= constraints.maxHeight - height - 12);
          },
          onExit: (_) => updateDock(false),
          child: surface,
        );
      },
    );
  }
}

class VideoMenuOption extends StatelessWidget {
  const VideoMenuOption({
    super.key,
    required this.label,
    required this.onTap,
    this.selected = false,
    this.icon,
    this.onOpenFolder,
  });

  final String label;
  final VoidCallback? onTap;
  final bool selected;
  final IconData? icon;
  final VoidCallback? onOpenFolder;

  Future<void> _showFolderMenu(BuildContext context, Offset position) async {
    final ancestor = RenderAbstractViewport.maybeOf(context.findRenderObject());
    final viewport = switch (ancestor) {
      final RenderBox box => box,
      _ => null,
    };
    final overlay = Navigator.of(context).overlay?.context.findRenderObject();
    if (viewport == null || overlay is! RenderBox) return;

    // The native video window covers Flutter outside the playlist viewport.
    final origin = overlay.globalToLocal(viewport.localToGlobal(Offset.zero));
    final area = (origin & viewport.size).intersect(
      (Offset.zero & overlay.size).deflate(8),
    );
    const width = 204.0;
    const height = 40.0;
    if (area.width < width || area.height < height) return;
    final anchor = overlay.globalToLocal(position);
    final menu = Rect.fromLTWH(
      anchor.dx.clamp(area.left, area.right - width),
      anchor.dy.clamp(area.top, area.bottom - height),
      width,
      0,
    );
    final open = await showMenu<bool>(
      context: context,
      position: RelativeRect.fromSize(menu, overlay.size),
      constraints: const BoxConstraints.tightFor(width: width),
      menuPadding: EdgeInsets.zero,
      color: Theme.of(context).colorScheme.surfaceContainerHigh,
      items: const [
        PopupMenuItem(
          value: true,
          height: height,
          child: Row(
            children: [
              Icon(Icons.folder_open_outlined, size: 18),
              SizedBox(width: 10),
              Text('打开所在文件夹'),
            ],
          ),
        ),
      ],
    );
    if (open == true && context.mounted) onOpenFolder?.call();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final tile = Tooltip(
      message: label,
      child: ListTile(
        dense: true,
        minTileHeight: 34,
        visualDensity: VisualDensity.compact,
        contentPadding: const EdgeInsets.symmetric(horizontal: 12),
        leading: icon == null ? null : Icon(icon, size: 17),
        title: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
        trailing: selected ? const Icon(Icons.check, size: 17) : null,
        selected: selected,
        selectedColor: colors.onPrimaryContainer,
        selectedTileColor: colors.primaryContainer,
        onTap: onTap,
      ),
    );
    return onOpenFolder == null
        ? tile
        : GestureDetector(
            onSecondaryTapUp: (details) =>
                unawaited(_showFolderMenu(context, details.globalPosition)),
            child: tile,
          );
  }
}

class VideoPlaybackInfoPanel extends StatefulWidget {
  const VideoPlaybackInfoPanel({
    super.key,
    required this.tab,
    required this.onClose,
  });

  final DesktopVideoTab tab;
  final VoidCallback onClose;

  @override
  State<VideoPlaybackInfoPanel> createState() => _VideoPlaybackInfoPanelState();
}

class _VideoPlaybackInfoPanelState extends State<VideoPlaybackInfoPanel> {
  late final Timer _refresh;
  late VideoPlaybackInfo _info;

  @override
  void initState() {
    super.initState();
    _info = widget.tab.videoInfo;
    _refresh = Timer.periodic(const Duration(milliseconds: 750), (_) {
      final info = widget.tab.videoInfo;
      if (info != _info) setState(() => _info = info);
    });
  }

  @override
  void dispose() {
    _refresh.cancel();
    super.dispose();
  }

  String _number(double value) =>
      value.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');

  static const _unavailable = '暂不可用';

  String _resolution(int width, int height) =>
      width > 0 && height > 0 ? '$width × $height' : _unavailable;

  String _fps(double? fps) => switch (fps) {
    null => _unavailable,
    0 => '0 fps',
    _ => '≈ ${_number(fps)} fps',
  };

  @override
  Widget build(BuildContext context) {
    final (:width, :height, :bitrate, :fps, :output) = _info;
    final bitrateLabel = switch (bitrate) {
      >= 1000000 => '≈ ${_number(bitrate / 1000000)} Mbps',
      > 0 => '≈ ${_number(bitrate / 1000)} kbps',
      _ => _unavailable,
    };
    final colors = Theme.of(context).colorScheme;
    const heading = TextStyle(color: Color(0xff80cfbf), fontWeight: FontWeight.w600);

    Widget metric(String label, String value) => Padding(
      padding: const EdgeInsets.only(top: 3),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: TextStyle(color: colors.onSurfaceVariant)),
          const SizedBox(width: 8),
          Flexible(child: Text(value, textAlign: TextAlign.end)),
        ],
      ),
    );

    return SizedBox(
      width: 220,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(14, 5, 14, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                const Text('视频源', style: heading),
                IconButton(
                  tooltip: '关闭视频信息',
                  visualDensity: VisualDensity.compact,
                  onPressed: widget.onClose,
                  icon: const Icon(Icons.close_rounded, size: 18),
                ),
              ],
            ),
            metric('分辨率', _resolution(width, height)),
            metric('帧率', _fps(fps > 0 ? fps : null)),
            metric('码率', bitrateLabel),
            const Divider(height: 17),
            const Text('播放输出', style: heading),
            metric('分辨率', _resolution(output.width, output.height)),
            metric('帧率', _fps(output.fps)),
            metric('码率', bitrate > 0 ? '原码流 · $bitrateLabel' : _unavailable),
          ],
        ),
      ),
    );
  }
}

class WindowsVideoTrackPanel extends StatefulWidget {
  const WindowsVideoTrackPanel({
    super.key,
    required this.tab,
    required this.subtitles,
    required this.onSelected,
  });

  final DesktopVideoTab tab;
  final bool subtitles;
  final VoidCallback onSelected;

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
      if (Platform.isLinux) {
        final path = await const MethodChannel('clear_download/linux_files')
            .invokeMethod<String>('subtitle');
        if (mounted && path != null) widget.tab.addSubtitle(path);
        return;
      }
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

  void _select(int id) {
    widget.tab.selectTrack(subtitle: widget.subtitles, id: id);
    widget.onSelected();
  }

  @override
  Widget build(BuildContext context) {
    final data = jsonDecode(_snapshot ?? 'null') as Map<String, dynamic>?;
    if (data == null) {
      return const Padding(
        padding: EdgeInsets.all(12),
        child: Text('正在读取媒体轨道…'),
      );
    }
    final tracks = (data['tracks'] as List<dynamic>)
        .cast<Map<String, dynamic>>()
        .where((track) => track['type'] == (widget.subtitles ? 'sub' : 'audio'))
        .toList();
    return ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.symmetric(vertical: 4),
      children: [
        if (widget.subtitles)
          VideoMenuOption(
            label: '关闭字幕',
            selected: !tracks.any((track) => track['selected'] == true),
            onTap: () => _select(0),
          ),
        for (final track in tracks)
          VideoMenuOption(
            label: _label(track),
            selected: track['selected'] == true,
            onTap: () => _select(track['id'] as int),
          ),
        if (widget.subtitles)
          VideoMenuOption(
            label: '加载字幕文件',
            icon: Icons.file_open_outlined,
            onTap: _choosing ? null : _chooseSubtitle,
          ),
        if (widget.subtitles && data['subtitleError'] == true)
          const Padding(
            padding: EdgeInsets.all(12),
            child: Text('无法加载所选字幕'),
          ),
        if (!widget.subtitles && tracks.isEmpty)
          const Padding(padding: EdgeInsets.all(12), child: Text('暂无可选音轨')),
      ],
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
    this.showEpisodeControls = false,
    this.onPrevious,
    this.onNext,
  });

  final DesktopVideoTab tab;
  final Future<void> Function(bool startOver)? onRetry;
  final bool canStartOver;
  final Widget actions;
  final bool showEpisodeControls;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;

  @override
  State<WindowsVideoTimeline> createState() => _WindowsVideoTimelineState();
}

class _WindowsVideoTimelineState extends State<WindowsVideoTimeline> {
  late final Timer _timer;
  String? _snapshot;
  Map<String, dynamic>? _timeline;
  double? _dragPosition;
  ({double position, int? revision})? _requestedSeek;
  Timer? _seekConfirmation;
  double? _hoverFraction;
  double? _volumeDrag;
  bool _retrying = false;

  @override
  void initState() {
    super.initState();
    _readTimeline(widget.tab.timelineSnapshot());
    _timer = Timer.periodic(const Duration(milliseconds: 300), (_) {
      final next = widget.tab.timelineSnapshot();
      if (_snapshot != next) setState(() => _readTimeline(next));
    });
  }

  void _readTimeline(String? snapshot) {
    _snapshot = snapshot;
    _timeline = jsonDecode(snapshot ?? 'null') as Map<String, dynamic>?;
    if (_requestedSeek case final request?) {
      final acknowledgedTarget = _timeline?['seekTarget'];
      if (_timeline?['duration'] == null ||
          (_timeline?['seekRevision'] != request.revision &&
              acknowledgedTarget is num &&
              (acknowledgedTarget - request.position).abs() < 0.01)) {
        _seekConfirmation?.cancel();
        _requestedSeek = null;
      }
    }
  }

  @override
  void dispose() {
    _timer.cancel();
    _seekConfirmation?.cancel();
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
      'preview-limit' => '已播完当前下载部分，请续传',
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
    final hours = seconds ~/ 3600;
    final minutes = ((seconds ~/ 60) % 60).toString().padLeft(2, '0');
    final remainder = (seconds % 60).toString().padLeft(2, '0');
    return hours == 0 ? '$minutes:$remainder' : '$hours:$minutes:$remainder';
  }

  List<Widget> _playbackButtons({bool? paused}) => [
    if (widget.showEpisodeControls)
      IconButton(
        tooltip: '上一集',
        onPressed: widget.onPrevious,
        icon: const Icon(Icons.skip_previous_rounded),
      ),
    if (paused != null)
      IconButton(
        tooltip: paused ? '播放（空格）' : '暂停（空格）',
        onPressed: widget.tab.togglePause,
        icon: Icon(paused ? Icons.play_arrow_rounded : Icons.pause_rounded),
      ),
    if (widget.showEpisodeControls)
      IconButton(
        tooltip: '下一集',
        onPressed: widget.onNext,
        icon: const Icon(Icons.skip_next_rounded),
      ),
  ];

  @override
  Widget build(BuildContext context) {
    final data = _timeline;
    if (data == null || data['duration'] == null) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _playbackMessage(data),
          Wrap(
            alignment: widget.showEpisodeControls
                ? WrapAlignment.spaceBetween
                : WrapAlignment.end,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (widget.showEpisodeControls)
                Row(mainAxisSize: MainAxisSize.min, children: _playbackButtons()),
              widget.actions,
            ],
          ),
        ],
      );
    }
    final duration = (data['duration'] as num).toDouble();
    final position = (_dragPosition ??
            _requestedSeek?.position ??
            (data['position'] as num).toDouble())
        .clamp(0.0, duration);
    final colors = Theme.of(context).colorScheme;
    final ranges = (data['ranges'] as List<dynamic>).cast<List<dynamic>>();
    final paused = data['paused'] == true;
    final muted = data['muted'] == true;
    final volume = _volumeDrag ?? (data['volume'] as num? ?? 100).toDouble();
    final status = switch (_requestedSeek != null ? 'seeking' : data['phase']) {
      'fetching' => '正在定位视频…',
      'buffering' => '缓冲中…',
      'seeking' => data['download'] == true ? '正在定位视频…' : '正在跳转…',
      'seek-failed' => '跳转未完成，可重试',
      'preview-limit' => '已播完当前下载部分，请续传',
      _ => '',
    };
    final previewTime = _dragPosition ??
        (_hoverFraction == null ? null : _hoverFraction! * duration);
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 0, 14, 3),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          LayoutBuilder(
            builder: (context, constraints) {
              const inset = 12.0;
              const labelWidth = 76.0;
              final trackWidth = (constraints.maxWidth - 2 * inset).clamp(
                1.0,
                double.infinity,
              );
              return MouseRegion(
                onHover: (event) {
                  final fraction =
                      ((event.localPosition.dx - inset) / trackWidth).clamp(0.0, 1.0);
                  if (_hoverFraction != fraction) {
                    setState(() => _hoverFraction = fraction);
                  }
                },
                onExit: (_) {
                  if (_hoverFraction != null) {
                    setState(() => _hoverFraction = null);
                  }
                },
                child: SizedBox(
                  height: 30,
                  child: Stack(
                    children: [
                      if (previewTime != null && duration > 0)
                        Positioned(
                          left: (inset + (previewTime / duration) * trackWidth -
                                  labelWidth / 2).clamp(
                            0.0,
                            (constraints.maxWidth - labelWidth).clamp(
                              0.0,
                              double.infinity,
                            ),
                          ),
                          top: 0,
                          width: labelWidth,
                          child: IgnorePointer(
                            child: Text(
                              _time(previewTime),
                              textAlign: TextAlign.center,
                              style: Theme.of(context).textTheme.labelSmall,
                            ),
                          ),
                        ),
                      Positioned(
                        left: inset,
                        right: inset,
                        bottom: 8,
                        height: 4,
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
                        top: 10,
                        child: SliderTheme(
                          data: SliderTheme.of(
                            context,
                          ).copyWith(
                            trackHeight: 0,
                            thumbShape: const RoundSliderThumbShape(
                              enabledThumbRadius: 6,
                            ),
                            overlayShape: const RoundSliderOverlayShape(
                              overlayRadius: 12,
                            ),
                          ),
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
                              _seekConfirmation?.cancel();
                              widget.tab.seekTo(target);
                              setState(() {
                                _dragPosition = null;
                                _requestedSeek = (
                                  position: target,
                                  revision: _timeline?['seekRevision'] as int?,
                                );
                              });
                              _seekConfirmation = Timer(
                                const Duration(seconds: 2),
                                () => setState(() => _requestedSeek = null),
                              );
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
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                spacing: 4,
                children: [
                  ..._playbackButtons(paused: paused),
                  Text('${_time(position)} / ${_time(duration)}'),
                  if (status.isNotEmpty)
                    Text(
                      status,
                      style: TextStyle(color: colors.onSurfaceVariant),
                    ),
                ],
              ),
              Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  IconButton(
                    tooltip: muted ? '取消静音（M）' : '静音（M）',
                    onPressed: widget.tab.toggleMute,
                    icon: Icon(
                      muted
                          ? Icons.volume_off_outlined
                          : Icons.volume_up_outlined,
                    ),
                  ),
                  SizedBox(
                    width: 78,
                    height: 32,
                    child: Slider(
                      padding: const EdgeInsets.symmetric(horizontal: 6),
                      max: 100,
                      value: volume,
                      label: '${volume.round()}%',
                      semanticFormatterCallback: (value) => '${value.round()}%',
                      onChanged: (value) {
                        final level = value.round();
                        if (level == (_volumeDrag ?? volume).round()) return;
                        setState(() => _volumeDrag = level.toDouble());
                        widget.tab.setVolume(level);
                      },
                      onChangeEnd: (value) {
                        if (_volumeDrag == null) return;
                        setState(() {
                          _volumeDrag = null;
                          _snapshot = null;
                          _timeline = {...?_timeline, 'volume': value.round()};
                        });
                      },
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
    if (duration <= 0) return;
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
