import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:clear_download/browser_sync.dart';
import 'package:clear_download/browser_sync_state.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemoryGist extends GistSyncApi {
  _MemoryGist() : super('github', 'fixture-key', 'fixture-id');
  final files = <String, String>{};
  final writtenNames = <String>[];
  int requests = 0;
  bool offline = false;
  bool loseResponse = false;
  int heldReads = 0;
  Completer<void>? gate;

  void concurrentReads() {
    heldReads = 2;
    gate = Completer<void>();
  }

  @override
  Future<Map<String, dynamic>> request(
    String method, [
    String? content,
    String fileName = syncFileName,
  ]) async {
    requests++;
    if (offline) throw SyncFailure('offline');
    if (method == 'PATCH') {
      writtenNames.add(fileName);
      files[fileName] = content!;
      if (loseResponse) {
        loseResponse = false;
        throw SyncFailure('response lost');
      }
    }
    final snapshot = <String, dynamic>{
      'files': {
        for (final entry in files.entries) entry.key: {'content': entry.value},
      },
    };
    if (method == 'GET' && heldReads > 0) {
      heldReads--;
      if (heldReads == 0) gate!.complete();
      await gate!.future;
    }
    return snapshot;
  }

  Future<SyncState> state() async {
    var state = SyncState();
    for (final entry in files.entries.where(
      (entry) => entry.key.startsWith(syncDevicePrefix),
    )) {
      state = state.merge(
        SyncState.fromJson(
          await SyncCipher.decrypt(entry.value, 'fixture-password'),
        ),
      );
    }
    return state;
  }
}

class _Fixture {
  final root = Directory.systemTemp.createTempSync('sync_clients_');
  final gist = _MemoryGist();
  final clients = <BrowserSync>[];
  final passwords = <String, Map<String, dynamic>>{};
  bool failSyncCredentialDelete = false;

  _Fixture() {
    const vault = MethodChannel('clear_download/browser_passwords');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(vault, (call) async {
      final args = call.arguments as Map?;
      switch (call.method) {
        case 'list':
          return [
            for (final entry in passwords.entries)
              if (entry.key != syncCredentialId)
                {
                  'id': entry.key,
                  'site': entry.value['site'],
                  'username': entry.value['username'],
                },
          ];
        case 'read':
          return passwords[args!['id']]?['password'];
        case 'save':
          passwords[args!['id'] as String] = Map<String, dynamic>.from(args);
          return null;
        case 'delete':
          if (args!['id'] == syncCredentialId && failSyncCredentialDelete) {
            throw PlatformException(code: 'fixture_delete_failed');
          }
          passwords.remove(args['id']);
          return null;
      }
      throw MissingPluginException();
    });
    addTearDown(() {
      for (final client in clients) {
        client.dispose();
      }
      messenger.setMockMethodCallHandler(vault, null);
      root.deleteSync(recursive: true);
    });
  }

  BrowserSync client(String name) {
    final directory = Directory('${root.path}/$name')
      ..createSync(recursive: true);
    final sync =
        BrowserSync(
            directory,
            apiFactory: (_, _, _) => gist,
            clearLocalPasswords: () async {
              if (failSyncCredentialDelete) {
                throw PlatformException(code: 'fixture_delete_failed');
              }
              passwords.clear();
            },
          )
          ..token = 'fixture-key'
          ..gistId = 'fixture-id'
          ..password = 'fixture-password'
          ..automatic = false
          ..loaded = true;
    clients.add(sync);
    return sync;
  }

