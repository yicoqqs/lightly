import 'dart:io';

import 'package:clear_download/direct_download.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Windows CEF and Dart intercept the same direct download suffixes', () {
    // Both handlers run before navigation. Check their actual declarations so
    // changing one side cannot silently introduce an extra blank tab.
    final cef = File('windows/runner/cef_browser.cpp').readAsStringSync();
    final cefList = RegExp(
      r'bool\s+DownloadFileLink\s*\(.*?\bsuffix\s*:\s*\{([^}]*)\}',
      dotAll: true,
    ).firstMatch(cef);
    expect(cefList, isNotNull, reason: 'Check the CEF DownloadFileLink loop');

    final cefSuffixes = RegExp(
      r'"([^"]+)"',
    ).allMatches(cefList!.group(1)!).map((match) => match.group(1)!).toSet();
    expect(cefSuffixes, isNotEmpty);
    expect(directDownloadExtensions, unorderedEquals(cefSuffixes));
    for (final suffix in cefSuffixes) {
      final name = 'file ${suffix.toUpperCase()}';
      expect(
        downloadLinkFilename(Uri.https('example.test', '/$name', {'x': '1'})),
        name,
      );
    }
    expect(
      downloadLinkFilename(Uri.parse('https://example.test/a.zip/index')),
      isNull,
    );
  });

  test(
    'address bar checks redirects, HTML and servers refusing HEAD',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      Uri link(String name) =>
          Uri.http('127.0.0.1:${server.port}', '/$name.zip');
      server.listen((request) async {
        expect(request.method, 'HEAD');
        final response = request.response;
        switch (request.uri.path) {
          case '/redirect.zip':
            await response.redirect(link('binary'));
            return;
          case '/refuse.zip':
            response.statusCode = HttpStatus.methodNotAllowed;
          case '/page.zip':
            response.headers.contentType = ContentType.html;
          case '/file.zip':
            response.headers.set(
              'content-disposition',
              'attachment; filename="file.zip"',
            );
          default:
            response.headers.contentType = ContentType.binary;
        }
        await response.close();
      });
      for (final name in ['file', 'binary', 'redirect']) {
        expect(await isDirectAttachment(link(name)), isTrue, reason: name);
      }
      for (final name in ['page', 'refuse']) {
        expect(await isDirectAttachment(link(name)), isFalse, reason: name);
      }
    },
  );
}
