import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/services.dart';

import 'video_playback_preferences.dart';
import 'windows_video_player.dart';

const linuxMpvPlaybackOptions = <String>[
  // Use direct hardware decoding when the renderer can import decoded frames.
  '--hwdec=auto-safe',
  '--vo=gpu,x11',
  // Reduce CPU scaling cost when mpv falls back to software video output.
  '--sws-scaler=fast-bilinear',
  '--sws-fast=yes',
  '--sws-allow-zimg=no',
];

class LinuxVideoTab implements DesktopVideoTab {
  LinuxVideoTab._(
    this._surface,
    this._work,
    this._player,
    this._socket,
    this.media,
    this.title,
    this._history,
    this._volumeLevel,
    this._speedIndex,
  ) {
    _events = utf8.decoder
        .bind(_socket)
        .transform(const LineSplitter())
        .listen(
          _event,
          onError: (Object _) => _playerStopped(),
          onDone: _playerStopped,
        );
    unawaited(
      _socket.done.then<void>((_) {}, onError: (Object _) => _playerStopped()),
    );
    unawaited(_player.exitCode.then((_) => _playerStopped()));
    _progress = Timer.periodic(
      const Duration(seconds: 5),
      (_) => saveProgress(),
    );
  }

  static const _channel = MethodChannel('clear_download/browser');

  static Future<LinuxVideoTab?> open(
    String media,
    String title, {
    required int resumeMs,
    required VideoTrackPreference? savedTracks,
    required VideoPlaybackHistory history,
  }) async {
    final surface = await _channel.invokeMethod<int>('openVideoSurface');
    if (surface == null) return null;

    Directory? work;
    Process? player;
    try {
      // Unix domain socket paths have a fixed byte limit on Linux.
      work = await Directory('/tmp').createTemp('lightly-video-');
      final socketPath = '${work.path}/mpv.sock';
      final playback = VideoPlaybackPreferences.local.load();
      player = await Process.start('mpv', [
        '--no-config',
        '--no-terminal',
        '--no-osc',
        '--no-input-default-bindings',
        '--no-input-cursor',
        '--cursor-autohide=no',
        '--keep-open=yes',
        '--idle=yes',
        '--volume-max=100',
        '--volume=${playback.volume}',
        '--speed=${videoPlaybackRates[playback.speedIndex]}',
        ...linuxMpvPlaybackOptions,
        '--network-timeout=60',
        '--wid=$surface',
        '--input-ipc-server=$socketPath',
        if (resumeMs > 0) '--start=${resumeMs / 1000}',
      ]);
      unawaited(player.stdout.drain<void>());
      unawaited(player.stderr.drain<void>());
      final socket = await _connect(socketPath, player);
      final tab = LinuxVideoTab._(
        surface,
        work,
        player,
        socket,
        media,
        title,
        history,
        playback.volume,
        playback.speedIndex,
      );
      tab._restoreTracks = savedTracks;
      for (final (id, property) in _observed.indexed) {
        tab._command(['observe_property', id, property]);
      }
      return tab;
    } catch (_) {
      if (player != null) {
        player.kill();
        await player.exitCode;
      }
      if (work != null) await _removeWork(work);
      await _send('closeVideoSurface', {'window': surface});
      rethrow;
    }
  }

