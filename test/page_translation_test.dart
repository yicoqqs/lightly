import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clear_download/browser_home.dart';
import 'package:clear_download/browser_settings.dart';
import 'package:clear_download/page_translation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _browser = MethodChannel('clear_download/browser');

class _LoopbackHttp extends HttpOverrides {}

void main() {
  testWidgets(
    'local batches handle renderer cache hits and release pending work on stop',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      final asset = File('assets/page_translation.js').readAsBytesSync();
      final requests = <List<String>>[];
      final writes = <String>[];
      var current = true;
      var finished = false;
      var polls = 0;
      var changes = 0;
      messenger.setMockMessageHandler(
        'flutter/assets',
        (_) async => ByteData.sublistView(asset),
      );
      messenger.setMockMethodCallHandler(_browser, (call) async {
        final script = (call.arguments as Map)['script'] as String;
        if (script.contains('?.collectLocal(')) {
          return '{"batch":[],"more":true}';
        }
        if (script.contains('?.applyLocal("test-token",[])')) {
          return ++polls == 1
              ? '{"batch":[[0,"First",["link phrase"]],[1,"Repeated"],[2,"Repeated"]]}'
              : '{"changed":6,"batch":[[93,"Next"]],"more":true}';
        }
        if (script.contains('?.applyLocal(')) {
          writes.add(script);
          return writes.length == 1
              ? '{"changed":3,"batch":[],"more":true}'
              : '{"changed":1,"batch":[[3,"Later"]]}';
        }
        finished = script.contains('?.finishLocal(');
        return 'true';
      });
      addTearDown(() {
        rootBundle.evict('assets/page_translation.js');
        messenger.setMockMessageHandler('flutter/assets', null);
        messenger.setMockMethodCallHandler(_browser, null);
      });
      final translation = PageTranslation(_browser).translateLocally(
        0,
        'test-token',
        translateBatch: (batch) async {
          requests.add(batch);
          return [for (final text in batch) '译 $text'];
        },
        onApplied: () {
          if (++changes == 3) current = false;
        },
        isCurrent: () => current,
        hasPage: () => true,
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
      await translation;

      expect(requests, [
        ['First', 'link phrase', 'Repeated'],
        ['Next'],
      ]);
      expect(
        writes.first,
        contains('[[0,"译 First",["译 link phrase"]],[1,"译 Repeated"],[2,"译 Repeated"]]'),
      );
      expect(writes.last, contains('[[93,"译 Next"]]'));
      expect(changes, 3);
      expect(polls, 2);
      expect(finished, isTrue);
    },
  );

  testWidgets('a page fully restored from cached translations succeeds', (
    tester,
  ) async {
    final messenger = tester.binding.defaultBinaryMessenger;
    final asset = File('assets/page_translation.js').readAsBytesSync();
    final calls = <String>[];
    var visibleChanges = 0;
    messenger.setMockMessageHandler(
      'flutter/assets',
      (_) async => ByteData.sublistView(asset),
    );
    messenger.setMockMethodCallHandler(_browser, (call) async {
      final script = (call.arguments as Map)['script'] as String;
      calls.add(script);
      return calls.length == 1
          ? '{"changed":4,"batch":[],"more":true}'
          : '{"changed":8,"batch":[],"more":false}';
    });
    addTearDown(() {
      rootBundle.evict('assets/page_translation.js');
      messenger.setMockMessageHandler('flutter/assets', null);
      messenger.setMockMethodCallHandler(_browser, null);
    });

    final translation = PageTranslation(_browser).translateLocally(
      0,
      'restore-token',
      translateBatch: (_) async => fail('Cached page should skip inference'),
      onApplied: () => visibleChanges++,
      isCurrent: () => true,
      hasPage: () => true,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    await translation;

    expect(calls, hasLength(2));
    expect(calls.last, contains('?.applyLocal("restore-token",[])'));
    expect(visibleChanges, 2);
  });

  test(
    'LibreTranslate receives batched plain text in the chosen language',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final calls = <Map<String, dynamic>>[];
      server.listen((request) async {
        final body =
            jsonDecode(await utf8.decoder.bind(request).join())
                as Map<String, dynamic>;
        calls.add(body);
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'translatedText': [
              for (final text in body['q'] as List) '译文 $text',
            ],
          }),
        );
        await request.response.close();
      });

      final texts = List.generate(33, (index) => 'Text $index')..add('Text 0');
      final endpoint = translationEndpoint('http://127.0.0.1:${server.port}')!;
      expect(endpoint.path, '/translate');
      final output = await HttpOverrides.runWithHttpOverrides(
        () => PageTranslation(_browser).translate(texts, (
          endpoint: endpoint,
          target: 'zh',
          apiKey: 'fixture-key',
        ), isCurrent: () => true),
        _LoopbackHttp(),
      );
      expect(output, [for (final text in texts) '译文 $text']);
      expect(calls.map((body) => (body['q'] as List).length), [32, 1]);
      for (final body in calls) {
        expect(
          body.keys,
          unorderedEquals(['q', 'source', 'target', 'format', 'api_key']),
        );
        expect(body['source'], 'auto');
        expect(body['target'], 'zh');
        expect(body['format'], 'text');
        expect(body['api_key'], 'fixture-key');
      }
    },
  );

  testWidgets(
    'translation appears beside the bookmark and gets the active page',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync(
        'lightly-translation-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final messenger = tester.binding.defaultBinaryMessenger;
      final evaluations = <MethodCall>[];
      final changeWaits = <Completer<String>>[];
      final comparisonStates = <bool>[];
      const paragraphOriginal = 'Wait for 15 seconds before restarting the app.';
      const paragraphTranslation = '等待 15 分钟后重新启动应用程序。';
      Completer<String>? pendingCollection;
      var localEngineRequested = false;
      var watchForChanges = false;
      final script = File('assets/page_translation.js').readAsBytesSync();
      messenger.setMockMethodCallHandler(_browser, (call) async {
        if (call.method == 'setTranslationComparison') {
          comparisonStates.add(call.arguments['enabled'] as bool);
          return null;
        }
        if (call.method == 'comparePageTranslation') {
          expect(call.arguments['id'], 0);
          expect(call.arguments['script'], contains('?.compareLocalParagraph('));
          return jsonEncode({
            'original': paragraphOriginal,
            'translation': paragraphTranslation,
          });
        }
        if (call.method == 'evaluatePageTranslation') {
          final expression = (call.arguments as Map)['script'].toString();
          if (expression.contains('?.detectLocalLanguage(')) return '"english"';
          evaluations.add(call);
          if (expression.contains('?.finishLocal(')) {
            return 'true';
          }
          if (watchForChanges) {
            if (expression.contains('?.restore(')) {
              changeWaits.last.complete('null');
              return 'true';
            }
            if (expression.contains('?.resumeLocal(')) {
              return '{"changed":1,"batch":[],"watching":true}';
            }
            return '{"batch":[],"watching":true}';
          }
          if (pendingCollection != null) return pendingCollection!.future;
          return Platform.isWindows ? '{"batch":[]}' : '{"texts":[]}';
        }
        if (call.method == 'waitPageTranslation') {
          expect(call.arguments['script'], contains('Promise.resolve('));
          expect(call.arguments['script'], contains('?.waitLocal('));
          final pending = Completer<String>();
          changeWaits.add(pending);
          return pending.future;
        }
        if (call.method == 'evaluateBergamot') localEngineRequested = true;
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_browser, null));
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: Scaffold(
            body: BrowserHome(
              downloads: null,
              bookmarksFile: File('${directory.path}/bookmarks.json'),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final translate = find.byTooltip('翻译此页');
      final translateButton = find.byWidgetPredicate(
        (widget) => widget is IconButton && widget.tooltip == '翻译此页',
      );
      expect(tester.widget<IconButton>(translateButton).onPressed, isNull);
      final address = find.byType(TextField).first;
      const url = 'https://example.test/translation';
      await tester.enterText(address, url);
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pumpAndSettle();
      await messenger.handlePlatformMessage(
        _browser.name,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('state', {
            'id': 0,
            'url': url,
            'title': 'Translation fixture',
            'loading': false,
          }),
        ),
        (_) {},
      );
      await tester.pumpAndSettle();
      expect(
        tester.getCenter(translate).dx,
        lessThan(tester.getCenter(find.byTooltip('收藏此页 (Ctrl+D)')).dx),
      );
      messenger.setMockMessageHandler(
        'flutter/assets',
        (message) async =>
            const StringCodec().decodeMessage(message) ==
                'assets/page_translation.js'
            ? ByteData.sublistView(script)
            : null,
      );
      addTearDown(() {
        rootBundle.evict('assets/page_translation.js');
        messenger.setMockMessageHandler('flutter/assets', null);
      });
      await tester.tap(translate);
      await tester.pumpAndSettle();
      if (Platform.isWindows) {
        expect(find.text('LibreTranslate 服务地址'), findsNothing);
      } else {
        expect(find.text('简体中文'), findsOneWidget);
        expect(find.text('LibreTranslate 服务地址'), findsOneWidget);
        await tester.enterText(
          find.byType(TextFormField).first,
          'http://127.0.0.1:8080',
        );
        await tester.tap(find.widgetWithText(FilledButton, '翻译'));
        await tester.pumpAndSettle();
      }
      expect(evaluations, hasLength(1));
      expect(evaluations.single.arguments['id'], 0);
      if (Platform.isWindows) {
        expect(
          evaluations.single.arguments['script'],
          contains('.collectLocal('),
        );
      } else {
        expect(evaluations.single.arguments['script'], contains('.collect('));
      }
      expect(find.text('当前页面没有可翻译的文字。'), findsOneWidget);

      if (Platform.isWindows) {
        pendingCollection = Completer<String>();
        await tester.tap(translate);
        await tester.pump();
        await tester.tap(find.byTooltip('停止翻译'));
        pendingCollection!.complete('{"batch":[[0,"An English paragraph."]]}');
        await tester.pumpAndSettle();
        expect(translate, findsOneWidget);
        expect(localEngineRequested, isFalse);

        watchForChanges = true;
        await tester.tap(translate);
        await tester.pumpAndSettle();
        expect(find.byTooltip('显示原文'), findsOneWidget);
        expect(changeWaits, hasLength(1));

        for (final loading in [true, false]) {
          await messenger.handlePlatformMessage(
            _browser.name,
            const StandardMethodCodec().encodeMethodCall(
              MethodCall('state', {
                'id': 0,
                'url': '$url#second-panel',
                'title': 'Translation fixture',
                'loading': loading,
              }),
            ),
            (_) {},
          );
        }
        await tester.pumpAndSettle();
        expect(find.byTooltip('显示原文'), findsOneWidget);
        changeWaits.single.complete('true');
        await tester.pumpAndSettle();
        expect(evaluations.last.arguments['script'], contains('?.resumeLocal('));
        expect(changeWaits, hasLength(2));
        expect(comparisonStates, [true]);

        final comparison = messenger.handlePlatformMessage(
          _browser.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('showTranslationComparison', 0),
          ),
          (_) {},
        );
        await tester.pumpAndSettle();
        expect(find.text('段落对照'), findsOneWidget);
        expect(find.text('请核对以下数值或版本号'), findsOneWidget);
        expect(find.text('15 seconds'), findsOneWidget);
        for (final text in [paragraphOriginal, paragraphTranslation]) {
          expect(find.byWidgetPredicate((widget) =>
              widget is SelectableText && widget.data == text), findsOneWidget);
        }
        await tester.tap(find.widgetWithText(TextButton, '关闭'));
        await tester.pumpAndSettle();
        await comparison;
        expect(find.byTooltip('显示原文'), findsOneWidget);

        await tester.tap(find.byTooltip('显示原文'));
        await tester.pumpAndSettle();
        expect(translate, findsOneWidget);
        expect(changeWaits, hasLength(2));
        expect(comparisonStates, [true, false]);

        await tester.tap(translate);
        await tester.pumpAndSettle();
        expect(changeWaits, hasLength(3));
        final oldWait = changeWaits.last;
        final callsBeforeNavigation = evaluations.length;
        await messenger.handlePlatformMessage(
          _browser.name,
          const StandardMethodCodec().encodeMethodCall(
            const MethodCall('tabDocumentChanged', 0),
          ),
          (_) {},
        );
        oldWait.complete('true');
        await tester.pump();
        expect(evaluations.skip(callsBeforeNavigation).where((call) =>
            call.arguments['script'].toString().contains('?.resumeLocal(')), isEmpty);
        expect(translate, findsOneWidget);
      }
    },
  );

  testWidgets(
    'automatic translation checks the language of pages on remembered hosts',
    (tester) async {
      final directory = Directory.systemTemp.createTempSync('lightly-translation-sites-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final settings = File('${directory.path}/browser-settings.json');
      final bookmarks = File('${directory.path}/bookmarks.json');
      final messenger = tester.binding.defaultBinaryMessenger;
      final asset = File('assets/page_translation.js').readAsBytesSync();
      final collections = <String>[];
      final languageChecks = <String>[];
      var unavailable = true;
      messenger.setMockMessageHandler('flutter/assets', (message) async =>
          const StringCodec().decodeMessage(message) == 'assets/page_translation.js'
          ? ByteData.sublistView(asset)
          : null);
      messenger.setMockMethodCallHandler(_browser, (call) async {
        if (call.method == 'waitPageTranslation') return 'null';
        if (call.method != 'evaluatePageTranslation') return null;
        final script = call.arguments['script'] as String;
        if (script.contains('?.detectLocalLanguage(')) {
          final check = script.substring(script.lastIndexOf('?.detectLocalLanguage('));
          languageChecks.add(check);
          return check.contains('/chinese') ? '"other"' : '"english"';
        }
        if (script.contains('?.collectLocal(')) {
          collections.add(script.substring(script.lastIndexOf('?.collectLocal(')));
          if (unavailable) {
            unavailable = false;
            return null;
          }
          return '{"batch":[],"watching":true}';
        }
        return 'true';
      });
      addTearDown(() {
        rootBundle.evict('assets/page_translation.js');
        messenger.setMockMessageHandler('flutter/assets', null);
        messenger.setMockMethodCallHandler(_browser, null);
      });

      Future<void> mountBrowser() async {
        await tester.pumpWidget(MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: Scaffold(body: BrowserHome(downloads: null, bookmarksFile: bookmarks)),
        ));
        await tester.pumpAndSettle();
      }

      Future<void> navigate(String url) async {
        await tester.enterText(find.byType(TextField).first, url);
        await tester.testTextInput.receiveAction(TextInputAction.go);
        await tester.pumpAndSettle();
      }

      Future<void> send(MethodCall call) => messenger.handlePlatformMessage(
        _browser.name,
        const StandardMethodCodec().encodeMethodCall(call),
        (_) {},
      );

      Future<void> state(String url, {bool loading = true, bool settle = true}) async {
        await send(MethodCall('state', {
          'id': 0,
          'url': url,
          'title': 'Translation fixture',
          'loading': loading,
        }));
        if (settle) {
          await tester.pumpAndSettle();
        } else {
          await tester.pump();
        }
      }

      const first = 'https://example.test/first';
      const second = 'http://example.test:8080/second';
      final translate = find.byTooltip('翻译此页');
      final original = find.byTooltip('显示原文');
      await mountBrowser();
      await navigate(first);
      await tester.tap(translate);
      await tester.pumpAndSettle();
      expect(collections, isEmpty);
      expect(BrowserPreferences.load(settings).autoTranslateHosts, {'example.test'});

      // The first request can race the renderer's isolated world at commit.
      await state(first, settle: false);
      expect(collections, hasLength(1));
      await state(first);
      expect(collections, hasLength(2));
      expect(collections.last, contains(',"$first")'));
      expect(languageChecks, isEmpty);
      expect(original, findsOneWidget);
      await tester.tap(original);
      await tester.pumpAndSettle();
      await state(first, loading: false);
      expect(collections, hasLength(2));
      expect(translate, findsOneWidget);

      await tester.pumpWidget(const SizedBox());
      await mountBrowser();
      await navigate(second);
      await state(second);
      expect(collections, hasLength(3));
      expect(collections.last, contains(',"$second")'));
      expect(languageChecks.single, contains(second));
      expect(original, findsOneWidget);

      // A reload commits a new document even when the address stays the same.
      await send(const MethodCall('tabDocumentChanged', 0));
      await state(second);
      expect(collections, hasLength(4));
      expect(original, findsOneWidget);

      const subdomain = 'https://other.example.test/third';
      await navigate(subdomain);
      await state(subdomain);
      expect(collections, hasLength(4));
      expect(translate, findsOneWidget);

      const chinese = 'https://example.test/chinese';
      await navigate(chinese);
      await state(chinese, loading: false);
      expect(languageChecks.last, contains(chinese));
      expect(collections, hasLength(4));
      await tester.tap(translate);
      await tester.pumpAndSettle();
      expect(collections, hasLength(5));
      expect(collections.last, contains(chinese));
      expect(original, findsOneWidget);

      await navigate(second);
      await state(second);
      expect(collections, hasLength(6));
      await tester.tap(find.byTooltip('浏览器菜单'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('关闭此域名的自动翻译'));
      await tester.pumpAndSettle();
      expect(BrowserPreferences.load(settings).autoTranslateHosts, isEmpty);
      expect(original, findsOneWidget);
      await navigate(first);
      await state(first);
      expect(collections, hasLength(6));
      expect(translate, findsOneWidget);
    },
    skip: !Platform.isWindows,
  );
}
