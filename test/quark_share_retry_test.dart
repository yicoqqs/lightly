import 'package:clear_download/cloud_share.dart';
import 'package:clear_download/download_settings.dart';
import 'package:clear_download/main.dart';
import 'package:clear_download/quark_share.dart';
import 'package:clear_download/quark_share_retry.dart';
import 'package:clear_download/task_history.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'widget_test.dart' show FakeDownloadEngine;

const _source = 'https://pan.quark.cn/s/example';
const _expired = '分享的stoken过期';
const _rejectedDirect = '未更换夸克下载直链，原链接和进度已保留。服务器拒绝了下载请求（HTTP 412）';
final _share = CloudShare.parse(_source)!;
const _session = QuarkShareSession('example', 'fresh', '视频');

Map<String, dynamic> _status(String id, {String parent = ''}) => {
  'gid': 'http-$id',
  'status': 'error',
  'errorMessage': _expired,
  'provider': 'quark',
  'sourceUrl': _source,
  'quarkShareFile': {
    'id': id,
    'name': '$id.mp4',
    'size': 500,
    'parentId': parent,
  },
};

QuarkShareEntry _file(String id, {int size = 500}) => QuarkShareEntry(
  id: id,
  name: '$id.mp4',
  isDirectory: false,
  size: size,
  parentId: 'folder',
  token: 'fresh-$id',
);

class _Preview implements SharePreviewClient {
  bool protected = false;
  bool missingFolder = false;
  int opens = 0;
  final folders = <String>[];
  bool closed = false;
  final files = [_file('a'), _file('b'), _file('c')];

  @override
  Future<QuarkShareSession> open(CloudShare share, {String? passcode}) async {
    opens++;
    if (protected && passcode != '1234') {
      throw const QuarkShareException('请输入提取码');
    }
    return _session;
  }

  @override
  Future<List<QuarkShareEntry>> list(
    QuarkShareSession session, {
    String directory = '0',
  }) async {
    folders.add(directory);
    if (directory == 'folder' && missingFolder) {
      throw const QuarkShareException('目录不存在');
    }
    return directory == '0'
        ? const [
            QuarkShareEntry(
              id: 'folder',
              name: '目录',
              isDirectory: true,
              size: 0,
              token: '',
            ),
          ]
        : files;
  }

  @override
  void close() => closed = true;
}

class _Engine extends FakeDownloadEngine {
  _Engine({this.rejectedDirect = false});

  final bool rejectedDirect;
  final preview = _Preview();
  final renewed = <String>[];

  @override
  Future<SharePreviewClient> openQuarkPreviewClient() async => preview;

  @override
  Future<Map<String, dynamic>> status(String gid) async => renewed.contains(gid)
      ? {
          'gid': gid,
          'status': 'active',
          'totalLength': '500',
          'completedLength': '200',
          'downloadSpeed': '1',
        }
      : {
          ..._status(gid.substring(5)),
          if (rejectedDirect) ...{
            'errorMessage': _rejectedDirect,
            'quarkRetryOriginal': true,
            'verificationGeneration': 7,
            'totalLength': '500',
            'completedLength': '200',
            'downloadSpeed': '0',
          },
        };

  @override
  Future<dynamic> call(String method, [List<Object?> params = const []]) async {
    expect(method, rejectedDirect ? 'replaceQuarkShare' : 'resumeQuarkShare');
    final gid = params[0] as String;
    final id = gid.substring(5);
    expect(params.sublist(1, params.length - 1), [
      _source,
      if (rejectedDirect) ...[7, _source],
    ]);
    expect(params.last, {
      'id': id,
      'name': '$id.mp4',
      'session': 'fresh',
      'token': 'fresh-$id',
      'size': 500,
      'parentId': 'folder',
    });
    renewed.add(gid);
    return gid;
  }
}