  File file(BrowserSync client, String name) =>
      File('${client.directory.path}/$name');
  void write(BrowserSync client, String name, Object data) =>
      file(client, name).writeAsStringSync(jsonEncode(data));
  dynamic read(BrowserSync client, String name) =>
      jsonDecode(file(client, name).readAsStringSync());
  Future<void> sync(BrowserSync client, {bool? local}) async {
    await client.synchronize(preferLocal: local);
    expect(client.status, '同步成功');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Disconnect clears local bookmarks settings history and passwords without cloud requests',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      await a.configure(
        newPlatform: 'github',
        newId: 'fixture-id',
        newToken: 'fixture-key',
        newPassword: 'fixture-password',
        newAutomatic: false,
      );
      f.passwords['login'] = {
        'site': 'https://example.com',
        'username': 'alice',
        'password': 'keep-login',
      };
      f.write(a, 'bookmarks.json', {'https://example.com': 'Keep bookmark'});
      f.write(a, 'browser-settings.json', {'homeUrl': 'https://example.com'});
      f.write(a, 'browser-history.json', [
        {
          'url': 'https://example.com',
          'title': 'Old visit',
          'time': '2026-11-18T00:00:00Z',
        },
      ]);
      f.write(a, 'settings.json', {
        'connections': 20,
        'directory': 'D:/old-downloads',
      });
      f.file(a, 'downloaded.zip').writeAsStringSync('keep downloaded file');
      f.gist.files['remote-file'] = 'keep remote';
      for (final name in [
        'sync-device.json',
        'sync-baseline.json',
        'sync-state-v2.json',
        'sync-outbox-v2.json',
        'sync-pending.json',
        'sync-config.json.123.tmp',
        'sync-state-v2.json.lock',
      ]) {
        f.file(a, name).writeAsStringSync('fixture');
      }
      await a.disconnect();
      expect(a.configured, isFalse);
      expect(a.hasLocalSyncInfo, isFalse);
      expect([a.token, a.password, a.gistId], ['', '', '']);
      expect(a.lastSync, isNull);
      expect(a.nextSync, isNull);
      expect(f.passwords.containsKey(syncCredentialId), isFalse);
      expect(f.passwords, isEmpty);
      expect(f.read(a, 'bookmarks.json')['bookmarks'], isEmpty);
      expect(f.read(a, 'browser-settings.json'), {
        'homeUrl': null,
        'openHomeInNewTabs': false,
        'recordHistory': true,
      });
      expect(f.read(a, 'browser-history.json'), isEmpty);
      expect(f.read(a, 'settings.json')['connections'], 8);
      expect(
        f.read(a, 'settings.json')['directory'],
        isNot('D:/old-downloads'),
      );
      expect(
        f.file(a, 'downloaded.zip').readAsStringSync(),
        'keep downloaded file',
      );
      expect(f.gist.requests, 0);
      expect(f.gist.files, {'remote-file': 'keep remote'});
      final remaining = a.directory
          .listSync()
          .map((entry) => entry.path.split(Platform.pathSeparator).last)
          .toSet();
      expect(remaining.where((name) => name.startsWith('sync-')), {'sync-run'});
      await a.disconnect(); // Repeated disconnect is safe.
      expect(a.hasLocalSyncInfo, isFalse);
    },
  );

  test(
    'Cached windows cannot upload after disconnect or after reconnection to the same Gist',
    () async {
      final f = _Fixture();
      final a = f.client('shared');
      await a.configure(
        newPlatform: 'github',
        newId: 'fixture-id',
        newToken: 'fixture-key',
        newPassword: 'fixture-password',
        newAutomatic: false,
      );
      final b = f.client('shared');
      await b.initialize();
      final c = f.client('shared');
      await c.initialize();
      expect(b.configured, isTrue);
      expect(c.configured, isTrue);
      final generation = f.read(a, 'sync-config.json')['generation'];
      await a.disconnect();
      await b.synchronize();
      expect(b.configured, isFalse);
      await a.configure(
        newPlatform: 'github',
        newId: 'fixture-id',
        newToken: 'fixture-key',
        newPassword: 'fixture-password',
        newAutomatic: false,
      );
      expect(f.read(a, 'sync-config.json')['generation'], isNot(generation));
      await c.synchronize();
      expect(c.configured, isFalse);
      expect(a.configured, isTrue);
      expect(f.gist.requests, 0);
      expect(f.passwords.containsKey(syncCredentialId), isTrue);
    },
  );

  test(
    'Credential deletion failure keeps a durable disabled marker and can be retried',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      await a.configure(
        newPlatform: 'github',
        newId: 'fixture-id',
        newToken: 'fixture-key',
        newPassword: 'fixture-password',
        newAutomatic: false,
      );
      f.failSyncCredentialDelete = true;
      await expectLater(a.disconnect(), throwsA(isA<SyncFailure>()));
      expect(a.configured, isFalse);
      expect(a.hasLocalSyncInfo, isTrue);
      expect(f.read(a, 'sync-config.json'), {
        'disconnected': true,
        'automatic': false,
        'clearUserData': true,
      });
      final restart = f.client('a');
      await restart.initialize();
      expect(restart.configured, isFalse);
      expect(restart.nextSync, isNull);
      expect(f.gist.requests, 0);
      f.failSyncCredentialDelete = false;
      await a.disconnect();
      expect(a.hasLocalSyncInfo, isFalse);
      expect(f.passwords.containsKey(syncCredentialId), isFalse);
    },
  );

  test(
    'Large bookmark state includes icons and compresses below the Gist limit',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      final b = f.client('b');
      final icons = 'A' * 1100000;
      final entries = {
        for (var i = 0; i < 4000; i++)
          'https://example.com/articles/$i': 'Bookmark $i',
      };
      f.write(a, 'bookmarks.json', {
        'bookmarks': entries,
        'defaultFolderId': '\u0000',
        'folders': ['\u0000'],
        'locations': <String, String>{},
        'icons': {'https://example.com': icons},
      });
      await f.sync(a);
      final encrypted = f.gist.files.values.single;
      expect(utf8.encode(encrypted).length, lessThan(maxSyncFileBytes));
      expect((jsonDecode(encrypted) as Map)['version'], 2);
      final state = await f.gist.state();
      expect(
        state.records.keys.any(
          (key) => (jsonDecode(key) as List).contains('icons'),
        ),
        isTrue,
      );
      expect(
        (f.read(a, 'bookmarks.json') as Map)['icons']['https://example.com'] ==
            icons,
        isTrue,
      );
      await f.sync(b);
      final remoteBookmarks = f.read(b, 'bookmarks.json') as Map;
      expect((remoteBookmarks['bookmarks'] as Map).length, 4000);
      expect(remoteBookmarks['icons']['https://example.com'] == icons, isTrue);
      (remoteBookmarks['bookmarks'] as Map)['https://example.com/articles/1'] =
          'Changed on B';
      remoteBookmarks['icons']['https://example.com'] = 'updated-site-icon';
      f.write(b, 'bookmarks.json', remoteBookmarks);
      await f.sync(b);
      await f.sync(a);
      final updated = f.read(a, 'bookmarks.json') as Map;
      expect(
        updated['bookmarks']['https://example.com/articles/1'],
        'Changed on B',
      );
      expect(updated['icons']['https://example.com'], 'updated-site-icon');
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'Compressed ciphertext authenticates its contents and old uncompressed files remain readable',
    () async {
      final large = {'records': 'compress-me-' * 20000};
      final encrypted = await SyncCipher.encrypt(large, 'fixture-password');
      expect((jsonDecode(encrypted) as Map)['version'], 2);
      expect(await SyncCipher.decrypt(encrypted, 'fixture-password'), large);
      await expectLater(
        SyncCipher.decrypt(encrypted, 'wrong-password'),
        throwsA(anything),
      );
      final small = await SyncCipher.encrypt({
        'legacy': true,
      }, 'fixture-password');
      expect((jsonDecode(small) as Map)['version'], 1);
      expect(await SyncCipher.decrypt(small, 'fixture-password'), {
        'legacy': true,
      });
    },
  );

  test('Authenticated encryption rejects wrong keys and tampering', () async {
    final data = {
      'file:browser-settings.json': {'recordHistory': false},
    };
    final encrypted = await SyncCipher.encrypt(data, 'fixture-password');
    expect(encrypted, isNot(contains('recordHistory')));
    expect(await SyncCipher.decrypt(encrypted, 'fixture-password'), data);
    await expectLater(
      SyncCipher.decrypt(encrypted, 'wrong-password'),
      throwsA(anything),
    );
    final corrupt = jsonDecode(encrypted) as Map;
    final bytes = base64Decode(corrupt['data'] as String)..[0] ^= 1;
    corrupt['data'] = base64Encode(bytes);
    await expectLater(
      SyncCipher.decrypt(jsonEncode(corrupt), 'fixture-password'),
      throwsA(anything),
    );
  });

  test(
    'Unchanged sync writes no data, while credentials and deletion sync securely',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      f.write(a, 'browser-settings.json', {'recordHistory': false});
      f.passwords['fixture'] = {
        'site': 'https://example.com',
        'username': 'user',
        'password': 'fixture-secret',
      };
      await f.sync(a);
      final checkpoint = f.file(a, 'sync-state-v2.json').readAsStringSync();
      expect(checkpoint, isNot(contains('fixture-secret')));
      final writes = f.gist.writtenNames.length;
      await f.sync(a);
      expect(f.gist.writtenNames.length, writes);
      expect(f.file(a, 'sync-state-v2.json').readAsStringSync(), checkpoint);
      f.passwords.clear();
      await f.sync(a);
      final state = await f.gist.state();
      expect(
        expandSyncRecords(
          state.values(),
        ).keys.where((key) => key.startsWith('login:')),
        isEmpty,
      );
      expect(
        state.records.values.any(
          (versions) => versions.any((item) => item['deleted'] == true),
        ),
        isTrue,
      );
      f.gist.offline = true;
      f.write(a, 'browser-settings.json', {'recordHistory': true});
      await a.synchronize();
      expect(a.status, 'offline');
      expect(f.read(a, 'browser-settings.json'), {'recordHistory': true});
    },
  );

  test(
    'Legacy data migrates once without overwriting its source; device identity survives restart',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      final legacy = await SyncCipher.encrypt({
        'file:browser-settings.json': {'homeUrl': 'legacy'},
      }, 'fixture-password');
      f.gist.files[syncFileName] = legacy;
      await f.sync(a);
      expect(f.read(a, 'browser-settings.json'), {'homeUrl': 'legacy'});
      expect(f.gist.files[syncFileName], legacy);
      expect(f.gist.writtenNames.single, startsWith(syncDevicePrefix));
      final id = f.read(a, 'sync-device.json');
      final restarted = f.client('a');
      await f.sync(restarted);
      expect(f.read(restarted, 'sync-device.json'), id);
      expect(f.gist.writtenNames, hasLength(1));
    },
  );

  test(
    'Simultaneous uploads preserve both files and converge on both devices',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      final b = f.client('b');
      f.write(a, 'browser-settings.json', {'homeUrl': 'local-a'});
      f.write(b, 'browser-settings.json', {'recordHistory': false});
      f.write(a, 'bookmarks.json', {'https://a.test': 'A'});
      f.write(b, 'bookmarks.json', {'https://b.test': 'B'});
      f.gist.concurrentReads();
      await Future.wait([f.sync(a), f.sync(b)]);
      expect(f.gist.files, hasLength(2));
      expect(f.gist.writtenNames.toSet(), hasLength(2));
      await f.sync(a);
      await f.sync(b);
      for (final client in [a, b]) {
        expect(f.read(client, 'browser-settings.json'), {
          'homeUrl': 'local-a',
          'recordHistory': false,
        });
        expect((f.read(client, 'bookmarks.json') as Map)['bookmarks'], {
          'https://a.test': 'A',
          'https://b.test': 'B',
        });
      }
    },
  );

  test(
    'Concurrent same-field edits remain conflicts until explicitly resolved',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      final b = f.client('b');
      f.write(a, 'browser-settings.json', {
        'homeUrl': 'choice-a',
        'recordHistory': true,
      });
      f.write(b, 'browser-settings.json', {
        'homeUrl': 'choice-b',
        'recordHistory': false,
      });
      f.gist.concurrentReads();
      await Future.wait([f.sync(a), f.sync(b)]);
      final cloud = Map<String, String>.of(f.gist.files);
      final checkpoint = f.file(a, 'sync-state-v2.json').readAsStringSync();
      await a.synchronize();
      expect(a.conflicts, hasLength(2));
      expect(f.gist.files, cloud);
      expect(f.file(a, 'sync-state-v2.json').readAsStringSync(), checkpoint);
      expect(f.read(a, 'browser-settings.json'), {
        'homeUrl': 'choice-a',
        'recordHistory': true,
      });
      Map<String, String> choose() => {
        for (final item in a.conflictItems)
          item.key: item.title.contains('主页')
              ? 'local'
              : item.options.singleWhere((option) => option.summary == '关闭').id,
      };
      final previousRevision = a.conflictRevision;
      final stale = choose();
      f.write(a, 'browser-settings.json', {
        'homeUrl': 'changed-after-review',
        'recordHistory': true,
      });
      await a.synchronize(resolutions: stale);
      expect(a.status, '冲突内容已变化，请重新检查并选择');
      expect(a.conflictRevision, greaterThan(previousRevision));
      expect(f.gist.files, cloud);
      expect(f.file(a, 'sync-state-v2.json').readAsStringSync(), checkpoint);
      await a.synchronize(resolutions: choose());
      expect(a.status, '同步成功');
      await f.sync(b);
      expect(f.read(b, 'browser-settings.json'), {
        'homeUrl': 'changed-after-review',
        'recordHistory': false,
      });
      expect((await f.gist.state()).conflicts, isEmpty);
    },
  );

  test(
    'Offline unchanged records do not resurrect deletions; a new device sees tombstones',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      final b = f.client('b');
      f.write(a, 'browser-settings.json', {
        'homeUrl': 'old',
        'recordHistory': true,
      });
      f.write(a, 'bookmarks.json', {'https://deleted.test': 'Delete me'});
      await f.sync(a);
      await f.sync(b);
      f.write(a, 'browser-settings.json', {'recordHistory': true});
      f.write(a, 'bookmarks.json', <String, String>{});
      await f.sync(a);
      f.write(b, 'browser-settings.json', {
        'homeUrl': 'old',
        'recordHistory': false,
      });
      await f.sync(b);
      await f.sync(a);
      final c = f.client('c');
      await f.sync(c);
      for (final client in [a, b, c]) {
        expect(f.read(client, 'browser-settings.json'), {
          'recordHistory': false,
        });
        expect((f.read(client, 'bookmarks.json') as Map)['bookmarks'], isEmpty);
      }
    },
  );

  test(
    'Lost upload acknowledgement preserves causal context and safely retries',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      f.write(a, 'browser-settings.json', {'homeUrl': 'first'});
      f.gist.loseResponse = true;
      await a.synchronize();
      expect(a.status, 'response lost');
      expect(f.file(a, 'sync-outbox-v2.json').existsSync(), isTrue);
      f.write(a, 'browser-settings.json', {'homeUrl': 'second'});
      await f.sync(a);
      expect(f.file(a, 'sync-outbox-v2.json').existsSync(), isFalse);
      final b = f.client('b');
      await f.sync(b);
      expect(f.read(b, 'browser-settings.json'), {'homeUrl': 'second'});
      expect(f.gist.files, hasLength(1));
    },
  );

  test('Truncated remote files are rejected without following raw URLs', () {
    final api = GistSyncApi('github', 'fixture', 'fixture');
    expect(
      () => api.content({
        'files': {
          syncFileName: {'truncated': true, 'content': 'incomplete'},
        },
      }),
      throwsA(isA<SyncFailure>()),
    );
  });
}
