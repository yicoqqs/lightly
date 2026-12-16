import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'douyin_video.dart';
import 'video_download_dialog.dart';

class DouyinVideoDialog extends StatefulWidget {
  const DouyinVideoDialog({
    super.key,
    required this.link,
    this.forCasting = false,
    this.onPreviewReady,
  });

  final DouyinLink link;
  final bool forCasting;
  final ValueChanged<String>? onPreviewReady;

  @override
  State<DouyinVideoDialog> createState() => _DouyinVideoDialogState();
}

class _DouyinVideoDialogState extends State<DouyinVideoDialog> {
  late Future<DouyinVideo> _pending;
  var _attempt = 0;
  var _selected = 0;
  var _readingWork = false;
  bool _reportedPreview = false;
  var _signingIn = false;
  bool? _signedIn;
  String? _requestId;
  String? _loginError;

  @override
  void initState() {
    super.initState();
    if (Platform.isWindows || Platform.isMacOS) _readSession();
    _resolve();
  }

  Future<void> _readSession() async {
    try {
      final signedIn = await const MethodChannel(
        'clear_download/quark_login',
      ).invokeMethod<bool>('hasDouyinSession');
      if (mounted && !_signingIn) setState(() => _signedIn = signedIn ?? false);
    } on PlatformException {
      if (mounted && !_signingIn) setState(() => _signedIn = false);
    } on MissingPluginException {
      if (mounted && !_signingIn) setState(() => _signedIn = false);
    }
  }

  void _resolve() {
    final attempt = ++_attempt;
    final requestId = DouyinVideo.newRequestId();
    _requestId = requestId;
    _selected = 0;
    _readingWork = !widget.link.isShortLink;
    _pending =
        DouyinVideo.resolve(
              widget.link,
              requestId: requestId,
              cancelled: () => !mounted || attempt != _attempt,
              onReadingWork: () {
                if (mounted && attempt == _attempt && !_readingWork) {
                  setState(() => _readingWork = true);
                }
              },
            )
            .then((video) {
              if (mounted &&
                  !_reportedPreview &&
                  !widget.forCasting &&
                  attempt == _attempt &&
                  video.options.isNotEmpty &&
                  (ModalRoute.of(context)?.isCurrent ?? true)) {
                _reportedPreview = true;
                widget.onPreviewReady?.call(video.title);
              }
              return video;
            })
            .whenComplete(() {
              if (attempt == _attempt) {
                _requestId = null;
              }
            })
          ..ignore();
  }

  Future<void> _signIn() async {
    final requestId = _requestId;
    setState(() {
      _signingIn = true;
      _loginError = null;
      _attempt++;
    });
    try {
      if (requestId != null) await DouyinVideo.cancel(requestId);
      if (!mounted) return;
      final signedIn = await DouyinVideo.signIn();
      if (mounted && signedIn) _signedIn = true;
    } catch (_) {
      if (mounted) _loginError = '无法打开抖音登录窗口，请重试';
    } finally {
      if (mounted) {
        setState(() {
          _signingIn = false;
          _resolve();
        });
        await _readSession();
      }
    }
  }

  @override
  void dispose() {
    _attempt++;
    final requestId = _requestId;
    if (requestId != null && !_signingIn) DouyinVideo.cancel(requestId).ignore();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<DouyinVideo>(
    future: _pending,
    builder: (context, snapshot) {
      final ready =
          !_signingIn && snapshot.connectionState == ConnectionState.done;
      final video = ready ? snapshot.data : null;
      final error = ready ? snapshot.error : null;
      return VideoDownloadDialog<VideoSelection>(
        site: '抖音',
        forCasting: widget.forCasting,
        selection: video == null
            ? null
            : (
                url: video.options[_selected].url,
                audioUrl: null,
                audioBackups: const [],
                title: video.title,
              ),
        children: [
          if (Platform.isWindows || Platform.isMacOS)
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (_signedIn == null) const Text('正在读取抖音登录状态…'),
                if (_signedIn == true) const Text('已登录'),
                TextButton(
                  onPressed: _signingIn || _signedIn == null ? null : _signIn,
                  child: Text(_signedIn == true ? '重新登录' : '登录抖音'),
                ),
              ],
            ),
          if (_loginError case final message?) Text(message),
          if (video != null) ...[
            VideoWorkInfo(title: video.title, author: video.author),
            const SizedBox(height: 16),
            VideoQualityField(
              value: _selected,
              options: {
                for (final (index, option) in video.options.indexed)
                  index: option.width == 0
                      ? '当前可用画质'
                      : '${option.width < option.height ? option.width : option.height}P（${option.width} × ${option.height}）',
              },
              onChanged: (index) => setState(() => _selected = index),
            ),
          ] else if (error != null) ...[
            Text(switch (error) {
              FormatException(:final message) => message,
              PlatformException(code: 'runtime_unavailable') =>
                '无法启动内嵌浏览器，请检查轻的 CEF 运行文件',
              PlatformException(code: 'timed_out') =>
                '等待抖音返回视频地址超时，可以重试或登录后再解析',
              _ => '无法解析该作品，请检查链接后重试',
            }),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () => setState(_resolve),
                child: const Text('重试解析'),
              ),
            ),
          ] else ...[
            Text(
              _signingIn
                  ? '请在抖音网页中完成登录…'
                  : _readingWork
                  ? '正在读取抖音作品页并等待视频地址…'
                  : '正在展开抖音分享短链…',
            ),
            const SizedBox(height: 12),
            const LinearProgressIndicator(),
          ],
        ],
      );
    },
  );
}
