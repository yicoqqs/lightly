import 'dart:io';

import 'package:clear_download/download_engine.dart';
import 'package:clear_download/download_settings.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordingEngine extends DownloadEngine {
  final calls = <(String, List<Object?>)>[];

  @override
  Future<dynamic> call(String method, [List<Object?> params = const []]) async {
    calls.add((method, params));
  }
}

void main() {
  test('old or unknown verification settings default to smart', () {
    for (final raw in [null, false, 'legacy', 1]) {
      final settings = DownloadSettings.fromJson({
        if (raw != null) 'httpVerification': raw,
      });
      expect(settings.httpVerification, HttpVerification.smart);
      expect(settings.toJson()['httpVerification'], 'smart');
    }
  });

  test('verification RPC sends exactly one mode string', () async {
    final engine = _RecordingEngine();
    addTearDown(engine.dispose);
    await engine.setHttpVerification(HttpVerification.strict);
    await engine.setHttpVerification(HttpVerification.smart);
    expect(engine.calls.map((call) => call.$1), [
      'setHttpVerification',
      'setHttpVerification',
    ]);
    expect(engine.calls.map((call) => call.$2), [
      ['strict'],
      ['smart'],
    ]);
  });

  test('download settings survive disk reload', () {
    final directory = Directory.systemTemp.createTempSync(
      'clear_download_settings_',
    );
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File(
      '${directory.path}${Platform.pathSeparator}settings.json',
    );
    final store = DownloadSettingsStore(file);
    store.save(DownloadSettings(directory: directory.path, connections: 4));
    store.save(
      DownloadSettings(
        directory: directory.path,
        connections: 32,
        taskLimit: 50,
        httpVerification: HttpVerification.strict,
      ),
    );
    final reopened = DownloadSettingsStore(file).load();
    expect(reopened.directory, directory.path);
    expect(reopened.connections, 32);
    expect(reopened.taskLimit, 50);
    expect(reopened.httpVerification, HttpVerification.strict);
  });

  test('completed view writes merge with the latest local preference', () {
    final directory = Directory.systemTemp.createTempSync('completed_view_');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/settings.json');
    final first = DownloadSettingsStore(file);
    final second = DownloadSettingsStore(file);
    expect(
      first.loadCompletedView(),
      (sort: CompletedSort.completionTime, byFolder: true),
    );
    first.saveCompletedView(sort: CompletedSort.nameAscending);
    second.saveCompletedView(byFolder: false);
    first.save(DownloadSettings(directory: directory.path, connections: 4));

    expect(
      DownloadSettingsStore(file).loadCompletedView(),
      (sort: CompletedSort.nameAscending, byFolder: false),
    );
    File('${directory.path}/completed-view.json').writeAsStringSync(
      '{"sort":"unknown","byFolder":"unknown"}',
    );
    expect(
      second.loadCompletedView(),
      (sort: CompletedSort.completionTime, byFolder: true),
    );
  });

  test('download directory must be absolute', () {
    expect(isValidDownloadDirectory('relative/folder'), isFalse);
    expect(isValidDownloadDirectory(Directory.systemTemp.path), isTrue);
  });
}
