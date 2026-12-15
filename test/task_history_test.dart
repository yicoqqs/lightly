import 'dart:io';

import 'package:clear_download/main.dart' show DownloadTask;
import 'package:clear_download/task_history.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'recovery keeps removals, playback settings and progress even after snapshot compaction',
    () async {
      final directory = Directory.systemTemp.createTempSync('lightly-backup-');
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File.fromUri(directory.uri.resolve('tasks.json'));
      final store = TaskHistoryStore(file);
      final a = DownloadTask('a.mp4', 'HTTP')..state = 'complete';
      final b = DownloadTask('b.mp4', 'HTTP')..state = 'complete';
      await store.save([a.toRecord(), b.toRecord()]);
      a.playbackPositionMs = 632000;
      a.playbackTracks = (audio: 2, subtitle: 0, externalSubtitle: null);
      a.playbackRevision++;
      await store.savePlayback(a.recordId, a.playbackRecord());
      await store.save([a.toRecord()]);
      file.writeAsStringSync('[{');
      final recovered = TaskHistoryStore(file);
      expect(recovered.load(), [a.toRecord()]);
      expect(recovered.recoveredSnapshot, isTrue);
      await recovered.save([a.toRecord()]);
      a.playbackPositionMs = 650000;
      a.playbackRevision++;
      await recovered.savePlayback(a.recordId, a.playbackRecord());
      file.deleteSync();
      expect(TaskHistoryStore(file).load(), [a.toRecord()]);
      await recovered.save([]);
      file.writeAsStringSync('[');
      expect(TaskHistoryStore(file).load(), isEmpty);
    },
  );

  test(
    'damage during a session is preserved without blocking new snapshots',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'lightly-midwrite-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File.fromUri(directory.uri.resolve('tasks.json'));
      final store = TaskHistoryStore(file);
      await store.save([
        {'filename': 'first'},
      ]);
      file.writeAsBytesSync([91, 255]);
      await store.save([
        {'filename': 'second'},
      ]);
      expect(TaskHistoryStore(file).load().single['filename'], 'second');
      final original = directory.listSync().whereType<File>().singleWhere(
        (entry) => entry.path.startsWith('${file.path}.damaged-'),
      );
      expect(original.readAsBytesSync(), [91, 255]);
      file.writeAsStringSync('[');
      expect(TaskHistoryStore(file).load().single['filename'], 'second');
    },
  );
  test(
    'backup mirrors the latest successful snapshot and skips damaged data',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'lightly-snapshot-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File('${directory.path}/tasks.json');
      final store = TaskHistoryStore(file);
      for (final name in ['A', 'B', 'C']) {
        await store.save([
          {'filename': name},
        ]);
      }
      file.writeAsStringSync('[{');
      final recovered = TaskHistoryStore(file);
      expect(recovered.load().single['filename'], 'C');
      await recovered.save([
        {'filename': 'D'},
      ]);
      expect(TaskHistoryStore(file).load().single['filename'], 'D');
    },
  );

  test(
    'checkpoints merge by task, survive restart and clear without rewriting all tasks',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'lightly-progress-',
      );
      addTearDown(() => directory.deleteSync(recursive: true));
      final file = File('${directory.path}/tasks.json');
      final store = TaskHistoryStore(file);
      final a = DownloadTask('same.mp4', 'HTTP')..playbackPositionMs = 5000;
      final b = DownloadTask('same.mp4', 'HTTP');
      await store.save([a.toRecord(), b.toRecord()]);
      final before = file.readAsBytesSync();
      a.playbackTracks = (audio: 3, subtitle: 0, externalSubtitle: null);
      Future<void> checkpoint(DownloadTask task, int ms) {
        task.playbackPositionMs = ms;
        task.playbackRevision++;
        return store.savePlayback(task.recordId, task.playbackRecord());
      }

      await Future.wait([
        checkpoint(a, 10000),
        checkpoint(b, 20000),
        checkpoint(a, 15000),
      ]);
      expect(file.readAsBytesSync(), before);
      final after = TaskHistoryStore(
        file,
      ).load().map(DownloadTask.fromRecord).toList();
      expect(after.first.playbackTracks, a.playbackTracks);
      expect(after.map((t) => t.playbackPositionMs), [15000, 20000]);
      final sidecar = File('${file.path}.progress');
      final prior = sidecar.readAsBytesSync();
      a.playbackTracks = null;
      await checkpoint(a, 0);
      final cleared = DownloadTask.fromRecord(
        TaskHistoryStore(file).load().first,
      );
      expect(cleared.playbackPositionMs, 0);
      expect(cleared.playbackTracks, isNull);
      await store.save([a.toRecord()]);
      expect(sidecar.existsSync(), isFalse);
      sidecar.writeAsBytesSync(prior);
      expect(
        DownloadTask.fromRecord(
          TaskHistoryStore(file).load().single,
        ).playbackPositionMs,
        0,
      );
      await Future.wait([
        store.save([a.toRecord()]),
        checkpoint(a, 27000),
      ]);
      expect(TaskHistoryStore(file).load().single['playbackPositionMs'], 27000);
      await store.save([]);
      expect(TaskHistoryStore(file).load(), isEmpty);
      expect(sidecar.existsSync(), isFalse);
    },
  );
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
