import 'dart:convert';
import 'dart:io';

import 'package:clear_download/browser_home.dart';
import 'package:clear_download/quick_transfer.dart';
import 'package:clear_download/quick_transfer_files.dart';
import 'package:clear_download/quick_transfer_panel.dart';
import 'package:clear_download/quick_transfer_protocol.dart';
import 'package:clear_download/quick_transfer_radar.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, Object?> entry(List<String> path, {bool folder = false}) => {
  'path': path,
  'directory': folder,
  'size': folder ? null : 42,
};

final _sampleImage = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAIAAAACCAIAAAD91JpzAAAAFklEQVR4nGNMN77JwMDAxMDAwMDAAAARHAF3AcndbAAAAABJRU5ErkJggg==',
);

class _ReviewTransfer extends QuickTransferController {
  _ReviewTransfer({this.supportsSelection = false})
    : super(privateWindow: true);

  final requests = <String>{};
  final bool supportsSelection;
  String? submittedDestination;

  @override
  bool get canSelectIncoming =>
      supportsSelection && stage == QuickTransferStage.review;

  @override
  void submit(String value) => submittedDestination = value;

  @override
  Future<Uint8List?> readIncomingThumbnail(QuickTransferEntry entry) async {
    requests.add(entry.path.last);
    return entry.path.last == '预览.png' ? _sampleImage : null;
  }
}

class _TicketTransfer extends QuickTransferController {
  _TicketTransfer() : super(privateWindow: true);

  String? submittedTicket;

  @override
  Future<void> connectTicket(String input) async {
    submittedTicket = input;
  }
}

