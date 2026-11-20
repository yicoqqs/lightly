import 'dart:async';

import 'package:flutter/material.dart';

import 'dlna_cast.dart';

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
  Duration _position = Duration.zero;
  Duration? _duration;
  double? _seekDrag;
  double? _volumeDrag;
  int? _volume;
  bool _playing = true;
  bool _polling = false;
  bool _busy = false;
  String? _error;

  bool get _hasVolume => widget.session.device.renderingControlUrl != null;

  @override
  void initState() {
    super.initState();
    unawaited(_refresh());
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      unawaited(_refresh());
    });
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    if (_polling || _busy) return;
    _polling = true;
    try {
      final session = widget.session;
      final (info, transport) = await (
        session.positionInfo(),
        session.transportState(),
      ).wait;
      if (!mounted || _busy) return;
      setState(() {
        _position = info.position ?? _position;
        _duration = info.duration ?? _duration;
        _playing = transport != 'PAUSED_PLAYBACK' && transport != 'STOPPED';
      });
      if (_hasVolume) {
        final volume = await session.getVolume();
        if (mounted && !_busy && volume != null) {
          setState(() => _volume = volume);
        }
      }
    } catch (_) {
      // The next poll can recover from a transient TV connection failure.
    } finally {
      _polling = false;
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await action();
    } catch (_) {
      if (mounted) setState(() => _error = '电视未响应，请重试');
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        unawaited(_refresh());
      }
    }
  }

  Future<void> _seek(double milliseconds) => _run(() async {
    final limit = _duration?.inMilliseconds ?? 0;
    final target = Duration(milliseconds: milliseconds.round().clamp(0, limit));
    try {
      await widget.session.seek(target);
      if (mounted) setState(() => _position = target);
    } finally {
      if (mounted) setState(() => _seekDrag = null);
    }
  });

  String _clock(Duration value) {
    final minutes = value.inMinutes;
    final seconds = (value.inSeconds % 60).toString().padLeft(2, '0');
    return '$minutes:$seconds';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final duration = _duration ?? Duration.zero;
    final max = duration.inMilliseconds.toDouble();
    final position = (_seekDrag ?? _position.inMilliseconds.toDouble()).clamp(
      0.0,
      max,
    );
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
                    widget.session.device.name,
                    textAlign: TextAlign.center,
                    style: theme.textTheme.titleLarge,
                  ),
                  Text(
                    _playing ? '正在投屏 · 播放中' : '正在投屏 · 已暂停',
                    textAlign: TextAlign.center,
                  ),
                  const SizedBox(height: 20),
                  Slider(
                    max: max > 0 ? max : 1,
                    value: position,
                    semanticFormatterCallback: (value) =>
                        '播放进度 ${_clock(Duration(milliseconds: value.round()))}',
                    onChanged: _busy || max <= 0
                        ? null
                        : (value) => setState(() => _seekDrag = value),
                    onChangeEnd: _seek,
                  ),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(_clock(Duration(milliseconds: position.round()))),
                      Text(_clock(duration)),
                    ],
                  ),
                  const SizedBox(height: 16),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      IconButton(
                        tooltip: '后退 10 秒',
                        onPressed: _busy || max <= 0
                            ? null
                            : () => _seek(position - 10000),
                        icon: const Icon(Icons.replay_10),
                      ),
                      IconButton.filled(
                        tooltip: _playing ? '暂停' : '继续播放',
                        iconSize: 36,
                        onPressed: _busy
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
                      IconButton(
                        tooltip: '快进 10 秒',
                        onPressed: _busy || max <= 0
                            ? null
                            : () => _seek(position + 10000),
                        icon: const Icon(Icons.forward_10),
                      ),
                    ],
                  ),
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
                            onChanged: _busy || _volume == null
                                ? null
                                : (value) =>
                                      setState(() => _volumeDrag = value),
                            onChangeEnd: (value) => _run(() async {
                              try {
                                await widget.session.setVolume(value.round());
                                if (mounted)
                                  setState(() => _volume = value.round());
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
                  if (_error case final error?)
                    Text(
                      error,
                      style: TextStyle(color: theme.colorScheme.error),
                    ),
                  const SizedBox(height: 16),
                  FilledButton.tonalIcon(
                    onPressed: _busy ? null : () => _run(widget.onStop),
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
