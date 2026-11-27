import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'bilibili_video.dart';
import 'download_engine.dart';
import 'transfer_format.dart';

import 'video_download_dialog.dart';

class BilibiliVideoDialog extends StatefulWidget {
  const BilibiliVideoDialog({
    super.key,
    required this.link,
    required this.engine,
    this.useBrowserSession = false,
    this.forCasting = false,
  });

  final BilibiliLink link;
  final DownloadEngine? engine;
  final bool useBrowserSession;
  final bool forCasting;

  @override
  State<BilibiliVideoDialog> createState() => _BilibiliVideoDialogState();
}

class _BilibiliVideoDialogState extends State<BilibiliVideoDialog> {
  BilibiliClient _client = BilibiliClient();
  late Future<BilibiliVideo> _inspection;
  Future<BilibiliMedia>? _media;
  int _selected = 0;
  int? _quality;
  Map<int, String> _qualities = {};
  String? _nickname;
  String? _authError;
  bool _authBusy = true;

  @override
  void initState() {
    super.initState();
    _inspection = _restoreAccount();
  }

  Future<BilibiliVideo> _restoreAccount() async {
    if (Platform.isAndroid) {
      try {
        final cookie = await const MethodChannel('clear_download/quark_login')
            .invokeMethod<String>('bilibiliWebSession');
        if (cookie != null && mounted) {
          final candidate = BilibiliClient(cookie: cookie);
          try {
            final nickname = await candidate.accountName();
            if (mounted) {
              _client.close();
              _client = candidate;
              _nickname = nickname;
            } else {
              candidate.close();
            }
          } catch (_) {
            candidate.close();
          }
        }
      } on PlatformException {
        // A missing web session does not prevent inspecting public videos.
      }
    }
    if (Platform.isWindows || Platform.isMacOS) {
      if (widget.useBrowserSession) {
        BilibiliClient? browserClient;
        var restored = false;
        try {
          final cookie = await const MethodChannel('clear_download/browser')
              .invokeMethod<String>('bilibiliBrowserSession', {'id': -1})
              .timeout(const Duration(seconds: 3));
          if (cookie != null && mounted) {
            browserClient = BilibiliClient(cookie: cookie);
            final nickname = await browserClient.accountName();
            if (mounted) {
              _client.close();
              _client = browserClient;
              browserClient = null;
              _nickname = nickname;
              restored = true;
            }
          }
        } catch (_) {
          // Fall back to the account saved by the download dialog.
        } finally {
          browserClient?.close();
        }
        if (restored) {
          setState(() => _authBusy = false);
          return _inspect();
        }
      }
      if (!mounted) throw StateError('B 站解析窗口已关闭');
      try {
        final saved = await widget.engine?.bilibiliSession();
        if (saved != null && mounted) {
          _client.close();
          _client = BilibiliClient(cookie: saved.cookie);
          _nickname = saved.nickname;
        }
      } catch (_) {
        // Public video parsing remains available if the account cannot load.
      }
    }
    if (mounted) setState(() => _authBusy = false);
    return _inspect();
  }

  Future<BilibiliVideo> _inspect() {
    final client = _client;
    return client.inspect(widget.link).then((video) {
      if (mounted && identical(client, _client)) {
        _select(video, video.initialPart);
      }
      return video;
    });
  }

  void _changeSession(String? nickname, BilibiliClient client) {
    _client.close();
    _client = client;
    _nickname = nickname;
    _qualities = {};
    _quality = null;
    _media = null;
    _inspection = _inspect();
  }

  Future<void> _signIn() async {
    setState(() {
      _authBusy = true;
      _authError = null;
    });
    BilibiliClient? signedIn;
    try {
      final cookie = await const MethodChannel(
        'clear_download/quark_login',
      ).invokeMethod<String>('openBilibili');
      if (!mounted || cookie == null) return;
      signedIn = BilibiliClient(cookie: cookie);
      final nickname = await signedIn.accountName();
      if (Platform.isWindows || Platform.isMacOS) {
        await widget.engine?.saveBilibiliSession(nickname, cookie);
      }
      if (!mounted) return;
      setState(() => _changeSession(nickname, signedIn!));
      signedIn = null;
    } catch (error) {
      if (mounted) {
        setState(
          () => _authError = error is FormatException
              ? error.message
              : '无法登录或保存 B 站账号，请重试',
        );
      }
    } finally {
      signedIn?.close();
      if (mounted) setState(() => _authBusy = false);
    }
  }

