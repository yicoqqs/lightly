@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
import 'dart:io';

import 'package:clear_download/browser_settings.dart';
import 'package:clear_download/browser_sync.dart';
import 'package:clear_download/browser_sync_state.dart';
import 'package:clear_download/quark_session_sync.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemoryGist extends GistSyncApi {
  _MemoryGist(String platform) : super(platform, 'fixture-key', 'fixture-id');
  final files = <String, String>{};
  final writtenNames = <String>[];
  final deletedNames = <String>[];
  bool failCleanup = false;
  int requests = 0;
  bool offline = false;
  bool loseResponse = false;
  String? concurrentUpload;
  int staleVerificationReads = 0;
  Map<String, String>? staleFiles;
  bool reformatUploads = false;
  @override
  Future<Map<String, dynamic>> request(
    String method, [
    String? content,
    String fileName = syncFileName,
    List<String> deleteFiles = const [],
  ]) async {
    requests++;
    if (offline) throw SyncFailure('offline');
    if (deleteFiles.isNotEmpty) {
      if (failCleanup) throw SyncFailure('cleanup failed');
      assert(method == 'PATCH' && content == null);
      for (final name in deleteFiles) {
        deletedNames.add(name);
        files.remove(name);
      }
    }
    if (method == 'PATCH' && content != null) {
      writtenNames.add(fileName);
      if (staleVerificationReads > 0) staleFiles = Map.of(files);
      files[fileName] =
          concurrentUpload ??
          (reformatUploads
              ? const JsonEncoder.withIndent('  ').convert(jsonDecode(content))
              : content);
      concurrentUpload = null;
      if (loseResponse) {
        loseResponse = false;
        throw SyncFailure('response lost');
      }
    }
    final visible = method == 'GET' && staleFiles != null ? staleFiles! : files;
    if (method == 'GET' && staleFiles != null && --staleVerificationReads == 0) {
      staleFiles = null;
    }
    final snapshot = <String, dynamic>{
      'files': {
        for (final entry in visible.entries) entry.key: {'content': entry.value},
      },
    };
    return snapshot;
  }

  Future<SyncState> state() async {
    var state = SyncState();
    for (final entry in files.entries.where(
      (entry) => entry.key == syncSharedFileName || entry.key.startsWith(syncDevicePrefix),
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

class _MemoryQuarkSessions implements QuarkSessionStore {
  _MemoryQuarkSessions([this.account]);

  QuarkSession? account;
  void Function()? beforeReplace;

  @override
  File? get changeFile => null;

  @override
  Future<QuarkSession?> read() async => account;

  @override
  Future<bool> replace(QuarkSession? expected, QuarkSession? next) async {
    beforeReplace?.call();
    if (account != expected) return false;
    account = next;
    return true;
  }

  @override
  Future<void> clear() async {
    account = null;
  }
}

class _Fixture {
  final root = Directory.systemTemp.createTempSync('sync_clients_');
  final _MemoryGist gist;
  final clients = <BrowserSync>[];
  final passwords = <String, Map<String, dynamic>>{};
  bool failSyncCredentialDelete = false;

  _Fixture({String platform = 'github'}) : gist = _MemoryGist(platform) {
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

  BrowserSync client(String name, {QuarkSessionStore? quarkSessions}) {
    final directory = Directory('${root.path}/$name')
      ..createSync(recursive: true);
    final sync =
        BrowserSync(
            directory,
            apiFactory: (_, _, _) => gist,
            quarkSessions: quarkSessions,
            clearLocalPasswords: () async {
              if (failSyncCredentialDelete) {
                throw PlatformException(code: 'fixture_delete_failed');
              }
              passwords.clear();
            },
          )
          ..platform = gist.platform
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

  test('transfers an encrypted Quark session and propagates its removal', () async {
    final f = _Fixture();
    const session = (nickname: '测试账号', cookie: '__pus=fixture-quark-secret');
    final desktopStore = _MemoryQuarkSessions(session);
    final phoneStore = _MemoryQuarkSessions();
    final offlineStore = _MemoryQuarkSessions();
    final desktop = f.client('desktop', quarkSessions: desktopStore);
    final phone = f.client('phone', quarkSessions: phoneStore);
    final offline = f.client('offline', quarkSessions: offlineStore);

    await f.sync(desktop);
    await f.sync(phone);
    await f.sync(offline);
    expect(phoneStore.account, session);
    expect(offlineStore.account, session);
    expect(f.gist.files.values.every((file) => !file.contains(session.cookie)), isTrue);
    expect(f.file(phone, 'sync-state-v2.json').readAsStringSync(), isNot(contains(session.cookie)));

    await phoneStore.clear();
    await f.sync(phone);
    await f.sync(offline);
    await f.sync(desktop);
    expect(offlineStore.account, isNull);
    expect(desktopStore.account, isNull);
    expect((await f.gist.state()).values().containsKey(jsonEncode([quarkSessionSyncKey])), isFalse);
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('shows Quark account conflicts without exposing the session', () async {
    final f = _Fixture();
    const first = (nickname: '电脑账号', cookie: '__pus=fixture-local');
    const second = (nickname: '手机账号', cookie: '__pus=fixture-remote');
    final desktop = f.client('desktop', quarkSessions: _MemoryQuarkSessions(first));
    final phoneStore = _MemoryQuarkSessions(second);
    final phone = f.client('phone', quarkSessions: phoneStore);

    await f.sync(desktop);
    await phone.synchronize();
    final conflict = phone.conflictItems.single;
    expect(conflict.subtitle, '夸克网盘');
    final labels = conflict.options.map((option) => option.summary).join(' ');
    expect(labels, contains('电脑账号'));
    expect(labels, contains('手机账号'));
    expect(labels, isNot(contains('__pus')));
    final choice = conflict.options.singleWhere((option) => option.summary.contains('电脑账号'));
    await phone.synchronize(resolutions: {conflict.key: choice.id});
    await f.sync(phone);
    expect(phoneStore.account, first);
    final remote = Map<String, String>.of(f.gist.files);
    await phone.disconnect();
    expect(phoneStore.account, isNull);
    expect(f.gist.files, remote);
  });

  test('retains a Quark login that changes while sync applies a session', () async {
    final f = _Fixture();
    const remote = (nickname: '远端账号', cookie: '__pus=fixture-other');
    const local = (nickname: '刚登录', cookie: '__pus=fixture-recent');
    final desktop = f.client('desktop', quarkSessions: _MemoryQuarkSessions(remote));
    final phoneStore = _MemoryQuarkSessions();
    final phone = f.client('phone', quarkSessions: phoneStore);
    await f.sync(desktop);

    phoneStore.beforeReplace = () => phoneStore.account = local;
    await phone.synchronize();
    expect(phoneStore.account, local);
    expect(phone.status, '本地数据已变更，将合并最新修改后重试');
    expect(f.file(phone, 'sync-pending.json').existsSync(), isFalse);
    phoneStore.beforeReplace = null;
    await phone.synchronize();
    expect(phone.conflictItems.single.subtitle, '夸克网盘');
  });

  test(
    'independent Android and desktop profiles exchange bookmarks, settings and logins',
    () async {
      final f = _Fixture();
      final desktop = f.client('desktop');
      final phone = f.client('android');
      const url = 'https://example.com/desktop';
      const copy = '$url\u0000copy';
      const mobile = 'https://example.com/mobile';
      const addedOnMobile = 'https://example.com/new';
      f.write(desktop, 'bookmarks.json', {
        'defaultFolderId': '\u0000',
        'bookmarks': {url: 'Desktop bookmark', copy: 'Copied bookmark'},
        'folders': ['\u0000', '工作'],
        'locations': {url: '\u0000', copy: '工作'},
        'order': {
          '': ['url:$url'],
          '工作': ['url:$copy'],
        },
      });
      f.write(desktop, 'browser-settings.json', {
        'homeUrl': 'https://example.com/',
        'openHomeInNewTabs': true,
        'recordHistory': false,
      });
      f.write(desktop, 'bookmarks-bar.json', true);
      f.write(desktop, 'settings.json', {
        'directory': r'D:\Downloads',
        'connections': 12,
      });
      f.passwords['desktop-login'] = {
        'site': 'https://example.com',
        'username': 'fixture-user',
        'password': 'fixture-site-password',
      };
      await f.sync(desktop);
      f.passwords.clear();

      f.write(phone, 'bookmarks.json', {
        'defaultFolderId': '\u0000',
        'folders': ['\u0000'],
        'bookmarks': {mobile: 'Existing phone bookmark'},
        'locations': {mobile: '\u0000'},
        'order': {
          '': ['url:$mobile'],
        },
      });
      await f.sync(phone);
      final phoneBookmarks = f.read(phone, 'bookmarks.json') as Map<String, dynamic>;
      final phoneTitles = phoneBookmarks['bookmarks'] as Map<String, dynamic>;
      final phoneLocations = phoneBookmarks['locations'] as Map<String, dynamic>;
      final phoneOrder = phoneBookmarks['order'] as Map<String, dynamic>;
      expect(phoneTitles[url], 'Desktop bookmark');
      expect(phoneTitles[copy], 'Copied bookmark');
      expect(phoneTitles[mobile], 'Existing phone bookmark');
      expect(phoneLocations[copy], '工作');
      final preferences = BrowserPreferences.load(
        f.file(phone, 'browser-settings.json'),
      );
      expect(preferences.openHomeInNewTabs, isTrue);
      expect(preferences.recordHistory, isFalse);
      expect(f.read(phone, 'bookmarks-bar.json'), isTrue);
      expect(f.read(phone, 'settings.json'), {'connections': 12});
      expect(f.passwords.values.single['password'], 'fixture-site-password');
      expect(phone.appliedDataRevision, 1);

      f.write(phone, 'bookmarks.json', {
        ...phoneBookmarks,
        'bookmarks': {...phoneTitles, addedOnMobile: 'Added on Android'},
        'locations': {...phoneLocations, addedOnMobile: '\u0000'},
        'order': {
          ...phoneOrder,
          '': [...(phoneOrder[''] as List), 'url:$addedOnMobile'],
        },
      });
      final phoneSettings = f.read(phone, 'browser-settings.json') as Map;
      f.write(phone, 'browser-settings.json', {
        ...phoneSettings,
        'desktopSite:example.com': true,
      });
      await f.sync(phone);
      await f.sync(desktop);
      final bookmarks = f.read(desktop, 'bookmarks.json')['bookmarks'] as Map;
      expect(bookmarks[addedOnMobile], 'Added on Android');
      expect(bookmarks[copy], 'Copied bookmark');
      const BrowserPreferences().save(f.file(desktop, 'browser-settings.json'));
      await f.sync(desktop);
      await f.sync(phone);
      expect(
        f.read(phone, 'browser-settings.json')['desktopSite:example.com'],
        isTrue,
      );
    },
  );

  test('desktop download directories stay local while other settings sync', () async {
    final f = _Fixture();
    final windows = f.client('windows');
    final ubuntu = f.client('ubuntu');
    const windowsPath = r'D:\Downloads';
    const ubuntuPath = '/home/bsj/Downloads';
    f.write(windows, 'settings.json', {'directory': windowsPath, 'connections': 12});
    f.write(ubuntu, 'settings.json', {'directory': ubuntuPath});
    await f.sync(windows);
    await f.sync(ubuntu);
    expect(f.read(windows, 'settings.json')['directory'], windowsPath);
    expect(f.read(ubuntu, 'settings.json'), {'directory': ubuntuPath, 'connections': 12});
    final uploads = f.gist.writtenNames.length;
    f.write(ubuntu, 'settings.json', {'directory': '/media/downloads', 'connections': 12});
    await f.sync(ubuntu);
    expect(f.gist.writtenNames, hasLength(uploads));
    expect((await f.gist.state()).values().keys,
        isNot(contains(jsonEncode(['file:settings.json', 'directory']))));
  });

  test('legacy directory values in shards and recovery logs are ignored', () async {
    final f = _Fixture();
    final desktop = f.client('desktop');
    const settings = 'file:settings.json';
    const localPath = '/home/bsj/Downloads';
    final windows = 'a' * 32;
    final ubuntu = 'b' * 32;
    final oldWindows = {settings: {'directory': r'D:\Downloads', 'connections': 12}};
    final oldUbuntu = {settings: {'directory': '/old/downloads'}};
    for (final entry in {windows: oldWindows, ubuntu: oldUbuntu}.entries) {
      final state = SyncState().edit(entry.key, {}, flattenSyncRecords(entry.value));
      f.gist.files['$syncDevicePrefix${entry.key}.json'] = await SyncCipher.encrypt(
        {...state.toJson(), 'device': entry.key}, desktop.password,
      );
    }
    f.write(desktop, 'settings.json', {'directory': localPath, 'connections': 8});
    f.file(desktop, 'sync-pending.json').writeAsStringSync(await SyncCipher.encrypt({
      'before': {settings: {'directory': '/previous/downloads', 'connections': 8}},
      'after': oldWindows,
    }, desktop.password));
    await f.sync(desktop);
    expect(f.read(desktop, 'settings.json'), {'directory': localPath, 'connections': 12});
    expect(f.file(desktop, 'sync-pending.json').existsSync(), isFalse);
  });

  test('cloud restore replaces local changes after an unconfirmed shared upload', () async {
    final f = _Fixture();
    final target = f.client('target');
    await target.configure(
      newPlatform: target.platform,
      newId: target.gistId,
      newToken: target.token,
      newPassword: target.password,
      newAutomatic: false,
    );
    f.write(target, 'browser-settings.json', {'homeUrl': 'https://cloud.test'});
    f.write(target, 'settings.json', {'directory': r'D:\Movies', 'connections': 4});
    await f.sync(target);
    final oldId = f.read(target, 'sync-device.json')['id'];
    final cloud = Map<String, String>.of(f.gist.files);
    f.write(target, 'browser-settings.json', {'homeUrl': 'https://local.test'});
    f.write(target, 'bookmarks-bar.json', true);
    f.write(target, 'settings.json', {'directory': r'E:\Downloads', 'connections': 10});
    final competingPayload = await SyncCipher.encrypt(
      await SyncCipher.decrypt(cloud.values.single, target.password),
      target.password,
    );
    f.gist.concurrentUpload = competingPayload;
    cloud[cloud.keys.single] = competingPayload;
    await target.synchronize();
    expect(target.status, contains('云端暂未确认上传'));
    expect(f.file(target, 'sync-outbox-v2.json').existsSync(), isTrue);
    final writes = f.gist.writtenNames.length;

    final restarted = f.client('target');
    await restarted.initialize();
    await restarted.restoreFromCloud();
    expect(restarted.status, '已按云端数据恢复');
    expect(f.read(restarted, 'browser-settings.json')['homeUrl'], 'https://cloud.test');
    expect(f.read(restarted, 'settings.json'), {'directory': r'E:\Downloads', 'connections': 4});
    expect(f.file(restarted, 'bookmarks-bar.json').existsSync(), isFalse);
    expect(f.file(restarted, 'sync-outbox-v2.json').existsSync(), isFalse);
    expect(f.read(restarted, 'sync-device.json')['id'], isNot(oldId));
    expect(restarted.configured, isTrue);
    await f.sync(restarted);
    expect(f.gist.writtenNames, hasLength(writes));
    expect(f.gist.files, cloud);

    f.write(restarted, 'bookmarks.json', {'https://new.test': '新书签'});
    f.gist.staleVerificationReads = 1;
    f.gist.reformatUploads = true;
    await f.sync(restarted);
    expect(f.gist.writtenNames, hasLength(writes + 1));
    expect(f.gist.writtenNames.last, cloud.keys.single);
    expect(f.file(restarted, 'sync-outbox-v2.json').existsSync(), isFalse);
    final observer = f.client('observer');
    await f.sync(observer);
    expect(f.read(observer, 'bookmarks.json')['bookmarks'], {
      'https://new.test': '新书签',
    });
  });

  test('an unconfirmed upload keeps bookmark edits available for retry', () async {
    final f = _Fixture();
    final target = f.client('target');
    f.write(target, 'bookmarks.json', {'https://example.test': '旧标题'});
    await f.sync(target);
    final lastSync = target.lastSync;

    f.write(target, 'bookmarks.json', {'https://example.test': '新标题'});
    f.gist.staleVerificationReads = 3;
    await target.synchronize();
    expect(target.status, contains('云端暂未确认上传'));
    expect(target.lastSync, lastSync);
    expect(f.file(target, 'sync-outbox-v2.json').existsSync(), isTrue);
    expect(f.read(target, 'bookmarks.json'), {'https://example.test': '新标题'});

    await f.sync(target);
    expect(f.file(target, 'sync-outbox-v2.json').existsSync(), isFalse);
    final observer = f.client('observer');
    await f.sync(observer);
    expect(f.read(observer, 'bookmarks.json')['bookmarks'], {
      'https://example.test': '新标题',
    });
  });

  test('Gitee migrates a full Gist before deleting only old sync files', () async {
    final f = _Fixture(platform: 'gitee');
    final ids = ['1' * 32, '2' * 32];
    final old = await Future.wait([
      for (final id in ids)
        SyncCipher.encrypt({
          ...SyncState().edit(
            id, {}, flattenSyncRecords({'file:bookmarks.json': {'https://$id.test': id}}),
          ).toJson(),
          'device': id,
        }, 'fixture-password'),
    ]);
    for (var index = 0; index < ids.length; index++) {
      f.gist.files['$syncDevicePrefix${ids[index]}.json'] = old[index];
    }
    for (var index = 0; index < 8; index++) {
      f.gist.files['notes-$index.txt'] = 'keep';
    }

    final target = f.client('target');
    f.write(target, 'bookmarks.json', {'https://local.test': '本机新增'});
    f.gist.loseResponse = true;
    await target.synchronize();
    expect(target.status, 'response lost');
    expect(f.gist.files, hasLength(10));
    expect(f.gist.deletedNames, isEmpty);
    expect(f.file(target, 'sync-outbox-v2.json').existsSync(), isTrue);

    f.gist.failCleanup = true;
    await target.synchronize();
    expect(target.status, 'cleanup failed');
    expect(f.gist.files, hasLength(10));
    expect(f.gist.deletedNames, isEmpty);

    f.gist.failCleanup = false;
    await f.sync(target);
    final shared = '$syncDevicePrefix${ids.first}.json';
    expect(f.gist.writtenNames, [shared]);
    expect(f.gist.deletedNames, ['$syncDevicePrefix${ids.last}.json']);
    expect(f.gist.files, hasLength(9));
    expect(f.gist.files['notes-0.txt'], 'keep');
    expect(f.read(target, 'bookmarks.json')['bookmarks'], {
      for (final id in ids) 'https://$id.test': id,
      'https://local.test': '本机新增',
    });

    final newcomer = f.client('newcomer');
    f.write(newcomer, 'bookmarks.json', {'https://new.test': '新设备'});
    await f.sync(newcomer);
    await f.sync(target);
    expect(f.gist.writtenNames, [shared, shared]);
    expect(f.read(target, 'bookmarks.json')['bookmarks']['https://new.test'], '新设备');
  });

  test('Legacy devices that publish again are merged before their files are removed', () async {
    final f = _Fixture();
    final target = f.client('target');
    f.write(target, 'bookmarks.json', {'https://current.test': '共享数据'});
    await f.sync(target);
    final id = 'a' * 32;
    final obsolete = '$syncDevicePrefix$id.json';
    f.gist.files[obsolete] = await SyncCipher.encrypt({
      ...SyncState().edit(
        id, {}, flattenSyncRecords({'file:bookmarks.json': {'https://old.test': '旧设备新增'}}),
      ).toJson(),
      'device': id,
    }, 'fixture-password');

    await f.sync(target);
    expect(f.gist.files.keys, [syncSharedFileName]);
    final peer = f.client('peer');
    await f.sync(peer);
    expect(f.read(peer, 'bookmarks.json')['bookmarks'], {
      'https://current.test': '共享数据',
      'https://old.test': '旧设备新增',
    });
  });

  test('cloud restore refuses a missing snapshot and resumes interrupted work', () async {
    final f = _Fixture();
    const remote = (nickname: '云端', cookie: '__pus=fixture-cloud');
    const local = (nickname: '本机', cookie: '__pus=fixture-local');
    final store = _MemoryQuarkSessions();
    final target = f.client('target', quarkSessions: store);
    f.write(target, 'browser-settings.json', {'homeUrl': 'https://local.test'});
    await target.restoreFromCloud();
    expect(target.status, '云端暂无可恢复的同步数据');
    expect(f.file(target, 'sync-pending.json').existsSync(), isFalse);
    expect(f.file(target, 'browser-settings.json').existsSync(), isTrue);

    final sender = f.client('sender', quarkSessions: _MemoryQuarkSessions(remote));
    await f.sync(sender);
    store.beforeReplace = () => store.account = local;
    await target.restoreFromCloud();
    expect(target.status, contains('恢复期间本机数据发生变化'));
    expect(f.file(target, 'sync-pending.json').existsSync(), isTrue);
    expect(store.account, local);
    final requests = f.gist.requests;
    store.beforeReplace = null;
    f.gist.offline = true;
    await target.synchronize();
    expect(target.status, '已按云端数据恢复');
    expect(store.account, remote);
    expect(f.file(target, 'browser-settings.json').existsSync(), isFalse);
    expect(f.file(target, 'sync-pending.json').existsSync(), isFalse);
    expect(f.gist.requests, requests);
  });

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
    'Legacy data migrates into one shared file; device identity survives restart',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      final legacy = await SyncCipher.encrypt({
        'file:browser-settings.json': {'homeUrl': 'legacy'},
      }, 'fixture-password');
      f.gist.files[syncFileName] = legacy;
      await f.sync(a);
      expect(f.read(a, 'browser-settings.json'), {'homeUrl': 'legacy'});
      expect(f.gist.files.keys, [syncSharedFileName]);
      expect(f.gist.deletedNames, [syncFileName]);
      expect(f.gist.writtenNames.single, syncSharedFileName);
      final id = f.read(a, 'sync-device.json');
      final restarted = f.client('a');
      await f.sync(restarted);
      expect(f.read(restarted, 'sync-device.json'), id);
      expect(f.gist.writtenNames, hasLength(1));
    },
  );

  test(
    'Each upload reads the shared file first and merges changes from both devices',
    () async {
      final f = _Fixture();
      final a = f.client('a');
      final b = f.client('b');
      f.write(a, 'browser-settings.json', {'homeUrl': 'local-a'});
      f.write(b, 'browser-settings.json', {'recordHistory': false});
      f.write(a, 'bookmarks.json', {'https://a.test': 'A'});
      f.write(b, 'bookmarks.json', {'https://b.test': 'B'});
      await f.sync(a);
      await f.sync(b);
      expect(f.gist.files.keys, [syncSharedFileName]);
      expect(f.gist.writtenNames, [syncSharedFileName, syncSharedFileName]);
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
      f.write(a, 'browser-settings.json', {'homeUrl': 'baseline'});
      await f.sync(a);
      await f.sync(b);
      f.write(a, 'browser-settings.json', {
        'homeUrl': 'choice-a',
        'recordHistory': true,
      });
      f.write(b, 'browser-settings.json', {
        'homeUrl': 'choice-b',
        'recordHistory': false,
      });
      await f.sync(b);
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
