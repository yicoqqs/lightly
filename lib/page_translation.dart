import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'floating_dialog.dart';
import 'page_translation_values.dart';

class PageTranslationException implements Exception {
  const PageTranslationException(this.message);

  final String message;
}

class PageTranslationDocumentUnavailable extends PageTranslationException {
  const PageTranslationDocumentUnavailable() : super('当前网页暂时无法翻译。');
}

typedef PageTranslationOptions = ({Uri endpoint, String target, String apiKey});
typedef PageTranslationComparison = ({String original, String translation});

String? pageTranslationHost(String url) {
  final uri = Uri.tryParse(url);
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    return null;
  }
  final host = uri.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  return host.isEmpty ? null : host;
}

Uri? translationEndpoint(String input) {
  final uri = Uri.tryParse(input.trim());
  if (uri == null ||
      uri.host.isEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      uri.userInfo.isNotEmpty) {
    return null;
  }
  final loopback = const {'localhost', '127.0.0.1', '::1'}.contains(uri.host);
  if (uri.scheme != 'https' && !(uri.scheme == 'http' && loopback)) return null;
  final path = uri.path.replaceFirst(RegExp(r'/+$'), '');
  return uri.replace(
    path: path.endsWith('/translate') ? path : '$path/translate',
  );
}

class PageTranslation {
  PageTranslation(this._browser);

  static const languages = {
    'zh': '简体中文',
    'en': '英语',
    'ja': '日语',
    'ko': '韩语',
    'fr': '法语',
    'de': '德语',
    'es': '西班牙语',
    'ru': '俄语',
  };

  static const _batchCharacters = 4000;
  static const _timeout = Duration(seconds: 15);
  final MethodChannel _browser;
  String? _script;

  Future<List<String>> collect(int tabId, String token) async {
    final page = await _run(tabId, 'collect', [token], initialize: true);
    if (page is Map && page['tooLong'] == true) {
      throw const PageTranslationException('网页文字太多，超出本次翻译上限。');
    }
    final texts = page is Map ? page['texts'] : null;
    if (texts is! List ||
        texts.isEmpty ||
        texts.any((text) => text is! String)) {
      throw const PageTranslationException('当前页面没有可翻译的文字。');
    }
    return texts.cast<String>();
  }

  Future<bool> apply(int tabId, String token, List<String> translations) async {
    final changed = await _run(tabId, 'apply', [token, translations]);
    return changed is int && changed > 0;
  }

  Future<void> restore(int tabId, String token) =>
      _run(tabId, 'restore', [token]);

  Future<bool?> waitForLocalChange(int tabId, String token) async =>
      await _run(tabId, 'waitLocal', [token], awaitResult: true) as bool?;

  Future<PageTranslationComparison?> compareParagraph(
    int tabId,
    String token,
  ) async {
    final result = await _run(
      tabId,
      'compareLocalParagraph',
      [token],
      method: 'comparePageTranslation',
    );
    if (result case {
      'original': final String original,
      'translation': final String translation,
    }
        when original.isNotEmpty && translation.isNotEmpty) {
      return (original: original, translation: translation);
    }
    return null;
  }

  Future<String?> detectLocalLanguage(
    int tabId,
    String expectedUrl, {
    required bool Function() isCurrent,
  }) async {
    final language = await _run(
      tabId,
      'detectLocalLanguage',
      [expectedUrl],
      initialize: true,
      isCurrent: isCurrent,
    );
    return language is String ? language : null;
  }

  Future<Object?> _run(
    int tabId,
    String action,
    List<Object> args, {
    bool initialize = false,
    bool awaitResult = false,
    bool Function()? isCurrent,
    String? method,
  }) async {
    final String engine;
    if (initialize) {
      final script = _script ??= await rootBundle.loadString(
        'assets/page_translation.js',
      );
      engine = '(globalThis.__lightlyPageTranslation ??= $script)';
    } else {
      engine = 'globalThis.__lightlyPageTranslation';
    }
    if (isCurrent?.call() == false) return null;
    final arguments = args.map(jsonEncode).join(',');
    final expression = '$engine?.$action($arguments) ?? null';
    final code = awaitResult
        ? 'Promise.resolve($expression).then(JSON.stringify)'
        : 'JSON.stringify($expression)';
    final result = await _browser
        .invokeMethod<String>(
          method ??
              (awaitResult ? 'waitPageTranslation' : 'evaluatePageTranslation'),
          {'id': tabId, 'script': code},
        )
        .timeout(_timeout);
    if (result == null) {
      throw const PageTranslationDocumentUnavailable();
    }
    return jsonDecode(result);
  }