  Future<void> _signOut() async {
    setState(() {
      _authBusy = true;
      _authError = null;
    });
    try {
      if (Platform.isAndroid) {
        await const MethodChannel('clear_download/quark_login')
            .invokeMethod<void>('clearBilibiliWebSession');
      } else {
        await widget.engine?.clearBilibiliSession();
      }
      if (mounted) setState(() => _changeSession(null, BilibiliClient()));
    } catch (_) {
      if (mounted) setState(() => _authError = '无法清除 B 站登录会话');
    } finally {
      if (mounted) setState(() => _authBusy = false);
    }
  }

  void _select(BilibiliVideo video, int index, {int? quality}) {
    _selected = index;
    _quality = quality;
    if (quality == null) _qualities = {};
    final request = _client.media(
      video,
      video.parts[index],
      quality: quality,
      progressiveOnly: widget.forCasting || Platform.isAndroid,
    );
    _media = request;
    request.then<void>((media) {
      if (!mounted || !identical(_media, request)) return;
      setState(() {
        _qualities = {..._qualities, ...media.qualities};
        _quality = media.qualityCode;
      });
    }, onError: (Object _) {});
  }

  @override
  void dispose() {
    _client.close();
    super.dispose();
  }

  String _error(Object? error) =>
      error is FormatException ? error.message : '无法连接 B 站或读取作品数据，请稍后重试';

  @override
  Widget build(BuildContext context) => FutureBuilder<BilibiliVideo>(
    future: _inspection,
    builder: (context, inspection) {
      final video = inspection.connectionState == ConnectionState.done
          ? inspection.data
          : null;
      return FutureBuilder<BilibiliMedia>(
        future: _media,
        builder: (context, media) {
          final resolved = media.connectionState == ConnectionState.done
              ? media.data
              : null;
          final part = video?.parts[_selected];
          return VideoDownloadDialog(
            site: 'B 站',
            forCasting: widget.forCasting,
            selection: video == null || resolved == null || _authBusy
                ? null
                : (
                    url: resolved.url,
                    audioUrl: resolved.audioUrl,
                    title: video.parts.length > 1
                        ? '${video.title} - P${part!.index} ${part.title}'
                        : video.title,
                  ),
            children: [
              if (Platform.isWindows || Platform.isAndroid || Platform.isMacOS) ...[
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (_nickname case final nickname?) Text(nickname),
                    TextButton(
                      onPressed: _authBusy ? null : _signIn,
                      child: Text(_nickname == null ? '登录 B 站获取高清' : '重新登录'),
                    ),
                    if (_nickname != null)
                      TextButton(
                        onPressed: _authBusy ? null : _signOut,
                        child: const Text('退出登录'),
                      ),
                  ],
                ),
                if (_authError case final error?) Text(error),
              ],
              if (inspection.hasError)
                Text(_error(inspection.error))
              else if (video == null) ...[
                const Text('正在读取 B 站作品…'),
                const SizedBox(height: 12),
                const LinearProgressIndicator(),
              ] else ...[
                VideoWorkInfo(title: video.title, author: video.author),
                if (video.parts.length > 1) ...[
                  const SizedBox(height: 16),
                  DropdownButtonFormField<int>(
                    initialValue: _selected,
                    isExpanded: true,
                    decoration: const InputDecoration(labelText: '分 P'),
                    items: [
                      for (final (index, part) in video.parts.indexed)
                        DropdownMenuItem(
                          value: index,
                          child: Text(
                            'P${part.index} ${part.title}',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (index) {
                      if (index != null) {
                        setState(() => _select(video, index));
                      }
                    },
                  ),
                ],
                const SizedBox(height: 16),
                if (_qualities.isNotEmpty) ...[
                  VideoQualityField(
                    key: ValueKey(_selected),
                    value: _quality,
                    options: _qualities,
                    onChanged: (code) => setState(
                      () => _select(video, _selected, quality: code),
                    ),
                  ),
                  const SizedBox(height: 12),
                ],
                if (media.connectionState != ConnectionState.done) ...[
                  const Text('正在获取当前分 P 的视频地址…'),
                  const SizedBox(height: 12),
                  const LinearProgressIndicator(),
                ] else if (resolved != null) ...[
                  if (widget.forCasting)
                    const Text('投屏使用音视频合一的码流，清晰度以 B 站返回为准'),
                  if (resolved.audioUrl != null)
                    const Text('音视频分轨，下载后自动合成 MP4'),
                  if (resolved.size > 0)
                    Text('文件大小 ${formatTransferBytes(resolved.size)}'),
                ] else
                  Text(_error(media.error)),
              ],
            ],
          );
        },
      );
    },
  );
}
