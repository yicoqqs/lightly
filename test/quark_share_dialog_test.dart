import 'package:clear_download/cloud_share.dart';
import 'package:clear_download/quark_share.dart';
import 'package:clear_download/quark_share_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class PreviewClient extends QuarkShareClient {
  @override
  Future<QuarkShareSession> open(CloudShare share, {String? passcode}) async =>
      QuarkShareSession(share.id, 'fixture', '资料分享');

  @override
  Future<List<QuarkShareEntry>> list(
    QuarkShareSession session, {
    String directory = '0',
  }) async => const [
    QuarkShareEntry(
      id: 'one',
      name: '资料.zip',
      isDirectory: false,
      size: 2048,
      token: 'fixture',
    ),
  ];
}

class ProtectedPreviewClient extends PreviewClient {
  @override
  Future<QuarkShareSession> open(CloudShare share, {String? passcode}) async {
    if (passcode == null || passcode.isEmpty) {
      throw const QuarkShareException('需要提取码');
    }
    if (passcode != 'b7K9') {
      throw const QuarkShareException('提取码错误');
    }
    return super.open(share, passcode: passcode);
  }
}

class FolderPreviewClient extends PreviewClient {
  @override
  Future<List<QuarkShareEntry>> list(
    QuarkShareSession session, {
    String directory = '0',
  }) async => switch (directory) {
    '0' => const [
      QuarkShareEntry(
        id: 'folder',
        name: '资料',
        isDirectory: true,
        size: 0,
        token: '',
      ),
      QuarkShareEntry(
        id: 'ignored',
        name: '未选择.zip',
        isDirectory: false,
        size: 12,
        token: 'fixture',
      ),
    ],
    'folder' => const [
      QuarkShareEntry(
        id: 'nested',
        name: '子目录',
        isDirectory: true,
        size: 0,
        token: '',
      ),
      QuarkShareEntry(
        id: 'file',
        name: '文档.pdf',
        isDirectory: false,
        size: 24,
        token: 'fixture',
      ),
    ],
    'nested' => const [
      QuarkShareEntry(
        id: 'deep',
        name: '图片.png',
        isDirectory: false,
        size: 48,
        token: 'fixture',
      ),
      QuarkShareEntry(
        id: 'missing',
        name: '不可下载.txt',
        isDirectory: false,
        size: 1,
        token: '',
      ),
    ],
    _ => const [],
  };
}

class ScrollingPreviewClient extends PreviewClient {
  @override
  Future<List<QuarkShareEntry>> list(
    QuarkShareSession session, {
    String directory = '0',
  }) async => [
    const QuarkShareEntry(
      id: 'folder',
      name: '唱片',
      isDirectory: true,
      size: 0,
      token: '',
    ),
    const QuarkShareEntry(
      id: 'unknown',
      name: '备用文件.uncommon',
      isDirectory: false,
      size: 4096,
      token: 'fixture',
    ),
    ...List.generate(
      24,
      (index) => QuarkShareEntry(
        id: '$index',
        name: '音轨 $index.WAV',
        isDirectory: false,
        size: 4096,
        token: 'fixture',
      ),
    ),
  ];
}

class ReplacementPreviewClient extends FolderPreviewClient {
  @override
  Future<List<QuarkShareEntry>> list(
    QuarkShareSession session, {
    String directory = '0',
  }) async => [
    ...await super.list(session, directory: directory),
    if (directory == '0') ...[
      for (final name in ['版本一', '版本二', '无凭证'])
        QuarkShareEntry(
          id: name,
          name: '$name.pdf',
          isDirectory: false,
          size: 24,
          token: name == '无凭证' ? '' : 'fixture',
        ),
    ],
  ];
}

