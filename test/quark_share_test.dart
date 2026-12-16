import 'dart:convert';
import 'dart:io';

import 'package:clear_download/cloud_share.dart';
import 'package:clear_download/quark_share.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('reads used and total capacity for the connected account', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final client = QuarkShareClient(
      endpoint: Uri.http('127.0.0.1:${server.port}'),
      cookie: 'fixture=connected',
    );
    addTearDown(() async {
      client.close();
      await server.close(force: true);
    });
    var valid = true;
    server.listen((request) async {
      final response = request.response;
      if (request.uri.path != '/1/clouddrive/member' ||
          request.uri.queryParameters['fetch_subscribe'] != 'true' ||
          request.headers.value('cookie') != 'fixture=connected') {
        response.statusCode = 400;
      }
      response.write(
        jsonEncode({
          'status': response.statusCode,
          'data': {'use_capacity': '1024', 'total_capacity': valid ? 4096 : 0},
        }),
      );
      await response.close();
    });
    expect(await client.quota(), (used: 1024, total: 4096));
    valid = false;
    await expectLater(client.quota(), throwsA(isA<QuarkShareException>()));
  });

  test(
    'lists personal folders with the account session and handles expiry',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final client = QuarkShareClient(
        endpoint: Uri.http('127.0.0.1:${server.port}'),
        cookie: 'fixture=connected',
      );
      addTearDown(() async {
        client.close();
        await server.close(force: true);
      });
      final seen = <(String, String, String?)>[];
      server.listen((request) async {
        final response = request.response;
        final query = request.uri.queryParameters;
        final directory = query['pdir_fid']!;
        final page = query['_page']!;
        seen.add((
          request.uri.path,
          '$directory/$page',
          request.headers.value('cookie'),
        ));
        final files = switch ((directory, page)) {
          ('0', '1') => [
            {'fid': 'folder', 'file_name': '文档', 'dir': true},
          ],
          ('folder', '1') => [
            {'fid': 'file', 'fname': '手册.pdf', 'size': 42},
          ],
          _ => <Map<String, Object>>[],
        };
        response.headers.contentType = ContentType.json;
        if (directory == 'expired') response.statusCode = 401;
        response.write(
          jsonEncode({
            'status': response.statusCode,
            'data': {'list': files},
          }),
        );
        await response.close();
      });

      final root = await client.listCloud();
      expect(root.single.isDirectory, isTrue);
      final files = await client.listCloud(directory: root.single.id);
      expect(files.single.name, '手册.pdf');
      expect(files.single.size, 42);
      await expectLater(
        client.listCloud(directory: 'expired'),
        throwsA(
          isA<QuarkShareException>().having(
            (e) => e.message,
            'message',
            contains('重新连接'),
          ),
        ),
      );
      expect(seen.map((row) => row.$2), [
        '0/1',
        '0/2',
        'folder/1',
        'folder/2',
        'expired/1',
      ]);
      expect(
        seen.every(
          (row) =>
              row.$1 == '/1/clouddrive/file/sort' &&
              row.$3 == 'fixture=connected',
        ),
        isTrue,
      );
    },
  );

  test('opens a share and lists short pages and subdirectories', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final client = QuarkShareClient(
      endpoint: Uri.http('127.0.0.1:${server.port}'),
    );
    addTearDown(() async {
      client.close();
      await server.close(force: true);
    });
    final requests = <(String, String)>[];
    server.listen((request) async {
      final response = request.response;
      response.headers.contentType = ContentType.json;
      if (request.method == 'POST') {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        if (body['pwd_id'] != 'example' || body['passcode'] != 'right') {
          response.write(jsonEncode({'status': 400, 'message': '提取码错误'}));
        } else {
          response.write(
            jsonEncode({
              'status': 200,
              'data': {'stoken': 'token+/', 'title': '测试分享'},
            }),
          );
        }
      } else {
        final query = request.uri.queryParameters;
        final dir = query['pdir_fid']!;
        final page = query['_page']!;
        requests.add((dir, page));
        final rows = switch ((dir, page)) {
          ('0', '1') => [
            {'fid': 'folder', 'file_name': '资料', 'dir': true},
          ],
          ('0', '2') || ('0', '3') => [
            {'fid': 'file', 'file_name': '根目录.txt', 'size': 12},
          ],
          ('folder', '1') => [
            {
              'fid': 'nested',
              'file_name': '子目录.txt',
              'size': '42',
              'share_fid_token': 'nested-token',
            },
          ],
          _ => <Map<String, Object>>[],
        };
        response.write(
          jsonEncode({
            'status': query['stoken'] == 'token+/' ? 200 : 400,
            'data': {'list': rows},
          }),
        );
      }
      await response.close();
    });

    final share = CloudShare.parse('https://pan.quark.cn/s/example?pwd=wrong')!;
    await expectLater(
      client.open(share),
      throwsA(
        isA<QuarkShareException>().having((e) => e.message, 'message', '提取码错误'),
      ),
    );
    final session = await client.open(share, passcode: 'right');
    expect(session.title, '测试分享');
    final root = await client.list(session);
    expect(root.map((entry) => entry.name), ['资料', '根目录.txt']);
    expect(root.first.isDirectory, isTrue);
    expect(root.first.parentId, '0');
    final nested = await client.list(session, directory: root.first.id);
    expect(nested.single.size, 42);
    expect(nested.single.parentId, 'folder');
    expect(nested.single.token, 'nested-token');
    expect(requests, [
      ('0', '1'),
      ('0', '2'),
      ('0', '3'),
      ('folder', '1'),
      ('folder', '2'),
    ]);
  });
}
