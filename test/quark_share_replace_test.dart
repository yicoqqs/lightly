import 'package:clear_download/cloud_share.dart';
import 'package:clear_download/download_settings.dart';
import 'package:clear_download/main.dart';
import 'package:clear_download/quark_share.dart';
import 'package:clear_download/task_history.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'widget_test.dart' show FakeDownloadEngine;

const _gid = 'http-123-abc';
const _original = 'https://pan.quark.cn/s/first';
const _replacement = 'https://pan.quark.cn/s/second';
const _downloadHost = 'dl-pc-zb.drive.quark.cn';
const _skipLabel = '跳过本次校验';
const _remote = {
  'canSkipRemoteVerification': true,
  'verificationPhase': 'remote',
  'quarkReplacementPending': true,
  'verifyingContent': true,
  'integrityStatus': '正在校验续传内容 1%',
};
const _direct =
    'https://$_downloadHost/fixture/1234/'
    '1111111111111111111111111111111111111111/'
    '2222222222222222222222222222222222222222'
    '?auth_key=test-signature&token=test-token%2Bpart%3D'
    '&filename=%E5%8E%9F%E7%89%87%26v2.mkv';
const _session = QuarkShareSession('second', 'fresh-session', '新分享');
const _file = QuarkShareEntry(
  id: 'another-file',
  name: '改名后的文件.mkv',
  isDirectory: false,
  size: 1000,
  token: 'fresh-file-token',
);

class _Preview implements SharePreviewClient {
  final opens = <(String, String?)>[];
  bool closed = false;

  @override
  Future<QuarkShareSession> open(CloudShare share, {String? passcode}) async {
    opens.add((share.id, passcode));
    return _session;
  }

  @override
  Future<List<QuarkShareEntry>> list(
    QuarkShareSession session, {
    String directory = '0',
  }) async => [_file];

  @override
  void close() => closed = true;
}

class _Engine extends FakeDownloadEngine {
  final preview = _Preview();
  int previewClients = 0;
  final directRequests = <List<Object?>>[];
  final skips = <List<Object?>>[];
  Map<String, dynamic> verification = {};
  final replacements =
      <(String, String, int, QuarkShareSession, QuarkShareEntry)>[];
  String source = _original;
  String error = '分享的stoken过期';
  bool loseReply = false;

  @override
  Future<SharePreviewClient> openQuarkPreviewClient() async {
    previewClients++;
    return preview;
  }

  @override
  Future<Map<String, dynamic>> status(String gid) async => {
    'gid': gid,
    'status': currentStatus,
    'provider': 'quark',
    'sourceUrl': source,
    'verificationGeneration': 7 + replacements.length + directRequests.length,
    'totalLength': '1000',
    'completedLength': '929',
    'rangeSupported': true,
    'downloadSpeed': '0',
    ...verification,
    if (currentStatus == 'error') ...{
      'errorMessage': error,
      'quarkShareFile': {
        'id': 'original-file',
        'name': '原片.mkv',
        'size': 1000,
        'parentId': '0',
      },
    },
  };

  @override
  Future<void> replaceQuarkShare(
    String gid,
    String previousSource,
    int generation,
    QuarkShareSession session,
    QuarkShareEntry file,
  ) async {
    replacements.add((gid, previousSource, generation, session, file));
    currentStatus = 'active';
    if (loseReply) throw const FormatException('模拟响应中断');
  }

  @override
  Future<dynamic> call(String method, [List<Object?> params = const []]) async {
    if (method == 'skipHttpVerification') {
      skips.add(params);
      verification = {};
      return _gid;
    }
    if (method != 'replaceQuarkDirect') fail('Unexpected engine call: $method');
    directRequests.add(params);
    currentStatus = 'active';
    return _gid;
  }
}