void main() {
  test('partial transfers include parent directories in manifest order', () {
    final entries = parseQuickTransferEntries([
      entry(['文档'], folder: true),
      entry(['文档', '保留.txt']),
      entry(['文档', '排除.txt']),
      entry(['文档', '子目录'], folder: true),
      entry(['文档', '子目录', '也保留.txt']),
      entry(['其他.txt']),
    ], windows: true);
    expect(quickTransferSelectionWithParents(entries, [4, 1]), [0, 1, 3, 4]);
    expect(
      () => quickTransferSelectionWithParents(entries, []),
      throwsFormatException,
    );
    expect(
      () => quickTransferSelectionWithParents(entries, [entries.length]),
      throwsFormatException,
    );
  });

  test(
    'file selection capability is optional in Android-compatible invites',
    () {
      final offer = QuickTransferOffer(
        address: InternetAddress('192.168.0.1'),
        id: 'a' * 32,
        name: 'Android',
        port: 47655,
        fingerprint: 'a' * 64,
        selectFiles: true,
      );
      final data = offer.toJson(ticket: true);
      expect(data['selectFiles'], isTrue);
      expect(
        QuickTransferOffer.parseTicket(jsonEncode(data))?.offer.selectFiles,
        isTrue,
      );
      data.remove('selectFiles');
      expect(
        QuickTransferOffer.parseTicket(jsonEncode(data))?.offer.selectFiles,
        isFalse,
      );
    },
  );

  test('accepts Android folder manifests and rejects unsafe destinations', () {
    final directory = entry(['照片'], folder: true);
    final photo = entry(['照片', '家里.jpg']);
    final result = parseQuickTransferEntries([directory, photo], windows: true);
    expect(result.map((item) => item.path), [
      ['照片'],
      ['照片', '家里.jpg'],
    ]);
    expect(result.last.bytes, 42);
    final invalid = [
      [
        entry(['..', 'example']),
      ],
      [
        entry(['first/second']),
      ],
      [
        entry(['first\\second']),
      ],
      [
        entry(['NUL.txt']),
      ],
      [
        entry(['NTFS:stream']),
      ],
      [
        entry(['末尾.']),
      ],
      [
        entry(['Folder'], folder: true),
        entry(['folder'], folder: true),
      ],
      [photo, directory],
      [
        entry(['照片']),
        photo,
      ],
    ];
    for (final manifest in invalid) {
      expect(
        () => parseQuickTransferEntries(manifest, windows: true),
        throwsFormatException,
        reason: '$manifest',
      );
    }
  });

  test('Android LAN offers and QR tickets use the same verified identity', () {
    final host = InternetAddress('10.48.8.150');
    final offer = QuickTransferOffer.parse({
      'protocol': 'lightly-transfer-1',
      'id': '0123456789abcdef' * 2,
      'name': '荣耀 PPG-AN00',
      'host': 'not-authoritative',
      'port': 32801,
      'fingerprint': '0123456789abcdef' * 4,
      'requiresCode': true,
      'queue': true,
      'thumbnails': true,
      'deviceType': 'mobile',
    }, host)!;
    expect(offer.address, host);
    expect(offer.toJson(ticket: true)['host'], host.address);
    expect(offer.requiresCode, isTrue);
    expect(offer.queue, isTrue);
    expect(offer.thumbnails, isTrue);
    expect(offer.deviceType, 'mobile');
    expect(offer.toJson()['deviceType'], 'mobile');
    final legacy = QuickTransferOffer.parse(
      offer.toJson()
        ..remove('deviceType')
        ..remove('thumbnails'),
      host,
    )!;
    expect(legacy.deviceType, isNull);
    expect(legacy.thumbnails, isFalse);
    expect(legacy.toJson().containsKey('deviceType'), isFalse);
    final link = QuickTransferLink(
      InternetAddress('10.48.8.10'),
      InternetAddress('255.255.255.0'),
      InternetAddress('10.48.8.255'),
    );
    expect(link.contains(host), isTrue);
    expect(link.contains(InternetAddress.loopbackIPv4), isFalse);
    expect(link.contains(InternetAddress('10.48.9.150')), isFalse);
  });

  test('cross-subnet invitations support an optional pairing code', () {
    final offer = QuickTransferOffer(
      id: '0' * 32,
      name: 'Ubuntu',
      address: InternetAddress('10.48.8.150'),
      port: 32801,
      fingerprint: '1' * 64,
      requiresCode: true,
    );
    final legacyTicket = offer.toJson(ticket: true);
    final ticket = {...legacyTicket, 'crossSubnetKey': '2' * 32};

    expect(
      QuickTransferOffer.parseTicket(jsonEncode(legacyTicket))?.crossSubnetKey,
      isNull,
    );
    final parsed = QuickTransferOffer.parseTicket(jsonEncode(ticket))!;
    expect(parsed.offer.address.address, '10.48.8.150');
    expect(parsed.offer.port, 32801);
    expect(parsed.crossSubnetKey, '2' * 32);
    expect(parsed.offer.requiresCode, isTrue);
    final withoutCode = QuickTransferOffer.parseTicket(
      jsonEncode({...ticket, 'requiresCode': false}),
    )!;
    expect(withoutCode.crossSubnetKey, '2' * 32);
    expect(withoutCode.offer.requiresCode, isFalse);
    expect(
      QuickTransferOffer.parseTicket(
        jsonEncode({...ticket, 'crossSubnetKey': 'invalid'}),
      ),
      isNull,
    );
    expect(QuickTransferOffer.parseTicket('invalid'), isNull);
  });

  test('IPv6 sending uses ordinary public host addresses', () {
    for (final host in ['2001:200::1', '2408:1234::1', '2a02:1234::1']) {
      expect(isQuickTransferPublicIpv6Address(InternetAddress(host)), isTrue);
    }
    for (final host in [
      '10.48.8.150',
      '::1',
      'fc00::1',
      'fd12:3456::1',
      'fe80::1',
      'ff02::1',
      '2001:2::1',
      '2001:1ff::1',
      '2001:db8::1',
      '2002:c000:0201::1',
      '3fff:0fff::1',
    ]) {
      expect(isQuickTransferPublicIpv6Address(InternetAddress(host)), isFalse);
    }
  });

  test('IPv6 invitations require a key and a usable unscoped address', () {
    final ticket = {
      'protocol': QuickTransferOffer.protocol,
      'id': '0' * 32,
      'name': 'Mac',
      'port': 32801,
      'fingerprint': '1' * 64,
      'crossSubnetKey': '2' * 32,
    };
    for (final host in ['2001:db8::14', 'fd12:3456::1']) {
      final parsed = QuickTransferOffer.parseTicket(
        jsonEncode({...ticket, 'host': host}),
      );
      expect(parsed?.offer.address, InternetAddress(host));
      expect(parsed?.crossSubnetKey, '2' * 32);
      expect(parsed?.offer.requiresCode, isFalse);
    }
    for (final host in [
      '::1',
      '::',
      'fe80::1',
      'fe80::1%en0',
      'ff02::1',
      '::ffff:10.1.2.3',
    ]) {
      expect(
        QuickTransferOffer.parseTicket(jsonEncode({...ticket, 'host': host})),
        isNull,
      );
    }
    expect(
      QuickTransferOffer.parseTicket(
        jsonEncode({...ticket, 'host': '2001:db8::14', 'crossSubnetKey': null}),
      ),
      isNull,
    );
  });

  testWidgets('pasting an invitation uses the connection entry point', (
    tester,
  ) async {
    final transfer = _TicketTransfer()..visible = true;
    addTearDown(transfer.dispose);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': '  invitation  '};
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    var fileClipboardReads = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: QuickTransferPanel(
            controller: transfer,
            readClipboardFiles: () async {
              fileClipboardReads++;
              return [];
            },
          ),
        ),
      ),
    );
    await tester.tap(find.text('粘贴连接信息'));
    await tester.pump();
    expect(find.text('invitation'), findsOneWidget);
    await tester.ensureVisible(find.text('连接'));
    await tester.tap(find.text('连接'));
    await tester.pump();
    expect(transfer.submittedTicket, 'invitation');
    expect(fileClipboardReads, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('IPv6 appears when an invitation is available and copies it', (
    tester,
  ) async {
    const ipv4 = (ticket: 'ipv4-ticket', pixels: '1', width: 1);
    const ipv6 = (ticket: 'ipv6-ticket', pixels: '1', width: 1);
    final transfer = QuickTransferController(privateWindow: true)
      ..visible = true
      ..stage = QuickTransferStage.sharing
      ..ipv4Invitation = ipv4;
    addTearDown(transfer.dispose);
    final messenger = tester.binding.defaultBinaryMessenger;
    final copied = <String>[];
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add(call.arguments['text'] as String);
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    Future<void> showInvitation() => tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: QuickTransferPanel(
            controller: transfer,
            readClipboardFiles: () async => [],
          ),
        ),
      ),
    );
    await showInvitation();
    expect(find.text('IPv6'), findsNothing);
    await tester.tap(find.text('复制连接信息'));
    await tester.pump();
    transfer.ipv6Invitation = ipv6;
    await showInvitation();
    await tester.tap(find.text('IPv6'));
    await tester.pump();
    await tester.tap(find.text('复制连接信息'));
    await tester.pump();
    expect(copied, [ipv4.ticket, ipv6.ticket]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('radar devices use red or green outlines for pairing', (
    tester,
  ) async {
    final offers = List.generate(
      6,
      (index) => QuickTransferOffer(
        id: 'device-$index',
        name: '设备 $index',
        address: InternetAddress('10.48.8.150'),
        port: 32801,
        fingerprint: '0123456789abcdef' * 4,
        requiresCode: index.isEven,
      ),
    );
    Color avatarColor(int index) {
      final avatar = find.descendant(
        of: find.byKey(ValueKey('device-$index')),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is DecoratedBox &&
              widget.decoration is BoxDecoration &&
              (widget.decoration as BoxDecoration).shape == BoxShape.circle,
        ),
      );
      final decoration =
          tester.widget<DecoratedBox>(avatar).decoration as BoxDecoration;
      return (decoration.border as Border).top.color;
    }

    for (final brightness in Brightness.values) {
      final colors = ColorScheme.fromSeed(
        seedColor: Colors.red,
        brightness: brightness,
      );
      await tester.pumpWidget(
        MaterialApp(
          themeAnimationDuration: Duration.zero,
          theme: ThemeData(colorScheme: colors),
          home: Scaffold(
            body: QuickTransferRadar(
              offers: offers,
              scanning: false,
              onSelected: (_) {},
            ),
          ),
        ),
      );
      final green = brightness == Brightness.dark
          ? const Color(0xff77d49a)
          : const Color(0xff25834f);
      expect(avatarColor(0), colors.error);
      expect(avatarColor(1), green);
      final chips = tester.widgetList<ActionChip>(find.byType(ActionChip));
      expect(chips.map((chip) => chip.side?.color), [colors.error, green]);
      expect(find.byTooltip('设备 0 · 10.48.8.150 · 需要配对码'), findsOneWidget);
      expect(find.byTooltip('设备 1 · 10.48.8.150 · 免配对码'), findsOneWidget);
    }
  });

  testWidgets('devices move while scanning and hold still for clicks', (
    tester,
  ) async {
    final offer = QuickTransferOffer(
      id: 'example',
      name: '荣耀手机',
      address: InternetAddress('10.48.8.150'),
      port: 32801,
      fingerprint: '0123456789abcdef' * 4,
    );
    QuickTransferOffer? selected;
    Widget radar({bool scanning = true, bool reduceMotion = false}) =>
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: Builder(
            builder: (context) => MediaQuery(
              data: MediaQuery.of(
                context,
              ).copyWith(disableAnimations: reduceMotion),
              child: Scaffold(
                body: QuickTransferRadar(
                  offers: [offer],
                  scanning: scanning,
                  onSelected: (value) => selected = value,
                ),
              ),
            ),
          ),
        );

    await tester.pumpWidget(radar());
    final device = find.text(offer.name);
    final initial = tester.getCenter(device);
    await tester.pump(const Duration(seconds: 2));
    final moving = tester.getCenter(device);
    expect((moving - initial).distance, greaterThan(5));

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(10, 10));
    await mouse.moveTo(moving);
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(tester.getCenter(device), moving);
    await tester.tap(device);
    expect(selected, same(offer));
    await mouse.removePointer();

    await tester.pumpWidget(radar(scanning: false));
    final stopped = tester.getCenter(device);
    await tester.pump(const Duration(seconds: 2));
    expect(tester.getCenter(device), stopped);

    await tester.pumpWidget(radar(reduceMotion: true));
    final reduced = tester.getCenter(device);
    await tester.pump(const Duration(seconds: 2));
    expect(tester.getCenter(device), reduced);
  });

  testWidgets('Ctrl+V previews a copied image and folder on the radar page', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(650, 1050);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final root = Directory.systemTemp.createTempSync('lightly-transfer-paste-');
    addTearDown(() => root.deleteSync(recursive: true));
    Directory('${root.path}/行程').createSync();
    File('${root.path}/行程/日期.txt').writeAsStringSync('November');
    final image = File('${root.path}/测试图片.png')..writeAsBytesSync(_sampleImage);
    final transfer = QuickTransferController(privateWindow: true)
      ..visible = true;
    addTearDown(transfer.dispose);
    var reads = 0;
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: QuickTransferPanel(
            controller: transfer,
            readClipboardFiles: () async {
              reads++;
              return [image.path, '${root.path}/行程'];
            },
          ),
        ),
      ),
    );
    await tester.pump();
    final dropHint = find.text('拖入文件或文件夹');
    final pairingCode = find.byType(TextField);
    expect(find.text('配对码（选填）'), findsOneWidget);
    expect(find.text('清空所选'), findsNothing);
    expect(
      tester.getTopLeft(pairingCode).dy,
      greaterThan(tester.getBottomLeft(dropHint).dy),
    );
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    for (var i = 0; i < 30 && transfer.sources.length != 3; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(reads, 1);
    expect(transfer.sources, hasLength(3), reason: transfer.error);
    expect(transfer.stage, QuickTransferStage.radar);
    expect(find.byType(QuickTransferRadar), findsOneWidget);
    expect(find.text('测试图片.png'), findsNothing);
    expect(find.text('日期.txt'), findsNothing);
    expect(find.byType(Image), findsOneWidget);
    final clear = find.text('清空所选');
    expect(
      tester.getTopLeft(clear).dy,
      greaterThan(tester.getBottomLeft(dropHint).dy),
    );
    expect(
      tester.getBottomLeft(clear).dy,
      lessThan(tester.getTopLeft(find.byType(Image)).dy),
    );
    await tester.tap(find.text('行程'));
    await tester.pump();
    expect(find.text('日期.txt'), findsOneWidget);
    await tester.tap(find.byTooltip('切换到列表'));
    await tester.pump();
    expect(find.byTooltip('切换到缩略图'), findsOneWidget);
    expect(find.text('测试图片.png'), findsOneWidget);
    expect(find.textContaining('2 个文件 · 1 个文件夹'), findsOneWidget);
    await tester.tap(find.byTooltip('移除 行程'));
    await tester.pump();
    expect(transfer.sources.single.file!.path, image.absolute.path);
    expect(find.text('日期.txt'), findsNothing);
    expect(find.text('开始发送'), findsOneWidget);
    await tester.tap(clear);
    await tester.pump();
    expect(transfer.sources, isEmpty);
    expect(pairingCode, findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('older senders can still receive confirmation for all files', (
    tester,
  ) async {
    final transfer = _ReviewTransfer()
      ..visible = true
      ..stage = QuickTransferStage.review
      ..incoming = const [
        QuickTransferEntry(['预览.png'], false, 85),
        QuickTransferEntry(['没有预览.jpg'], false, 32),
        QuickTransferEntry(['说明.txt'], false, 24),
        QuickTransferEntry(['文档'], true, null),
        QuickTransferEntry(['文档', '目录内.txt'], false, 44),
      ];
    addTearDown(transfer.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: SizedBox(
            width: 375,
            child: QuickTransferPanel(
              controller: transfer,
              readClipboardFiles: () async => [],
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('预览.png'), findsNothing);
    expect(find.text('没有预览.jpg'), findsOneWidget);
    expect(find.text('说明.txt'), findsOneWidget);
    expect(find.text('目录内.txt'), findsNothing);
    expect(transfer.requests, {'预览.png', '没有预览.jpg'});

    await tester.tap(find.byTooltip('切换到列表'));
    await tester.pump();
    expect(find.text('预览.png'), findsOneWidget);
    expect(find.byTooltip('移除 预览.png'), findsNothing);
    await tester.tap(find.text('文档'));
    await tester.pump();
    expect(find.text('目录内.txt'), findsOneWidget);
    expect(find.text('保存位置'), findsOneWidget);
    expect(find.byType(Checkbox), findsNothing);
    expect(find.text('此发送端需要整批接收'), findsOneWidget);
    expect(find.text('接收文件'), findsNWidgets(2)); // Header and action.
    await tester.tap(find.byTooltip('切换到缩略图'));
    await tester.pumpAndSettle();
    expect(find.byType(Image), findsOneWidget);
  });

  testWidgets(
    'incoming files can be selected in either view before accepting',
    (tester) async {
      final transfer = _ReviewTransfer(supportsSelection: true)
        ..visible = true
        ..stage = QuickTransferStage.review
        ..incoming = const [
          QuickTransferEntry(['文档'], true, null),
          QuickTransferEntry(['文档', '第一.txt'], false, 10),
          QuickTransferEntry(['文档', '第二.txt'], false, 20),
          QuickTransferEntry(['其他.txt'], false, 30),
        ];
      addTearDown(transfer.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(splashFactory: NoSplash.splashFactory),
          home: Scaffold(
            body: SizedBox(
              width: 375,
              child: QuickTransferPanel(
                controller: transfer,
                readClipboardFiles: () async => [],
              ),
            ),
          ),
        ),
      );
      final accept = find.ancestor(
        of: find.text('接收文件'),
        matching: find.byWidgetPredicate((widget) => widget is FilledButton),
      );
      expect(tester.widget<FilledButton>(accept).onPressed, isNull);
      await tester.tap(find.text('全选'));
      await tester.pump();
      expect(transfer.incomingSelection, transfer.incoming.toSet());
      await tester.tap(find.text('取消全选'));
      await tester.pump();
      expect(tester.widget<FilledButton>(accept).onPressed, isNull);

      await tester.tap(find.byTooltip('选择 文档'));
      await tester.pump();
      expect(transfer.incomingSelection, transfer.incoming.take(3).toSet());
      await tester.tap(find.byTooltip('切换到列表'));
      await tester.pump();
      await tester.tap(find.text('文档'));
      await tester.pump();
      await tester.tap(find.byTooltip('选择 文档/第一.txt'));
      await tester.pump();
      expect(transfer.incomingSelection, {
        transfer.incoming[0],
        transfer.incoming[2],
      });
      final folderCheckbox = find.descendant(
        of: find.byTooltip('选择 文档'),
        matching: find.byType(Checkbox),
      );
      expect(tester.widget<Checkbox>(folderCheckbox).value, isNull);
      await tester.ensureVisible(accept);
      await tester.tap(accept);
      expect(transfer.submittedDestination, transfer.destination);
    },
  );

  testWidgets('the file and folder buttons use their native pickers', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(280, 850);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final root = Directory.systemTemp.createTempSync(
      'lightly-transfer-picker-',
    );
    addTearDown(() => root.deleteSync(recursive: true));
    final file = File('${root.path}/要发送.txt')..writeAsStringSync('test');
    final folder = Directory('${root.path}/要发送的文件夹')..createSync();
    File('${folder.path}/其他.txt').writeAsStringSync('test');
    final transfer = QuickTransferController(privateWindow: true)
      ..visible = true;
    addTearDown(transfer.dispose);

    final windows = Platform.isWindows;
    final channel = MethodChannel(
      windows ? 'clear_download/browser' : 'clear_download/linux_files',
    );
    final messenger = tester.binding.defaultBinaryMessenger;
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (calls.length == 1) return null;
      if (calls.length == 2) return [file.path];
      return windows ? [folder.path] : folder.path;
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: QuickTransferPanel(
            controller: transfer,
            readClipboardFiles: () async => [],
          ),
        ),
      ),
    );

    final filesButton = find.text('选择文件');
    final folderButton = find.text('选择文件夹');
    final fileControl = find.ancestor(
      of: filesButton,
      matching: find.byWidgetPredicate((widget) => widget is FilledButton),
    );
    final folderControl = find.ancestor(
      of: folderButton,
      matching: find.byWidgetPredicate((widget) => widget is OutlinedButton),
    );
    expect(find.text('Ctrl+V'), findsOneWidget);
    expect(
      tester.getSize(fileControl).width,
      tester.getSize(folderControl).width,
    );
    expect(
      tester.getTopLeft(fileControl).dy,
      tester.getTopLeft(folderControl).dy,
    );
    await tester.tap(filesButton);
    await tester.pump();
    expect(transfer.sources, isEmpty);

    await tester.runAsync(() async {
      await tester.tap(filesButton);
      for (var i = 0; i < 50 && transfer.sources.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pump();
    expect(find.text('要发送.txt'), findsOneWidget);
    expect(find.text('允许跨网段接收'), findsNothing);
    expect(find.text('配对码（选填）'), findsOneWidget);

    await tester.runAsync(() async {
      await tester.tap(folderButton);
      for (var i = 0; i < 50 && transfer.sources.length < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pump();
    expect(find.text('要发送的文件夹'), findsOneWidget);
    expect(
      calls.map((call) => call.method),
      windows
          ? List.filled(3, 'pickQuickTransferPaths')
          : ['transferFiles', 'transferFiles', 'transferFolder'],
    );
    if (windows) {
      expect(calls.map((call) => (call.arguments as Map)['folder']), [
        false,
        false,
        true,
      ]);
    }
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isWindows && !Platform.isLinux);

  testWidgets('sending records can be removed without interrupting peers', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 650);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final failed = QuickTransferPeer('PPG-AN00', totalBytes: 1000)
      ..status = '传输失败'
      ..bytes = 123;
    final completed = QuickTransferPeer('PPG-AN00', totalBytes: 0)
      ..status = '已完成';
    final canceled = QuickTransferPeer('另一台手机')..status = '对方已取消';
    final sending = QuickTransferPeer('正在接收的手机', totalBytes: 1024)
      ..status = '正在发送'
      ..bytes = 342;
    final waiting = QuickTransferPeer('等待确认的手机', totalBytes: 1024);
    final transfer = QuickTransferController(privateWindow: true)
      ..visible = true
      ..stage = QuickTransferStage.sharing;
    transfer.peers.addAll([failed, completed, canceled, sending, waiting]);
    addTearDown(transfer.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: QuickTransferPanel(
            controller: transfer,
            readClipboardFiles: () async => [],
          ),
        ),
      ),
    );

    final remove = find.byTooltip('删除记录');
    final clear = find.widgetWithText(TextButton, '清空记录');
    expect(find.text('12.30%'), findsOneWidget);
    expect(find.text('100.00%'), findsOneWidget);
    expect(find.text('33.40%'), findsOneWidget);
    expect(find.text('0.00%'), findsOneWidget);
    final sendingBar = tester.widget<LinearProgressIndicator>(
      find.descendant(
        of: find.byKey(ObjectKey(sending)),
        matching: find.byType(LinearProgressIndicator),
      ),
    );
    expect(sendingBar.value, 342 / 1024);
    expect(sendingBar.semanticsValue, '33.40%');
    expect(remove, findsNWidgets(3));
    await tester.tap(
      find.descendant(of: find.byKey(ObjectKey(failed)), matching: remove),
    );
    await tester.pump();
    expect(transfer.peers, [completed, canceled, sending, waiting]);
    expect(find.text('PPG-AN00'), findsOneWidget);

    await tester.tap(clear);
    await tester.pump();
    expect(transfer.peers, [sending, waiting]);
    expect(remove, findsNothing);
    expect(find.text('33.40%'), findsOneWidget);
    expect(tester.widget<TextButton>(clear).onPressed, isNull);
    expect(transfer.stage, QuickTransferStage.sharing);
    expect(find.text('停止发送'), findsOneWidget);
  });

  test(
    'publishes received items directly and keeps existing same-name items',
    () async {
      final root = Directory.systemTemp.createTempSync('lightly-publish-');
      addTearDown(() => root.deleteSync(recursive: true));
      final staging = root.createTempSync('.lightly-transfer-');
      File('${root.path}/报告.txt').writeAsStringSync('existing');
      Directory('${root.path}/资料').createSync();
      File('${root.path}/资料/现有.txt').writeAsStringSync('existing folder');
      File('${staging.path}/报告.txt').writeAsStringSync('new');
      File('${staging.path}/报告 (2).txt').writeAsStringSync('original name');
      Directory('${staging.path}/资料/空目录').createSync(recursive: true);
      File('${staging.path}/资料/明细 #%25.txt').writeAsStringSync('nested');

      final names = publishQuickTransferFiles(staging, root, [
        const QuickTransferEntry(['报告.txt'], false, 3),
        const QuickTransferEntry(['报告 (2).txt'], false, 13),
        const QuickTransferEntry(['资料'], true, null),
        const QuickTransferEntry(['资料', '空目录'], true, null),
        const QuickTransferEntry(['资料', '明细 #%25.txt'], false, 6),
      ]);
      expect(names, ['报告 (3).txt', '报告 (2).txt', '资料 (2)']);
      expect(staging.listSync(), isEmpty);
      expect(File('${root.path}/报告.txt').readAsStringSync(), 'existing');
      expect(File('${root.path}/报告 (3).txt').readAsStringSync(), 'new');
      expect(
        File('${root.path}/资料/现有.txt').readAsStringSync(),
        'existing folder',
      );
      expect(Directory('${root.path}/资料 (2)/空目录').existsSync(), isTrue);
      expect(
        File('${root.path}/资料 (2)/明细 #%25.txt').readAsStringSync(),
        'nested',
      );

      final transfer = QuickTransferController(privateWindow: true);
      addTearDown(transfer.dispose);
      final details = await transfer.readHistoryFiles((
        name: '发送设备',
        folder: root.path,
        files: 3,
        bytes: 22,
        at: DateTime(2026, 11, 27),
        items: names,
      ));
      expect(details!.map((entry) => entry.path.join('/')), [
        '报告 (2).txt',
        '报告 (3).txt',
        '资料 (2)',
        '资料 (2)/明细 #%25.txt',
        '资料 (2)/空目录',
      ]);
    },
  );

  testWidgets('shortens a long destination and edits the complete path', (
    tester,
  ) async {
    final root = Directory.systemTemp.createTempSync('lightly-destination-');
    addTearDown(() => root.deleteSync(recursive: true));
    final historyFile = File('${root.path}/quick-transfer-history.json');
    final location = Directory.fromUri(
      Directory('${root.path}/很长的项目资料目录/接收文件/自选位置').uri,
    ).path;
    final transfer =
        QuickTransferController(privateWindow: false, historyFile: historyFile)
          ..visible = true
          ..stage = QuickTransferStage.review;
    addTearDown(transfer.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: SizedBox(
            width: 280,
            child: QuickTransferPanel(
              controller: transfer,
              readClipboardFiles: () async => [],
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('更改'));
    await tester.pump();
    expect(find.text('保存路径'), findsOneWidget);
    await tester.enterText(find.byType(TextField), location);
    await tester.tap(find.text('确认目录'));
    await tester.pump();
    expect(find.byTooltip(location), findsOneWidget);
    expect(find.text(location), findsNothing);
    expect(find.textContaining('自选位置'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('更改'));
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      location,
    );
    final reopened = QuickTransferController(
      privateWindow: false,
      historyFile: historyFile,
    );
    addTearDown(reopened.dispose);
    expect(reopened.destination, location);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('receiving history edits persist and keep received files', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(280, 650);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final root = Directory.systemTemp.createTempSync(
      'lightly-receive-history-',
    );
    addTearDown(() => root.deleteSync(recursive: true));
    final historyFile = File('${root.path}/quick-transfer-history.json');
    final received = Directory('${root.path}/已接收')..createSync();
    final receivedFile = File('${received.path}/照片.txt')
      ..writeAsStringSync('保留内容');
    Directory('${received.path}/资料').createSync();
    File('${received.path}/资料/明细.txt').writeAsStringSync('明细');
    Map<String, Object> receipt(String name, {String? folder}) => {
      'name': name,
      'folder': folder ?? received.path,
      'files': 1,
      'bytes': receivedFile.lengthSync(),
      'at': '2026-07-04T09:05:07',
    };
    final first = receipt('发送设备甲');
    final second = {
      ...receipt('发送设备乙'),
      'items': ['照片.txt'],
    };
    final newer = receipt('另一窗口收到的记录', folder: '${root.path}/已移走');
    historyFile.writeAsStringSync(jsonEncode([first, second]));
    final transfer = QuickTransferController(
      privateWindow: false,
      historyFile: historyFile,
    )..visible = true;
    addTearDown(transfer.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: QuickTransferPanel(
            controller: transfer,
            readClipboardFiles: () async => [],
          ),
        ),
      ),
    );
    await tester.tap(find.byTooltip('接收历史'));
    await tester.pump();
    expect(find.byTooltip('打开文件夹'), findsNWidgets(2));
    expect(find.textContaining('2026-07-04 09:05:07'), findsNWidgets(2));

    Finder action(String name, String tooltip) => find.descendant(
      of: find.widgetWithText(ListTile, name),
      matching: find.byTooltip(tooltip),
    );
    Future<void> expand(String name, String content) async {
      await tester.runAsync(() => tester.tap(action(name, '展开文件明细')));
      await tester.pump();
      for (var i = 0; i < 50 && find.text(content).evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
      }
      expect(find.text(content), findsOneWidget);
    }

    expect(find.text('照片.txt'), findsNothing);
    await expand('发送设备甲', '资料/明细.txt');
    expect(find.text('照片.txt'), findsOneWidget);
    await tester.tap(action('发送设备甲', '收起文件明细'));
    await tester.pump();
    expect(find.text('照片.txt'), findsNothing);

    historyFile.writeAsStringSync(jsonEncode([newer, first, second]));
    await tester.tap(action('发送设备甲', '删除记录'));
    await tester.pump();
    expect(find.text('发送设备甲'), findsNothing);
    expect(find.text('发送设备乙'), findsOneWidget);
    expect(find.text('另一窗口收到的记录'), findsOneWidget);
    await expand('另一窗口收到的记录', '找不到原保存目录');
    await expand('发送设备乙', '照片.txt');
    expect(find.text('资料/明细.txt'), findsNothing);
    final reopened = QuickTransferController(
      privateWindow: false,
      historyFile: historyFile,
    )..showHistory();
    addTearDown(reopened.dispose);
    expect(reopened.history.map((item) => item.name), ['另一窗口收到的记录', '发送设备乙']);

    await tester.tap(find.text('清空历史'));
    await tester.pump();
    expect(find.text('暂无接收记录'), findsOneWidget);
    expect(find.text('清空历史'), findsNothing);
    reopened.showHistory();
    expect(reopened.history, isEmpty);
    expect(receivedFile.readAsStringSync(), '保留内容');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the quick-transfer dock slides and resizes from its left edge', (
    tester,
  ) async {
    const channel = MethodChannel('clear_download/browser');
    final layouts = <Map>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'setQuickTransferLayout') {
        layouts.add(call.arguments as Map);
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final profile = Directory.systemTemp.createTempSync('lightly-transfer-ui-');
    addTearDown(() => profile.deleteSync(recursive: true));
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        home: Scaffold(
          body: BrowserHome(
            downloads: null,
            bookmarksFile: File('${profile.path}/bookmarks.json'),
          ),
        ),
      ),
    );
    await tester.pump();
    final lightning = find.byTooltip('文件快传');
    final downloads = find.byTooltip('打开下载标签页');
    expect(
      tester.getRect(lightning).left,
      closeTo(tester.getRect(downloads).right, 8),
    );
    expect(find.text('文件快传'), findsNothing);
    expect(layouts, isEmpty);
    await tester.runAsync(() async {
      final button = find.ancestor(
        of: lightning,
        matching: find.byType(IconButton),
      );
      tester.widget<IconButton>(button.first).onPressed!();
      await Future<void>.delayed(const Duration(milliseconds: 30));
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(QuickTransferPanel), findsOneWidget);
    expect(layouts.last['right'], inExclusiveRange(0, 370));
    expect(
      tester.getRect(find.byType(QuickTransferPanel)).right,
      greaterThan(800),
    );
    await tester.pump(const Duration(milliseconds: 220));
    expect(layouts.last['right'], 370);
    expect(find.text('发送文件'), findsNothing);
    expect(find.text('连接帮助'), findsNothing);
    expect(find.text('粘贴连接信息'), findsOneWidget);
    final grip = find.byKey(const ValueKey('quick-transfer-resize-handle'));
    await tester.drag(grip, const Offset(-70, 0));
    await tester.pump();
    final resized = layouts.last['right'] as int;
    expect(resized, closeTo(440, 1));
    expect(
      tester.getSize(find.byType(QuickTransferPanel)).width,
      closeTo(resized, 1),
    );
    expect(find.text('拖入文件或文件夹'), findsOneWidget);
    expect(find.text('选择文件'), findsOneWidget);
    expect(find.text('选择文件夹'), findsOneWidget);
    expect(layouts.last['drop'], isTrue);
    await tester.tap(find.byTooltip('收起快传'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(QuickTransferPanel), findsOneWidget);
    expect(layouts.last['right'], inExclusiveRange(0, resized));
    expect(layouts.last['drop'], isFalse);
    await tester.pumpAndSettle();
    expect(find.byType(QuickTransferPanel), findsNothing);
    expect(layouts.last['right'], 0);
    await tester.tap(lightning);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 230));
    expect(layouts.last['right'], resized);
    await tester.drag(grip, const Offset(250, 0));
    await tester.pump();
    expect(layouts.last['right'], 280);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(550, 650);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pump();
    await tester.drag(grip, const Offset(-70, 0));
    await tester.pump();
    expect(layouts.last['right'], closeTo(350, 1));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