  Future<List<String>> translate(
    List<String> texts,
    PageTranslationOptions options, {
    required bool Function() isCurrent,
  }) async {
    final segments = {
      for (final text in texts.toSet()) text: _segments(text).toList(),
    };
    final pending = segments.values.expand((parts) => parts).toSet();
    final translated = <String, String>{};
    final client = HttpClient()..connectionTimeout = _timeout;
    final batch = <String>[];
    var length = 0;

    Future<void> sendBatch() async {
      if (!isCurrent()) throw const PageTranslationException('网页已更换。');
      final result = await _request(client, options, batch).timeout(_timeout);
      for (final (index, text) in batch.indexed) {
        translated[text] = result[index];
      }
      batch.clear();
      length = 0;
    }

    try {
      for (final text in pending) {
        if (batch.length == 32 || length + text.length > _batchCharacters) {
          await sendBatch();
        }
        batch.add(text);
        length += text.length;
      }
      if (batch.isNotEmpty) await sendBatch();
      return [
        for (final text in texts)
          segments[text]!.map((part) => translated[part]!).join(' '),
      ];
    } finally {
      client.close(force: true);
    }
  }

  Future<bool> translateLocally(
    int tabId,
    String token, {
    required Future<List<String>> Function(List<String>) translateBatch,
    required void Function() onApplied,
    required bool Function() isCurrent,
    required bool Function() hasPage,
    bool resume = false,
    String? expectedUrl,
  }) async {
    var needsCleanup = true;
    var handledText = false;
    try {
      var response = await _run(
        tabId,
        resume ? 'resumeLocal' : 'collectLocal',
        [token, if (!resume && expectedUrl != null) expectedUrl],
        initialize: !resume,
        isCurrent: isCurrent,
      );
      if (response == null && !resume && isCurrent()) {
        throw const PageTranslationDocumentUnavailable();
      }
      for (;;) {
        final changed = response is Map ? response['changed'] : null;
        if (changed is int && changed > 0) {
          handledText = true;
          onApplied();
        }
        final batch = _localBatch(response);
        final more = response is Map && response['more'] == true;
        final watching = response is Map && response['watching'] == true;
        needsCleanup = batch.isNotEmpty || more || watching;
        if (!isCurrent()) return false;
        if (batch.isEmpty) {
          if (!more) {
            if (!handledText && !watching && !resume) {
              throw const PageTranslationException('当前页面没有可翻译的文字。');
            }
            needsCleanup = false;
            return watching;
          }
          await Future<void>.delayed(const Duration(milliseconds: 16));
          if (!isCurrent()) return false;
          response = await _run(tabId, 'applyLocal', [token, const []]);
          continue;
        }

        final pending = <String>{
          for (final item in batch) ...[item.text, ...item.anchors],
        }.toList();
        final result = await translateBatch(pending);
        final translated = Map.fromIterables(pending, result);
        if (!isCurrent()) return false;
        response = await _run(tabId, 'applyLocal', [
          token,
          [
            for (final item in batch)
              [
                item.index,
                translated[item.text]!,
                if (item.anchors.isNotEmpty)
                  [for (final anchor in item.anchors) translated[anchor]!],
              ],
          ],
        ]);
        handledText = true;
      }
    } finally {
      if (needsCleanup && hasPage()) {
        try {
          await _run(tabId, 'finishLocal', [token]);
        } on Exception {
          // The tab can disappear while the renderer is finishing the batch.
        }
      }
    }
  }

  List<({int index, String text, List<String> anchors})> _localBatch(
    Object? response,
  ) {
    final rows = response is Map ? response['batch'] : null;
    if (rows is! List) return [];
    return [
      for (final row in rows)
        if (row case [
          int index,
          String text,
          List anchors,
        ] when anchors.every((anchor) => anchor is String))
          (index: index, text: text, anchors: anchors.cast<String>())
        else if (row case [int index, String text])
          (index: index, text: text, anchors: const <String>[]),
    ];
  }

  Iterable<String> _segments(String text) sync* {
    const limit = _batchCharacters;
    while (text.length > limit) {
      final space = text.lastIndexOf(RegExp(r'\s'), limit - 1);
      var end = space >= limit ~/ 2 ? space : limit;
      final last = text.codeUnitAt(end - 1);
      if (last >= 0xD800 && last <= 0xDBFF) end--;
      yield text.substring(0, end);
      text = text.substring(end).trimLeft();
    }
    if (text.isNotEmpty) yield text;
  }

