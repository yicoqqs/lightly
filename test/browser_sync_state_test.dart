import 'dart:convert';

import 'package:clear_download/browser_sync_merge.dart';
import 'package:clear_download/browser_sync_state.dart';
import 'package:flutter_test/flutter_test.dart';

const a = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const b = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
const c = 'cccccccccccccccccccccccccccccccc';
final key = jsonEncode(['file:browser-settings.json', 'homeUrl']);

void main() {
  test(
    'Bookmark icons round-trip and concurrent cache versions converge without conflicts',
    () {
      final documents = <String, dynamic>{
        'file:bookmarks.json': {
          'bookmarks': {'https://example.com': 'Example'},
          'folders': ['\u0000'],
          'defaultFolderId': '\u0000',
          'locations': <String, String>{},
          'icons': {'https://example.com': 'original-icon'},
        },
      };
      final flat = flattenSyncRecords(documents);
      final icon = jsonEncode([
        'file:bookmarks.json',
        'icons',
        'https://example.com',
      ]);
      expect(flat[icon], 'original-icon');
      expect(expandSyncRecords(flat)['file:bookmarks.json']['icons'], {
        'https://example.com': 'original-icon',
      });
      final first = SyncState().edit(a, {}, {icon: 'icon-a'});
      final second = SyncState().edit(b, {}, {icon: 'icon-b'});
      expect(first.merge(second).conflicts, isEmpty);
      expect(first.merge(second).values(), second.merge(first).values());
    },
  );

  test(
    'Concurrent versions survive merge in either order; explicit resolution dominates both',
    () {
      final left = SyncState().edit(a, {}, {key: 'A'});
      final right = SyncState().edit(b, {}, {key: 'B'});
      final merged = left.merge(right);
      expect(merged.conflicts, [key]);
      expect(
        syncCanonical(merged.toJson()),
        syncCanonical(right.merge(left).toJson()),
      );
      final resolved = merged.resolve(c, {key: 'C'}, [key]);
      expect(resolved.merge(left).merge(right).values(), {key: 'C'});
      expect(resolved.merge(left).conflicts, isEmpty);
    },
  );

  test(
    'Observed deletion dominates stale data and survives third-device round trips',
    () {
      final initial = SyncState().edit(a, {}, {key: 'old'});
      final deleted = initial.edit(a, {key: 'old'}, {});
      final stale = initial.edit(b, {}, {
        jsonEncode(['file:settings.json', 'connections']): 8,
      });
      final merged = SyncState.fromJson(deleted.merge(stale).toJson());
      expect(merged.values().containsKey(key), isFalse);
      expect(merged.conflicts, isEmpty);
      expect(merged.merge(initial).values().containsKey(key), isFalse);
    },
  );

  test('Offline edit is concurrent with a deletion it did not observe', () {
    final initial = SyncState().edit(a, {}, {key: 'old'});
    final deleted = initial.edit(a, {key: 'old'}, {});
    final offline = initial.edit(b, {key: 'old'}, {key: 'edited offline'});
    expect(deleted.merge(offline).conflicts, [key]);
    final restored = deleted
        .merge(offline)
        .resolve(b, {key: 'restored'}, [key]);
    expect(restored.merge(deleted).values(), {key: 'restored'});
  });

  test('Clock merge is associative and idempotent', () {
    final first = SyncState().edit(a, {}, {key: 'A'});
    final second = SyncState().edit(b, {}, {key: 'B'});
    final third = SyncState().edit(c, {}, {key: 'C'});
    expect(
      syncCanonical(first.merge(second).merge(third).toJson()),
      syncCanonical(first.merge(second.merge(third)).toJson()),
    );
    expect(
      syncCanonical(first.merge(first).toJson()),
      syncCanonical(first.toJson()),
    );
  });

  test(
    'Independent order insertions combine deterministically; incompatible reorders conflict',
    () {
      final order = jsonEncode(['file:bookmarks.json', 'order', '']);
      final first = SyncState().edit(a, {}, {
        order: ['url:a', 'url:b'],
      });
      final second = SyncState().edit(b, {}, {
        order: ['url:a', 'url:c'],
      });
      final merged = first.merge(second);
      expect(merged.conflicts, isEmpty);
      expect(merged.values()[order], ['url:a', 'url:b', 'url:c']);
      expect(merged.values(), second.merge(first).values());
      final backwards = SyncState().edit(c, {}, {
        order: ['url:b', 'url:a'],
      });
      expect(first.merge(backwards).conflicts, [order]);
    },
  );

  test(
    'Flatten/expand keeps settings, empty documents and structured bookmark records',
    () {
      final data = <String, dynamic>{
        'file:browser-settings.json': {'homeUrl': null},
        'file:settings.json': <String, dynamic>{},
        'file:bookmarks-bar.json': false,
        'login:fixture': {
          'site': 'https://example.com',
          'username': 'u',
          'password': 'secret',
        },
        'file:bookmarks.json': {'https://a.test': 'A'},
      };
      final expanded = expandSyncRecords(flattenSyncRecords(data));
      expect(expanded['file:settings.json'], isEmpty);
      expect(expanded['file:bookmarks-bar.json'], false);
      expect(expanded['login:fixture'], data['login:fixture']);
      expect(flattenSyncRecords(expanded), flattenSyncRecords(data));
    },
  );
}
