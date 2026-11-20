import 'dart:io';

import 'package:clear_download/task_folder.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('creates nested download folders within the destination', () async {
    final root = Directory.systemTemp.createTempSync('clear_download_tree_');
    addTearDown(() => root.deleteSync(recursive: true));
    final folder = await createDownloadSubdirectory(root, [
      '资料',
      '../外部',
      'NUL',
    ]);
    expect(folder.existsSync(), isTrue);
    expect(
      folder.path,
      [
        await root.resolveSymbolicLinks(),
        '资料',
        '.._外部',
        '_NUL',
      ].join(Platform.pathSeparator),
    );
  });

  test('relative magnet metadata opens the configured download folder', () {
    final destination = Directory.systemTemp.createTempSync(
      'clear_download_folder_',
    );
    addTearDown(() => destination.deleteSync(recursive: true));
    final folder = folderForTask(
      downloadDirectory: destination.path,
      outputPath: '[METADATA]example',
    );
    expect(folder.path, destination.path);
  });

  test('nested and absolute file paths open their actual parent folder', () {
    final destination = Directory.systemTemp.createTempSync(
      'clear_download_folder_',
    );
    addTearDown(() => destination.deleteSync(recursive: true));
    final nested = Directory(
      '${destination.path}${Platform.pathSeparator}movie',
    )..createSync();
    expect(
      folderForTask(
        downloadDirectory: destination.path,
        outputPath: 'movie${Platform.pathSeparator}video.mkv',
      ).path,
      nested.path,
    );
    expect(
      folderForTask(
        downloadDirectory: destination.path,
        outputPath: '${nested.path}${Platform.pathSeparator}video.mkv',
      ).path,
      nested.path,
    );
  });

  test('reveals the partial file until the final output exists', () async {
    final destination = Directory.systemTemp.createTempSync(
      'clear_download_reveal_',
    );
    addTearDown(() => destination.deleteSync(recursive: true));
    final separator = Platform.pathSeparator;
    const gid = 'http-test-1';
    final partial = File('${destination.path}$separator$gid.clear-part')
      ..createSync();
    final output = File('${destination.path}$separator中文, 视频.mp4');
    const channel = MethodChannel('clear_download/explorer');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    final selections = <String>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'select');
      selections.add(call.arguments as String);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    await revealTaskInExplorer(
      downloadDirectory: destination.path,
      outputPath: '中文, 视频.mp4',
      gid: gid,
    );
    output.createSync();
    await revealTaskInExplorer(
      downloadDirectory: destination.path,
      outputPath: output.path,
      gid: gid,
    );
    expect(selections, [partial.path, output.path]);
  });
}