void main() {
  late _Engine engine;
  late TaskHistoryStore history;

  Future<void> openMenu(
    WidgetTester tester, {
    String source = _original,
    String state = 'error',
    Map<String, dynamic> verification = const {},
  }) async {
    await tester.binding.setSurfaceSize(const Size(1200, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    engine = _Engine()
      ..source = source
      ..verification = verification
      ..currentStatus = state;
    history = TaskHistoryStore.memory();
    await history.save([
      {
        'gid': _gid,
        'recordId': 'existing-task',
        'source': source,
        'filename': '原片.mkv',
        'kind': '夸克网盘',
        'progress': 0.929,
        'state': state,
        if (state == 'error') 'errorMessage': engine.error,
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
    await tester.tap(find.byTooltip('更多操作').first);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
  }

  Future<void> tap(WidgetTester tester, String text) async {
    await tester.tap(find.text(text));
    await tester.pumpAndSettle();
  }

  Future<void> tapRowSkip(WidgetTester tester) async {
    await tester.tap(find.byTooltip(_skipLabel));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
  }

  final field = find.widgetWithText(TextField, '夸克下载直链或分享链接');

  Future<void> enterLink(WidgetTester tester, String value) async {
    await tester.enterText(field, value);
    await tester.pumpAndSettle();
  }

  Future<void> preview(WidgetTester tester) async {
    await enterLink(tester, '分享链接：$_replacement\n提取码：x7K9');
    await tap(tester, '预览分享');
    expect(engine.preview.opens, [('second', 'x7K9')]);
    expect(find.text('跳过本次远程核对'), findsNothing);
    await tap(tester, _file.name);
  }

  void expectOriginalTask(String source) {
    final row = history.load().single;
    expect(row['gid'], _gid);
    expect(row['recordId'], 'existing-task');
    expect(row['source'], source);
    expect(row['filename'], '原片.mkv');
    expect(row['progress'], 0.929);
    for (final secret in [
      'x7K9',
      _session.token,
      _file.token,
      _downloadHost,
      'test-signature',
      'test-token',
    ]) {
      expect(row.toString(), isNot(contains(secret)));
    }
    expect(engine.submittedHttpUrls, isEmpty);
    expect(engine.removedTasks, isEmpty);
    expect(engine.resumedTasks, isEmpty);
  }

  testWidgets('夸克签名直链原样提交给原任务，无需打开分享预览', (tester) async {
    await openMenu(tester);
    await tap(tester, '更新下载链接');
    await enterLink(tester, '  $_direct  ');
    expect(find.text('预览分享'), findsNothing);
    await tap(tester, '校验并续传');
    expect(engine.directRequests, [
      [_gid, _original, 7, _direct],
    ]);
    expect(engine.previewClients, 0);
    expect(engine.replacements, isEmpty);
    expect(find.text('跳过本次远程核对'), findsNothing);
    expectOriginalTask(_original);

    // Even a transient engine response must not persist a signed URL.
    engine.source = _direct;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expectOriginalTask(_original);
  });

  testWidgets('夸克分享校验中可从菜单或行内跳过，取消不改变任务，确认只对本次生效', (tester) async {
    await openMenu(tester, state: 'active', verification: _remote);
    expect(find.text('跳过本次远程核对'), findsNothing);
    await tap(tester, _skipLabel);
    expect(find.text('$_skipLabel？'), findsOneWidget);
    expect(find.textContaining('仅本次跳过已下载内容的远程比对'), findsOneWidget);
    expect(find.textContaining('文件大小和下载范围'), findsOneWidget);
    expect(find.textContaining('文件损坏'), findsOneWidget);
    expect(find.textContaining('最终校验'), findsNothing);
    await tap(tester, '取消');
    expect(engine.skips, isEmpty);
    expect(find.textContaining('正在校验续传内容'), findsOneWidget);
    await tapRowSkip(tester);
    await tap(tester, '直接续传');
    expect(engine.skips, [
      [_gid, 7],
    ]);
    expect(find.byTooltip(_skipLabel), findsNothing);
    expect(find.textContaining('正在校验续传内容'), findsNothing);
    expect(history.load().single, isNot(contains('canSkipRemoteVerification')));
    expect(history.load().single, isNot(contains('verificationGeneration')));
    expectOriginalTask(_original);
  });

  testWidgets('换用夸克直链后校验代次变化会拒绝旧确认，新的确认只发任务 ID 和代次', (tester) async {
    await openMenu(tester);
    await tap(tester, '更新下载链接');
    await enterLink(tester, _direct);
    expect(find.text(_skipLabel), findsNothing);
    engine.verification = _remote;
    await tap(tester, '校验并续传');
    await tapRowSkip(tester);
    engine.verification = {
      ..._remote,
      'verificationGeneration': 9,
      'verificationPhase': 'stream',
    };
    await tester.pump(const Duration(seconds: 2));
    await tap(tester, '直接续传');
    expect(engine.skips, isEmpty);
    expect(find.textContaining('本次远程核对已结束'), findsOneWidget);
    await tapRowSkip(tester);
    await tap(tester, '直接续传');
    expect(engine.skips, [
      [_gid, 9],
    ]);
    expect(engine.directRequests, hasLength(1));
    expectOriginalTask(_original);
  });

  testWidgets('夸克任务无跳过授权、身份不符或不在远程校验时隐藏入口', (tester) async {
    await openMenu(tester, state: 'active');
    expect(find.text(_skipLabel), findsNothing);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    for (final status in <Map<String, dynamic>>[
      {'canSkipRemoteVerification': false},
      {'verificationPhase': 'local'},
      {'verificationPhase': 'final'},
      {'verificationGeneration': null},
      {'gid': 'http-other'},
      {'provider': 'uc'},
      {'sourceUrl': _direct},
      {'status': 'paused'},
    ]) {
      engine.verification = {..._remote, ...status};
      await tester.pump(const Duration(seconds: 2));
      expect(find.byTooltip(_skipLabel), findsNothing, reason: '$status');
    }
    expect(engine.skips, isEmpty);
  });

  testWidgets('直链失效时保留分段和原分享，可再次提交新签名', (tester) async {
    await openMenu(tester, state: 'paused');
    await tap(tester, '更新下载链接');
    await enterLink(tester, _direct);
    await tap(tester, '校验并续传');
    engine
      ..currentStatus = 'error'
      ..error = '下载直链已过期，请更新下载链接';
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(history.load().single['state'], 'error');
    expectOriginalTask(_original);
    await tester.tap(find.byTooltip('更多操作').first);
    await tester.pump(const Duration(milliseconds: 350));
    await tester.pumpAndSettle();
    await tap(tester, '更新下载链接');
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    final renewed = _direct.replaceFirst('test-token', 'test-token-new');
    await enterLink(tester, renewed);
    await tap(tester, '校验并续传');
    expect(engine.directRequests, [
      [_gid, _original, 7, _direct],
      [_gid, _original, 8, renewed],
    ]);
    expect(engine.previewClients, 0);
    expectOriginalTask(_original);
  });

  testWidgets('在同一窗口从直链切换到分享链接时不提交旧直链', (tester) async {
    await openMenu(tester);
    await tap(tester, '更新下载链接');
    await enterLink(tester, _direct);
    expect(find.text('校验并续传'), findsOneWidget);
    await preview(tester);
    await tap(tester, '校验并续传');
    expect(engine.directRequests, isEmpty);
    expect(engine.replacements, [(_gid, _original, 7, _session, _file)]);
    expectOriginalTask(_original);
  });

  testWidgets('过期分享可换成另一分享的同大小文件，核对成功后才保存新地址', (tester) async {
    await openMenu(tester);
    expect(find.text('重试并续传'), findsOneWidget);
    await tap(tester, '更新下载链接');
    await preview(tester);
    await tap(tester, '校验并续传');
    expect(engine.preview.closed, isTrue);
    expect(engine.replacements, [(_gid, _original, 7, _session, _file)]);
    expectOriginalTask(_original);

    // A transient URL containing a passcode must never become the saved link.
    engine.source = '$_replacement?pwd=x7K9';
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expectOriginalTask(_original);

    // Only the source changes while the engine continues reporting "active".
    engine.source = _replacement;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expectOriginalTask(_replacement);
  });

  testWidgets('暂停任务换链后校验失败保留原分享和分段进度', (tester) async {
    await openMenu(tester, state: 'paused');
    await tap(tester, '更新下载链接');
    await preview(tester);
    await tap(tester, '校验并续传');
    expect(engine.replacements, hasLength(1));
    engine
      ..currentStatus = 'error'
      ..error = '已下载内容与下载源不一致，已保留原进度';
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expect(history.load().single['state'], 'error');
    expectOriginalTask(_original);
  });

  testWidgets('换链已提交但响应中断，仍会查询原失败任务并同步已确认的新链接', (tester) async {
    await openMenu(tester);
    engine.loseReply = true;
    await tap(tester, '更新下载链接');
    await preview(tester);
    await tap(tester, '校验并续传');
    expect(engine.replacements, hasLength(1));
    expectOriginalTask(_original);
    engine.source = _replacement;
    await tester.pump(const Duration(seconds: 2));
    await tester.pumpAndSettle();
    expectOriginalTask(_replacement);
  });

  testWidgets('换链不接受其他网盘或多个链接，取消预览时不提交', (tester) async {
    await openMenu(tester);
    await tap(tester, '更新下载链接');
    for (final invalid in [
      'https://drive.uc.cn/s/second',
      '$_original\n$_replacement',
      '$_direct\n$_replacement',
      _direct.replaceFirst('https://', 'http://'),
      _direct.replaceFirst(_downloadHost, '$_downloadHost.example.invalid'),
      _direct.replaceFirst(_downloadHost, 'example.invalid@$_downloadHost'),
    ]) {
      await enterLink(tester, invalid);
      await tap(tester, '预览分享');
      expect(engine.preview.opens, isEmpty);
      expect(find.text('请粘贴一条有效的夸克下载直链或分享链接'), findsOneWidget);
    }
    expect(engine.directRequests, isEmpty);
    await preview(tester);
    await tap(tester, '取消');
    expect(engine.preview.closed, isTrue);
    expect(engine.replacements, isEmpty);
    expectOriginalTask(_original);
  });

  for (final direct in [false, true]) {
    final action = direct ? '校验并续传' : '预览分享';
    testWidgets('更新期间原分享已变化，点击「$action」不向另一任务提交新链接', (tester) async {
      await openMenu(tester);
      await tap(tester, '更新下载链接');
      engine.source = 'https://pan.quark.cn/s/moved';
      await enterLink(tester, direct ? _direct : _replacement);
      await tap(tester, action);
      expect(find.textContaining('原夸克任务已变化'), findsOneWidget);
      expect(engine.previewClients, 0);
      expect(engine.directRequests, isEmpty);
      expect(engine.replacements, isEmpty);
      expectOriginalTask(_original);
    });
  }

  testWidgets('夸克个人盘任务不提供分享换链', (tester) async {
    await openMenu(tester, source: 'quark-cloud:original-file', state: 'active', verification: _remote);
    expect(find.text('更新下载链接'), findsNothing);
    expect(find.text(_skipLabel), findsNothing);
  });
}