  static Future<Socket> _connect(String path, Process player) async {
    final address = InternetAddress(path, type: InternetAddressType.unix);
    var running = true;
    unawaited(player.exitCode.then((_) => running = false));
    for (var attempt = 0; running && attempt < 80; attempt++) {
      try {
        return await Socket.connect(address, 0);
      } on SocketException {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    }
    throw StateError('无法连接内置播放器');
  }

  static Future<void> _send(String method, Map<String, Object> args) async {
    try {
      await _channel.invokeMethod<void>(method, args);
    } on PlatformException {
      // The native window may have closed before the request reached it.
    } on MissingPluginException {
      // The Flutter window can be torn down before the request is dispatched.
    }
  }

  static Future<void> _removeWork(Directory work) async {
    try {
      await work.delete(recursive: true);
    } on FileSystemException {
      // The temporary socket may already have been removed by mpv.
    }
  }

  static const _observed = [
    'time-pos',
    'duration',
    'pause',
    'paused-for-cache',
    'eof-reached',
    'mute',
    'volume',
    'track-list',
    'demuxer-cache-state',
    'video-params/w',
    'video-params/h',
    'video-bitrate',
    'current-tracks/video/demux-bitrate',
    'container-fps',
    'estimated-vf-fps',
    'osd-dimensions',
    'display-fps',
    'speed',
    'seeking',
  ];

  final int _surface;
  final Directory _work;
  final Process _player;
  final Socket _socket;
  final VideoPlaybackHistory _history;
  late final StreamSubscription<String> _events;
  late final Timer _progress;

  @override
  final String media;
  @override
  final String title;
  @override
  bool reportPlaybackProgress = true;

  final _properties = <String, dynamic>{};
  VideoTrackPreference? _restoreTracks;
  VideoTrackPreference? _savedTracks;
  int? _savedPosition;
  var _loadSent = false;
  var _opening = true;
  var _failed = false;
  var _disposed = false;
  var _fullscreen = false;
  var _showDock = false;
  int _volumeLevel;
  int _speedIndex;
  var _seekRevision = 0;
  var _seekTarget = 0.0;
  var _subtitleError = false;
  var _requestId = 0;
  final _replies = <int, void Function(bool)>{};
  (Rect, int, Rect)? _placement;

  void _command(List<Object> command, {void Function(bool)? onResult}) {
    if (_disposed || _failed) return;
    final id = ++_requestId;
    if (onResult != null) _replies[id] = onResult;
    _socket.writeln(jsonEncode({'command': command, 'request_id': id}));
  }

  void _set(String property, Object value) =>
      _command(['set_property', property, value]);

  void _event(String line) {
    if (_disposed) return;
    final data = jsonDecode(line) as Map<String, dynamic>;
    final reply = _replies.remove(data['request_id']);
    reply?.call(data['error'] == 'success');
    switch (data['event']) {
      case 'property-change':
        _properties[data['name'] as String] = data['data'];
      case 'file-loaded':
        final tracks = _restoreTracks;
        _restoreTracks = null;
        _opening = false;
        if (tracks?.audio case final audio?) _set('aid', audio);
        if (tracks?.externalSubtitle case final subtitle?) {
          addSubtitle(subtitle);
        } else if (tracks?.subtitle case final id?) {
          selectTrack(subtitle: true, id: id);
        }
      case 'end-file':
        if (data['reason'] == 'error') _playerStopped();
    }
  }

  void _playerStopped() {
    if (!_disposed) _failed = true;
  }

  bool get _ended => _properties['eof-reached'] == true;

  @override
  VideoPlaybackInfo get videoInfo {
    double rate(String property) {
      final value = _properties[property];
      return value is num && value.isFinite && value > 0 ? value.toDouble() : 0;
    }

    final bitrate = rate('video-bitrate');
    final fps = rate('container-fps');
    final filteredFps = rate('estimated-vf-fps');
    final width = rate('video-params/w').toInt();
    final height = rate('video-params/h').toInt();
    final viewport = _properties['osd-dimensions'] as Map?;
    int visibleExtent(String size, String start, String end) {
      final extent = viewport?[size];
      final before = viewport?[start];
      final after = viewport?[end];
      if (extent is! int || before is! int || after is! int) return 0;
      final visible = extent - math.max(0, before) - math.max(0, after);
      return math.max(0, visible).toInt();
    }

    final outputWidth = width > 0 ? visibleExtent('w', 'ml', 'mr') : 0;
    final outputHeight = height > 0 ? visibleExtent('h', 'mt', 'mb') : 0;
    double? outputFps;
    if (outputWidth > 0 && outputHeight > 0 && !_opening && !_failed &&
        _properties['seeking'] != true) {
      if (!isPlaying || _properties['paused-for-cache'] == true) {
        outputFps = 0;
      } else {
        final fpsAtSpeed = filteredFps * rate('speed');
        final displayFps = rate('display-fps');
        if (fpsAtSpeed > 0) {
          outputFps = displayFps > 0 ? math.min(fpsAtSpeed, displayFps) : fpsAtSpeed;
        }
      }
    }
    return (
      width: width,
      height: height,
      bitrate: bitrate > 0 ? bitrate : rate('current-tracks/video/demux-bitrate'),
      fps: fps > 0 ? fps : filteredFps,
      output: (width: outputWidth, height: outputHeight, fps: outputFps),
    );
  }

  @override
  Map<String, dynamic> get timelineData {
    final duration = _properties['duration'] as num?;
    final ranges =
        (_properties['demuxer-cache-state'] as Map?)?['seekable-ranges']
            as List?;
    return {
      'phase': _failed
          ? 'error'
          : _opening
          ? 'opening-data'
          : _properties['paused-for-cache'] == true
          ? 'buffering'
          : duration == null
          ? 'unseekable'
          : 'playing',
      'download': !File(media).isAbsolute,
      'duration': !_failed && duration != null && duration > 0
          ? duration
          : null,
      'position': _properties['time-pos'] ?? 0,
      'paused': !isPlaying,
      'ended': _ended,
      'volume': (_properties['volume'] as num?)?.round(),
      'muted': _properties['mute'] == true,
      'seekRevision': _seekRevision,
      'seekTarget': _seekTarget,
      'ranges': [
        for (final range in ranges ?? const [])
          if (range is Map && range['start'] is num && range['end'] is num)
            [range['start'], range['end']],
      ],
    };
  }

  @override
  String timelineSnapshot() => jsonEncode(timelineData);

  @override
  bool get isPlaying =>
      !_opening && !_failed && !_ended && _properties['pause'] == false;

  @override
  Duration? get currentPosition {
    if (_ended) return Duration.zero;
    final value = _properties['time-pos'] as num?;
    return value == null
        ? null
        : Duration(milliseconds: (value * 1000).round());
  }

  Iterable<Map> get _tracks => (_properties['track-list'] as List? ?? const [])
      .whereType<Map>()
      .where((track) => track['type'] == 'audio' || track['type'] == 'sub');

  @override
  String? trackSnapshot() => _opening
      ? null
      : jsonEncode({
          'subtitleError': _subtitleError,
          'tracks': [
            for (final track in _tracks)
              {
                'id': track['id'],
                'type': track['type'],
                'title': track['title'] ?? '',
                'language': track['lang'] ?? '',
                'externalPath': track['external-filename'],
                'selected': track['selected'] == true,
              },
          ],
        });

  @override
  void saveProgress() {
    if (_disposed || _opening || _failed) return;
    final position = currentPosition?.inMilliseconds;
    if (reportPlaybackProgress &&
        position != null &&
        position != _savedPosition) {
      _savedPosition = position;
      _history.onProgress(position);
    }
    int? audio;
    int? subtitle = 0;
    String? externalSubtitle;
    for (final track in _tracks) {
      if (track['selected'] != true) continue;
      if (track['type'] == 'audio') {
        audio = track['id'] as int?;
      } else {
        externalSubtitle = track['external-filename'] as String?;
        subtitle = externalSubtitle == null ? track['id'] as int? : null;
      }
    }
    final preference = (
      audio: audio,
      subtitle: subtitle,
      externalSubtitle: externalSubtitle,
    );
    if (preference != _savedTracks) {
      _savedTracks = preference;
      _history.onTracks(preference);
    }
  }

  @override
  void place(
    Rect bounds, {
    int clipBottom = 0,
    Rect popup = Rect.zero,
    bool? fullscreen,
  }) {
    final placement = (bounds, clipBottom, popup);
    if (_disposed || placement == _placement) return;
    _placement = placement;
    unawaited(
      _placeSurface({
        'window': _surface,
        'x': bounds.left.round(),
        'y': bounds.top.round(),
        'width': bounds.width.round(),
        'height': bounds.height.round(),
        'clipBottom': clipBottom,
        'popupX1': popup.left.floor(),
        'popupY1': popup.top.floor(),
        'popupX2': popup.right.ceil(),
        'popupY2': popup.bottom.ceil(),
      }, visible: !bounds.isEmpty),
    );
  }

  Future<void> _placeSurface(
    Map<String, Object> args, {
    required bool visible,
  }) async {
    await _send('placeVideoSurface', args);
    // mpv initializes its output against the parent X11 window on load.
    if (_disposed || _loadSent || !visible) return;
    _loadSent = true;
    _command(
      ['loadfile', media],
      onResult: (ok) {
        if (!ok) _playerStopped();
      },
    );
  }

  @override
  void hide() => place(Rect.zero);

  @override
  int get fullscreenFlags => (_fullscreen ? 1 : 0) | (_showDock ? 2 : 0);

  void showFullscreenDock(bool show) => _showDock = _fullscreen && show;

  void _setFullscreen(bool fullscreen) {
    if (_disposed || _fullscreen == fullscreen) return;
    _fullscreen = fullscreen;
    _showDock = false;
    unawaited(
      _send('setVideoFullscreen', {'window': _surface, 'enabled': fullscreen}),
    );
  }

  @override
  void toggleFullscreen() => _setFullscreen(!_fullscreen);
  @override
  void exitFullscreen() => _setFullscreen(false);

  @override
  int get speedIndex => _speedIndex;
  @override
  void selectSpeed(int index) {
    if (_disposed || _failed || index < 0 || index >= videoPlaybackRates.length) {
      return;
    }
    _speedIndex = index;
    VideoPlaybackPreferences.local.save(speedIndex: index);
    _set('speed', videoPlaybackRates[index]);
  }

  @override
  void seekTo(double seconds) {
    _command(['seek', seconds, 'absolute+exact']);
    _seekRevision++;
    _seekTarget = seconds;
  }

  @override
  void skip({required bool forward}) =>
      _command(['seek', forward ? 5 : -5, 'relative']);

  @override
  void setPaused(bool paused) => _set('pause', paused);

  @override
  void togglePause() {
    if (_ended) {
      seekTo(0);
      setPaused(false);
    } else {
      _command(['cycle', 'pause']);
    }
  }

  @override
  void setVolume(int level) {
    if (_disposed || _failed) return;
    _volumeLevel = level.clamp(0, 100);
    VideoPlaybackPreferences.local.save(volume: _volumeLevel);
    _set('volume', _volumeLevel);
  }

  @override
  void toggleMute() => _command(['cycle', 'mute']);
  @override
  void adjustVolume({required bool louder}) =>
      setVolume(_volumeLevel + (louder ? 5 : -5));

  @override
  void selectTrack({required bool subtitle, required int id}) =>
      _set(subtitle ? 'sid' : 'aid', id == 0 ? 'no' : id);

  @override
  void addSubtitle(String path) => _command(
    ['sub-add', path, 'select'],
    onResult: (ok) {
      _subtitleError = !ok;
    },
  );

  @override
  void dispose() {
    if (_disposed) return;
    saveProgress();
    _disposed = true;
    _progress.cancel();
    _replies.clear();
    unawaited(_events.cancel());
    _socket.destroy();
    _player.kill();
    unawaited(_player.exitCode.then((_) => _removeWork(_work)));
    unawaited(_send('closeVideoSurface', {'window': _surface}));
  }
}