void main() {
  testWidgets('extracts a protected share with the button next to the code', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 620));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final client = ProtectedPreviewClient();
    addTearDown(client.close);
    final previews = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: Scaffold(
          body: QuarkShareDialog(
            share: CloudShare.parse('https://pan.quark.cn/s/Example')!,
            client: client,
            onPreviewReady: previews.add,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final code = find.widgetWithText(TextField, '提取码');
    final extract = find.widgetWithText(FilledButton, '提取');
    expect(find.text('需要提取码'), findsOneWidget);
    expect(previews, isEmpty);
    expect(
      tester.getRect(extract).left,
      greaterThan(tester.getRect(code).right),
    );
    await tester.enterText(code, 'abcd');
    await tester.tap(extract);
    await tester.pumpAndSettle();
    expect(find.text('提取码错误'), findsOneWidget);
    expect(previews, isEmpty);

    await tester.enterText(code, ' b7K9 ');
    await tester.tap(extract);
    await tester.pumpAndSettle();
    expect(find.text('资料.zip'), findsOneWidget);
    expect(previews, ['资料分享']);
    expect(extract, findsNothing);
  });

  testWidgets('scrolls only the file list and shows file type icons', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(420, 580));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final client = ScrollingPreviewClient();
    addTearDown(client.close);
    final share = CloudShare.parse('https://pan.quark.cn/s/Example')!;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: Scaffold(
          body: QuarkShareDialog(share: share, client: client),
        ),
      ),
    );
    await tester.pumpAndSettle();
    Finder iconAsset(String name) => find.byWidgetPredicate(
      (widget) =>
          widget is Image &&
          widget.image is AssetImage &&
          (widget.image as AssetImage).assetName ==
              'assets/file-icons/$name.png',
    );
    expect(iconAsset('folder'), findsOneWidget);
    expect(iconAsset('file'), findsOneWidget);
    expect(iconAsset('file-audio'), findsWidgets);
    final title = find.text('资料分享');
    final directory = find.text('分享根目录');
    final action = find.text('下载选中文件（0）');
    final titlePosition = tester.getTopLeft(title);
    final directoryPosition = tester.getTopLeft(directory);
    final actionPosition = tester.getTopLeft(action);
    final list = find.byType(ListView);
    await tester.drag(list, const Offset(0, -450));
    await tester.pumpAndSettle();
    expect(tester.widget<ListView>(list).controller!.offset, greaterThan(0));
    expect(tester.getTopLeft(title), titlePosition);
    expect(tester.getTopLeft(directory), directoryPosition);
    expect(tester.getTopLeft(action), actionPosition);
  });

  testWidgets(
    'expands a selected folder and keeps nested paths without duplicates',
    (tester) async {
      final client = FolderPreviewClient();
      addTearDown(client.close);
      final previews = <String>[];
      final share = CloudShare.parse('https://pan.quark.cn/s/Example')!;
      QuarkSelection? selection;
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: InkRipple.splashFactory),
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  selection = await showDialog<QuarkSelection>(
                    context: context,
                    builder: (_) => QuarkShareDialog(
                      share: share,
                      client: client,
                      onPreviewReady: previews.add,
                    ),
                  );
                },
                child: const Text('打开预览'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开预览'));
      await tester.pumpAndSettle();
      final heading = find.text('夸克分享预览');
      final initialPosition = tester.getTopLeft(heading);
      await tester.drag(heading, const Offset(-48, -20));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(heading).dx, lessThan(initialPosition.dx));
      expect(find.byTooltip('关闭预览').hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('下载整个文件夹'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('资料'));
      await tester.pumpAndSettle();
      expect(previews, ['资料分享']);
      await tester.tap(find.text('文档.pdf'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('下载所选项目（2）'));
      await tester.pumpAndSettle();
      expect(selection!.skipped, 1);
      expect(
        {for (final item in selection!.files) item.entry.id: item.folders},
        {
          'file': ['资料'],
          'deep': ['资料', '子目录'],
        },
      );
      expect(selection!.files.length, 2);
    },
  );

  testWidgets('resume only returns the original file after folder navigation', (
    tester,
  ) async {
    final client = FolderPreviewClient();
    addTearDown(client.close);
    final previews = <String>[];
    final share = CloudShare.parse('https://pan.quark.cn/s/Example')!;
    QuarkSelection? selection;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                selection = await showDialog<QuarkSelection>(
                  context: context,
                  builder: (_) => QuarkShareDialog(
                    share: share,
                    client: client,
                    resumeFileId: 'deep',
                    onPreviewReady: previews.add,
                  ),
                );
              },
              child: const Text('重试'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('重试'));
    await tester.pumpAndSettle();
    final confirm = find.widgetWithText(FilledButton, '继续下载');
    expect(find.text('重新确认夸克分享'), findsOneWidget);
    expect(find.byTooltip('下载整个文件夹'), findsNothing);
    expect(find.byType(Checkbox), findsNothing);
    final other = tester.widget<ListTile>(
      find.widgetWithText(ListTile, '未选择.zip'),
    );
    expect(other.onTap, isNull);
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    await tester.tap(find.text('资料'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('子目录'));
    await tester.pumpAndSettle();
    expect(find.byType(Checkbox), findsOneWidget);
    await tester.tap(find.text('图片.png'));
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
    await tester.tap(find.byTooltip('返回上一级'));
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    await tester.tap(find.text('子目录'));
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Checkbox));
    await tester.pumpAndSettle();
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(selection!.session!.id, share.id);
    expect(selection!.files.single.entry.id, 'deep');
    expect(selection!.files.single.folders, isEmpty);
    expect(selection!.skipped, 0);
    expect(previews, isEmpty);
  });

  testWidgets('resume accepts a share code but rejects a different file ID', (
    tester,
  ) async {
    final client = ProtectedPreviewClient();
    addTearDown(client.close);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: Scaffold(
          body: QuarkShareDialog(
            share: CloudShare.parse('https://pan.quark.cn/s/Example')!,
            client: client,
            resumeFileId: 'unavailable',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('需要提取码'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'b7K9');
    await tester.tap(find.text('提取'));
    await tester.pumpAndSettle();
    expect(find.text('资料.zip'), findsOneWidget);
    expect(find.byType(Checkbox), findsNothing);
    final confirm = find.widgetWithText(FilledButton, '继续下载');
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
  });

  testWidgets('换链按大小单选，切换目录后只返回新分享中选定的文件', (tester) async {
    final client = ReplacementPreviewClient();
    addTearDown(client.close);
    final previews = <String>[];
    QuarkSelection? selection;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                selection = await showDialog<QuarkSelection>(
                  context: context,
                  builder: (_) => QuarkShareDialog(
                    share: CloudShare.parse('https://pan.quark.cn/s/NewShare')!,
                    client: client,
                    resumeFileName: '原文件.pdf',
                    replacementSize: 24,
                    onPreviewReady: previews.add,
                  ),
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
    final confirm = find.widgetWithText(FilledButton, '校验并续传');
    ListTile row(String name) =>
        tester.widget<ListTile>(find.widgetWithText(ListTile, name));
    expect(find.text('选择夸克续传文件'), findsOneWidget);
    expect(find.text('原文件.pdf'), findsOneWidget);
    expect(find.textContaining('24 B'), findsWidgets);
    expect(find.byTooltip('下载整个文件夹'), findsNothing);
    expect(row('未选择.zip').onTap, isNull);
    expect(find.textContaining('与原文件大小不符'), findsOneWidget);
    expect(row('无凭证.pdf').onTap, isNull);
    expect(find.byType(Checkbox), findsNWidgets(2));
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);

    await tester.tap(find.text('版本一.pdf'));
    await tester.pumpAndSettle();
    expect(row('版本一.pdf').selected, isTrue);
    await tester.tap(find.byType(Checkbox).last);
    await tester.pumpAndSettle();
    expect(row('版本一.pdf').selected, isFalse);
    expect(row('版本二.pdf').selected, isTrue);
    expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
    await tester.tap(find.text('资料'));
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
    await tester.tap(find.text('文档.pdf'));
    await tester.pumpAndSettle();
    await tester.tap(confirm);
    await tester.pumpAndSettle();
    expect(selection!.session!.id, 'NewShare');
    expect(selection!.files.single.entry.id, 'file');
    expect(selection!.files.single.entry.name, '文档.pdf');
    expect(selection!.skipped, 0);
    expect(previews, isEmpty);
  });

  testWidgets('尚无原文件大小时换链允许选择已知大小的文件', (tester) async {
    final client = ReplacementPreviewClient();
    addTearDown(client.close);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: Scaffold(
          body: QuarkShareDialog(
            share: CloudShare.parse('https://pan.quark.cn/s/NewShare')!,
            client: client,
            resumeFileName: '原文件.zip',
            replacementSize: 0,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(Checkbox), findsNWidgets(3));
    await tester.tap(find.text('未选择.zip'));
    await tester.pumpAndSettle();
    final confirm = find.widgetWithText(FilledButton, '校验并续传');
    expect(tester.widget<FilledButton>(confirm).onPressed, isNotNull);
  });

  testWidgets('copies a file link without selecting the file', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 620));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    const address = 'https://pan.quark.cn/s/Example?pwd=abcd';
    final share = CloudShare.parse('分享：$address')!;
    final client = PreviewClient();
    addTearDown(client.close);
    String? copied;
    String? resolvedFile;
    const directLink = 'https://cdn.quark.cn/download?sign=fixture';
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: InkRipple.splashFactory),
        home: Scaffold(
          body: QuarkShareDialog(
            share: share,
            client: client,
            resolveLink: (session, file) async {
              expect(session.id, 'Example');
              resolvedFile = file.id;
              return directLink;
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text(address), findsNothing);
    expect(find.text('分享地址'), findsNothing);
    expect(find.text('2.0 KB'), findsOneWidget);
    await tester.tap(find.byTooltip('复制下载链接'));
    await tester.pumpAndSettle();
    expect(resolvedFile, 'one');
    expect(copied, directLink);
    expect(find.textContaining('已复制临时直链'), findsOneWidget);
    expect(find.text('下载选中文件（0）'), findsOneWidget);

    await tester.tap(find.text('资料.zip'));
    await tester.pumpAndSettle();
    expect(find.text('下载选中文件（1）'), findsOneWidget);
  });
}
