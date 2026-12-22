import 'dart:convert';

import 'package:clear_download/browser_sync_conflicts.dart';
import 'package:clear_download/browser_sync_merge.dart';
import 'package:clear_download/browser_sync_state.dart';
import 'package:flutter_test/flutter_test.dart';

const a = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const b = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
void main() {
  test('download verification conflicts display Chinese labels', () {
    final key = jsonEncode(['file:settings.json', 'httpVerification']);
    final left = SyncState().edit(a, {}, {key: 'smart'});
    final right = SyncState().edit(b, {}, {key: 'strict'});
    final review = SyncConflictReview(left.merge(right), left.values(), a);
    final item = review.items.single;
    expect(item.title, '设置 · HTTP 续传校验');
    expect(
      item.options.map((o) => o.summary),
      unorderedEquals(['智能校验', '严格校验']),
    );
  });

  test(
    'Per-item selections may choose local settings and a remote deletion independently',
    () {
      final home = jsonEncode(['file:browser-settings.json', 'homeUrl']);
      final bookmark = jsonEncode([
        'file:bookmarks.json',
        'entries',
        'https://example.com',
      ]);
      final initial = SyncState().edit(a, {}, {
        home: 'old',
        bookmark: {'title': 'Old', 'location': '\u0000'},
      });
      final local = {
        home: 'local',
        bookmark: {'title': 'Local', 'location': '\u0000'},
      };
      final left = initial.edit(a, initial.values(), local);
      final right = initial.edit(b, initial.values(), {home: 'remote'});
      final review = SyncConflictReview(left.merge(right), local, a);
      expect(review.items, hasLength(2));
      expect(review.accepts({home: 'local'}), isFalse);
      final deletion = review.items
          .singleWhere((item) => item.key == bookmark)
          .options
          .singleWhere((option) => option.summary == '已删除');
      final selections = {home: 'local', bookmark: deletion.id};
      expect(review.accepts(selections), isTrue);
      expect(review.selectedValues(selections), {home: 'local'});
      final state = left
          .merge(right)
          .resolve(
            a,
            review.selectedValues(selections),
            review.items.map((item) => item.key).toList(),
          );
      expect(state.conflicts, isEmpty);
      expect(state.values(), {home: 'local'});
    },
  );

  test(
    'Account conflicts display site, username and sources but never expose passwords',
    () {
      final key = jsonEncode([
        'login:${jsonEncode(['https://example.com', 'alice'])}',
      ]);
      final local = {
        key: {
          'site': 'https://example.com',
          'username': 'alice',
          'password': 'local-secret-never-show',
        },
      };
      final left = SyncState().edit(a, {}, local);
      final right = SyncState().edit(b, {}, {
        key: {
          'site': 'https://example.com',
          'username': 'alice',
          'password': 'remote-secret-never-show',
        },
      });
      final review = SyncConflictReview(left.merge(right), local, a);
      final item = review.items.single;
      expect(item.title, '登录账号');
      expect(item.subtitle, contains('alice'));
      final display =
          '${item.title} ${item.subtitle} ${item.options.map((option) => '${option.id} ${option.label} ${option.summary}').join(' ')}';
      expect(display, isNot(contains('local-secret')));
      expect(display, isNot(contains('remote-secret')));
      expect(
        item.options.every((option) => option.summary.contains('隐藏')),
        isTrue,
      );
    },
  );

  test(
    'Review signatures are stable but detect both remote candidate and local changes',
    () {
      final key = jsonEncode(['file:browser-settings.json', 'homeUrl']);
      final left = SyncState().edit(a, {}, {key: 'A'});
      final right = SyncState().edit(b, {}, {key: 'B'});
      final merged = left.merge(right);
      final review = SyncConflictReview(merged, left.values(), a);
      expect(
        review.signature,
        SyncConflictReview(right.merge(left), left.values(), a).signature,
      );
      final later = right.edit(b, right.values(), {key: 'C'});
      expect(
        review.signature,
        isNot(
          SyncConflictReview(left.merge(later), left.values(), a).signature,
        ),
      );
      expect(
        review.signature,
        isNot(
          SyncConflictReview(merged, {key: 'changed locally'}, a).signature,
        ),
      );
      expect(
        syncCanonical(review.selectedValues({key: 'local'})),
        syncCanonical(left.values()),
      );
    },
  );
}
