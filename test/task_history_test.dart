import 'dart:io';

import 'package:clear_download/main.dart' show DownloadTask;
import 'package:clear_download/task_history.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('playback position survives completion and history reload', () async {
    final store = TaskHistoryStore.memory();
    final original = DownloadTask.fromRecord({
      'source': 'https://example.com/video.mp4',
      'state': 'active',
    });
    expect(original.playbackPositionMs, 0);
    original.playbackPositionMs = 43210;
    await store.save([original.toRecord()]);
    final completed = DownloadTask.fromRecord(store.load().single)
      ..state = 'complete'
      ..outputPath = 'video.mp4';
    expect(completed.playbackPositionMs, 43210);

    await store.save([completed.toRecord()]);
    final reopened = DownloadTask.fromRecord(store.load().single);
    expect(reopened.playbackPositionMs, 43210);
    reopened.playbackPositionMs = 0;
    expect(reopened.toRecord(), isNot(contains('playbackPositionMs')));
  });

  test(
    'tracks are stored with the task and distinguish disabled subtitles',
    () async {
      final store = TaskHistoryStore.memory();
      final task = DownloadTask('https://example.com/video.mkv', 'HTTP');
      task.playbackTracks = (audio: 2, subtitle: 0, externalSubtitle: null);
      await store.save([task.toRecord()]);
      final downloaded = DownloadTask.fromRecord(store.load().single)
        ..state = 'complete'
        ..outputPath = 'video.mkv';
      expect(downloaded.playbackTracks, task.playbackTracks);

      downloaded.playbackTracks = (
        audio: 2,
        subtitle: null,
        externalSubtitle: '字幕.ass',
      );
      await store.save([downloaded.toRecord()]);
      expect(
        DownloadTask.fromRecord(store.load().single).playbackTracks,
        downloaded.playbackTracks,
      );
    },
  );

  test('task history survives disk reload and can be updated', () async {
    final directory = Directory.systemTemp.createTempSync(
      'clear_download_history_',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}${Platform.pathSeparator}tasks.json');
    final store = TaskHistoryStore(file);
    final first = store.save([
      {'source': 'https://example.com/one.zip', 'state': 'waiting'},
    ]);
    final latest = store.save([
      {'source': 'https://example.com/one.zip', 'state': 'complete'},
    ]);
    await Future.wait([first, latest]);
    final reopened = TaskHistoryStore(file);
    expect(reopened.load().single['state'], 'complete');
  });
}