void main() {
  test('only expired shared-file tasks offer share renewal', () {
    final task = DownloadTask(_source, '夸克网盘')
      ..state = 'error'
      ..gid = 'http-a'
      ..errorMessage = _expired;
    expect(task.expiredQuarkShare?.id, 'example');
    expect(task.statusLabel, contains('重新验证'));
    task.errorMessage = '服务器超时';
    expect(task.expiredQuarkShare, isNull);
    task.errorMessage = 'STOKEN expired';
    expect(task.expiredQuarkShare?.id, 'example');
    task.state = 'paused';
    expect(task.expiredQuarkShare, isNull);
    for (final source in ['quark-cloud:a', 'https://drive.uc.cn/s/example']) {
      final other = DownloadTask(source, '夸克网盘')
        ..gid = 'http-b'
        ..state = 'error'
        ..errorMessage = _expired;
      expect(other.expiredQuarkShare, isNull);
    }
  });

  test(
    'a missing subfolder still permits confirmation of the original file',
    () async {
      final client = _Preview()..missingFolder = true;
      final retry = QuarkShareRetry(_share, client);
      final picked = await retry.resolve(
        _status('a'),
        confirm: (id) async => (session: _session, file: _file(id)),
      );
      expect(picked.file.id, 'a');
      expect(client.folders, ['0', 'folder']);
      retry.close();
    },
  );

  test('new tasks target their parent and reject replaced files', () async {
    final client = _Preview();
    final retry = QuarkShareRetry(_share, client);
    final status = _status('a', parent: 'folder');
    client.files[0] = _file('a', size: 501);
    await expectLater(
      retry.resolve(status, confirm: (_) async => fail('file changed')),
      throwsA(isA<QuarkShareException>()),
    );
    expect(client.folders, ['folder']);
    await expectLater(
      retry.resolve({
        ...status,
        'sourceUrl': 'https://pan.quark.cn/s/other',
      }, confirm: (_) async => fail('wrong share')),
      throwsA(isA<QuarkShareException>()),
    );
    expect(client.opens, 1);
    retry.close();
  });

  test(
    'protected share confirmation is reused only inside one batch',
    () async {
      final client = _Preview()..protected = true;
      final retry = QuarkShareRetry(_share, client);
      final first = await retry.resolve(
        _status('a'),
        confirm: (id) async => (
          session: await client.open(_share, passcode: '1234'),
          file: _file(id),
        ),
      );
      expect(first.file.id, 'a');
      final second = await retry.resolve(
        _status('b'),
        confirm: (_) async => fail('already confirmed'),
      );
      expect(second.file.id, 'b');
      expect(client.opens, 2);
      expect(client.folders, ['folder']);
      retry.close();
      expect(client.closed, isTrue);
    },
  );

  test(
    'cancelling confirmation does not prompt again for the same batch',
    () async {
      final client = _Preview()..protected = true;
      final retry = QuarkShareRetry(_share, client);
      var prompts = 0;
      for (final id in ['a', 'b']) {
        await expectLater(
          retry.resolve(
            _status(id),
            confirm: (_) async {
              prompts++;
              return null;
            },
          ),
          throwsA(isA<QuarkShareException>()),
        );
      }
      expect(prompts, 1);
      retry.close();
    },
  );

  for (final initialState in ['waiting', 'error']) {
    testWidgets('直链被拒绝后可用原分享续传，保留原任务和进度 ($initialState)', (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final history = TaskHistoryStore.memory();
      final engine = _Engine(rejectedDirect: true);
      await history.save([
        {
          'gid': 'http-a',
          'source': _source,
          'filename': 'a.mp4',
          'kind': '夸克网盘',
          'progress': 0.4,
          'state': initialState,
          if (initialState == 'error') 'errorMessage': _rejectedDirect,
        },
      ]);
      await tester.pumpWidget(
        MaterialApp(
          home: DownloadHome(
            downloadEngine: engine,
            historyStore: history,
            settingsStore: DownloadSettingsStore.memory(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('夸克拒绝了直链请求（HTTP 412）'), findsOneWidget);
      await tester.tap(find.byTooltip('用原分享续传'));
      await tester.pump(const Duration(milliseconds: 350));
      await tester.pumpAndSettle();
      expect(find.textContaining('操作失败'), findsNothing);
      expect(engine.renewed, ['http-a']);
      expect(engine.preview.opens, 1);
      expect(engine.preview.folders, ['0', 'folder']);
      expect(engine.preview.closed, isTrue);
      expect(engine.resumedTasks, isEmpty);
      expect(engine.removedTasks, isEmpty);
      expect(engine.submittedHttpUrls, isEmpty);
      final row = history.load().single;
      expect(row['gid'], 'http-a');
      expect(row['source'], _source);
      expect(row['progress'], 0.4);
      expect(row.toString(), isNot(contains('fresh')));
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
    'batch retries three expired nested files on their original tasks',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final history = TaskHistoryStore.memory();
      final engine = _Engine();
      await history.save([
        for (final id in ['a', 'b', 'c'])
          {
            'gid': 'http-$id',
            'source': _source,
            'filename': '$id.mp4',
            'kind': '夸克网盘',
            'progress': 0.4,
            'state': 'error',
            'errorMessage': _expired,
          },
      ]);
      await tester.pumpWidget(
        MaterialApp(
          home: DownloadHome(
            downloadEngine: engine,
            historyStore: history,
            settingsStore: DownloadSettingsStore.memory(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byTooltip('重试并续传'), findsNWidgets(3));
      await tester.tap(find.text('全选'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('开始下载'));
      await tester.pumpAndSettle();
      expect(engine.renewed, unorderedEquals(['http-a', 'http-b', 'http-c']));
      expect(engine.preview.opens, 1);
      expect(engine.preview.folders, ['0', 'folder']);
      expect(engine.preview.closed, isTrue);
      expect(engine.resumedTasks, isEmpty);
      expect(engine.removedTasks, isEmpty);
      expect(engine.submittedHttpUrls, isEmpty);
      final rows = history.load();
      expect(rows, hasLength(3));
      expect(rows.map((row) => row['progress']), everyElement(0.4));
      expect(rows.toString(), isNot(contains('fresh')));
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