  Future<List<String>> _request(
    HttpClient client,
    PageTranslationOptions options,
    List<String> batch,
  ) async {
    final request = await client.postUrl(options.endpoint);
    request.followRedirects = false;
    request.headers.contentType = ContentType.json;
    final body = utf8.encode(
      jsonEncode({
        'q': batch,
        'source': 'auto',
        'target': options.target,
        'format': 'text',
        if (options.apiKey.isNotEmpty) 'api_key': options.apiKey,
      }),
    );
    request.contentLength = body.length;
    request.add(body);
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) {
      final message = switch (response.statusCode) {
        401 || 403 => '翻译服务拒绝访问，请检查 API 密钥。',
        429 => '翻译服务请求过多，请稍后再试。',
        _ => '翻译服务返回错误（${response.statusCode}）。',
      };
      throw PageTranslationException(message);
    }
    final bytes = <int>[];
    await for (final chunk in response) {
      if (bytes.length + chunk.length > 512 * 1024) {
        throw const PageTranslationException('翻译服务返回的数据过大。');
      }
      bytes.addAll(chunk);
    }
    final data = jsonDecode(utf8.decode(bytes));
    final output = data is Map ? data['translatedText'] : null;
    if (output is String && batch.length == 1 && output.trim().isNotEmpty) {
      return [output];
    }
    if (output is! List ||
        output.length != batch.length ||
        output.any((text) => text is! String || text.trim().isEmpty)) {
      throw const PageTranslationException('翻译服务返回的文字不完整。');
    }
    return output.cast<String>();
  }
}

class PageTranslationComparisonDialog extends StatelessWidget {
  const PageTranslationComparisonDialog({super.key, required this.comparison});

  final PageTranslationComparison comparison;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final heading = theme.textTheme.titleSmall;
    final mismatches = PageTranslationValues(comparison.original)
        .unmatched(comparison.translation);
    return WindowAlertDialog(
      title: const Text('段落对照'),
      scrollable: true,
      content: SizedBox(
        width: 520,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (mismatches.isNotEmpty) ...[
              DecoratedBox(
                decoration: BoxDecoration(
                  color: theme.colorScheme.errorContainer,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Padding(
                  padding: const EdgeInsets.all(12),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '请核对以下数值或版本号',
                        style: heading?.copyWith(
                          color: theme.colorScheme.onErrorContainer,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        mismatches.toSet().join('、'),
                        style: TextStyle(color: theme.colorScheme.onErrorContainer),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 16),
            ],
            Text('原文', style: heading),
            const SizedBox(height: 8),
            SelectableText(comparison.original),
            const Divider(height: 32),
            Text('译文', style: heading),
            const SizedBox(height: 8),
            SelectableText(comparison.translation),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('关闭'),
        ),
      ],
    );
  }
}

class PageTranslationDialog extends StatefulWidget {
  const PageTranslationDialog({super.key, this.previous});

  final PageTranslationOptions? previous;

  @override
  State<PageTranslationDialog> createState() => _PageTranslationDialogState();
}

class _PageTranslationDialogState extends State<PageTranslationDialog> {
  static const _officialHost = 'libretranslate.com';
  final _form = GlobalKey<FormState>();
  late final _address = TextEditingController(
    text:
        widget.previous?.endpoint.toString() ??
        Platform.environment['LIGHTLY_TRANSLATE_URL'] ??
        'https://$_officialHost',
  );
  late final _key = TextEditingController(text: widget.previous?.apiKey);
  late var _target = widget.previous?.target ?? 'zh';

  @override
  void dispose() {
    _address.dispose();
    _key.dispose();
    super.dispose();
  }

  void _translate() {
    if (!_form.currentState!.validate()) return;
    Navigator.of(context).pop<PageTranslationOptions>((
      endpoint: translationEndpoint(_address.text)!,
      target: _target,
      apiKey: _key.text.trim(),
    ));
  }

  @override
  Widget build(BuildContext context) => WindowAlertDialog(
    title: const Text('翻译此页'),
    scrollable: true,
    content: SizedBox(
      width: 360,
      child: Form(
        key: _form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DropdownButtonFormField<String>(
              initialValue: _target,
              decoration: const InputDecoration(labelText: '翻译为'),
              items: [
                for (final language in PageTranslation.languages.entries)
                  DropdownMenuItem(
                    value: language.key,
                    child: Text(language.value),
                  ),
              ],
              onChanged: (value) => setState(() => _target = value ?? 'zh'),
            ),
            const SizedBox(height: 12),
            TextFormField(
              controller: _address,
              decoration: const InputDecoration(
                labelText: 'LibreTranslate 服务地址',
              ),
              keyboardType: TextInputType.url,
              autocorrect: false,
              onChanged: (_) => _key.clear(),
              validator: (value) => translationEndpoint(value ?? '') == null
                  ? '请输入 HTTPS 地址或本机服务地址'
                  : null,
            ),
            const SizedBox(height: 8),
            TextFormField(
              controller: _key,
              decoration: const InputDecoration(labelText: 'API 密钥（服务要求时填写）'),
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              validator: (value) =>
                  translationEndpoint(_address.text)?.host == _officialHost &&
                      (value?.trim().isEmpty ?? true)
                  ? '请填写官方服务的 API 密钥，或改用自建服务'
                  : null,
              onFieldSubmitted: (_) => _translate(),
            ),
            const SizedBox(height: 12),
            const Text('自动检测原文语言。点击翻译后，网页文字会发送给上方的服务。'),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('取消'),
      ),
      FilledButton(onPressed: _translate, child: const Text('翻译')),
    ],
  );
}
