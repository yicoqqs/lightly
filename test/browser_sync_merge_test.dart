import 'package:clear_download/browser_sync_merge.dart';
import 'package:flutter_test/flutter_test.dart';

const _bookmarks = 'file:bookmarks.json';
const _settings = 'file:browser-settings.json';

Map<String, dynamic> document(
  Map<String, String> entries, {
  Map<String, String> locations = const {},
  List<String> folders = const ['\u0000'],
  List<String>? order,
}) => {
  'bookmarks': entries,
  'defaultFolderId': '\u0000',
  'locations': locations,
  'folders': folders,
  'icons': <String, String>{},
  'order': {if (order != null) '': order},
  'sortByName': false,
  'openInNewTab': true,
};

void main() {
  test(
    'Different settings merge and a conflicting field alone uses preference',
    () {
      final base = {
        _settings: {'homeUrl': 'old', 'recordHistory': true},
      };
      final local = {
        _settings: {'homeUrl': 'local', 'recordHistory': true},
      };
      final remote = {
        _settings: {'homeUrl': 'old', 'recordHistory': false},
      };
      expect(mergeSyncRecords(base, local, remote)[_settings], {
        'homeUrl': 'local',
        'recordHistory': false,
      });
      remote[_settings]!['homeUrl'] = 'remote';
      expect(
        () => mergeSyncRecords(base, local, remote),
        throwsA(isA<SyncConflict>()),
      );
      expect(
        mergeSyncRecords(base, local, remote, preferLocal: true)[_settings],
        {'homeUrl': 'local', 'recordHistory': false},
      );
    },
  );

  test(
    'Independent bookmark additions merge, including their order and folders',
    () {
      final base = document({'a': 'A'}, order: ['url:a']);
      final local = document({'a': 'A', 'b': 'B'}, order: ['url:a', 'url:b']);
      final remote = document(
        {'a': 'A', 'c': 'C'},
        locations: {'c': 'Work'},
        folders: ['\u0000', 'Work'],
        order: ['url:a', 'folder:Work'],
      );
      final merged =
          mergeSyncRecords({_bookmarks: base}, {_bookmarks: local}, {
                _bookmarks: remote,
              })[_bookmarks]
              as Map;
      expect(merged['bookmarks'], {'a': 'A', 'b': 'B', 'c': 'C'});
      expect((merged['locations'] as Map)['c'], 'Work');
      expect(merged['folders'], contains('Work'));
      expect(
        (merged['order'] as Map)[''],
        containsAll(['url:a', 'url:b', 'folder:Work']),
      );
    },
  );

  test('Deletion propagates while an unrelated remote addition survives', () {
    final merged = mergeSyncRecords(
      {
        _bookmarks: document({'a': 'A', 'b': 'B'}),
      },
      {
        _bookmarks: document({'b': 'B'}),
      },
      {
        _bookmarks: document({'a': 'A', 'b': 'B', 'c': 'C'}),
      },
    );
    expect((merged[_bookmarks] as Map)['bookmarks'], {'b': 'B', 'c': 'C'});
  });

  test('Deleting a bookmark conflicts with moving or renaming it', () {
    final base = {
      _bookmarks: document({'a': 'A'}),
    };
    final local = {_bookmarks: document({})};
    final remote = {
      _bookmarks: document(
        {'a': 'Renamed'},
        locations: {'a': 'Work'},
        folders: ['Work'],
      ),
    };
    expect(
      () => mergeSyncRecords(base, local, remote),
      throwsA(isA<SyncConflict>()),
    );
    final resolved = mergeSyncRecords(base, local, remote, preferLocal: false);
    expect((resolved[_bookmarks] as Map)['bookmarks'], {'a': 'Renamed'});
    expect((resolved[_bookmarks] as Map)['locations'], {'a': 'Work'});
  });

  test(
    'Empty first-sync baseline merges legacy and structured bookmark documents',
    () {
      final merged = mergeSyncRecords(
        {},
        {
          _bookmarks: {'a': 'A'},
        },
        {
          _bookmarks: document({'b': 'B'}),
        },
      );
      expect((merged[_bookmarks] as Map)['bookmarks'], {'a': 'A', 'b': 'B'});
    },
  );

  test(
    'New bookmark retains its folder hierarchy despite concurrent folder deletion',
    () {
      final base = document({}, folders: ['Work', 'Work ／ Reports']);
      final merged = mergeSyncRecords(
        {_bookmarks: base},
        {_bookmarks: document({})},
        {
          _bookmarks: document(
            {'a': 'A'},
            locations: {'a': 'Work ／ Reports'},
            folders: ['Work', 'Work ／ Reports'],
          ),
        },
      );
      expect(
        (merged[_bookmarks] as Map)['folders'],
        containsAll(['Work', 'Work ／ Reports']),
      );
    },
  );

  test('Shared bookmark order changed differently is a conflict', () {
    final entries = {'a': 'A', 'b': 'B', 'c': 'C'};
    expect(
      () => mergeSyncRecords(
        {
          _bookmarks: document(entries, order: ['url:a', 'url:b', 'url:c']),
        },
        {
          _bookmarks: document(entries, order: ['url:b', 'url:a', 'url:c']),
        },
        {
          _bookmarks: document(entries, order: ['url:a', 'url:c', 'url:b']),
        },
      ),
      throwsA(isA<SyncConflict>()),
    );
  });

  test('An account is atomic and null is distinct from a deleted setting', () {
    const login = 'login:fixture';
    final base = {
      login: {'username': 'u', 'password': 'old'},
    };
    expect(
      () => mergeSyncRecords(base, {}, {
        login: {'username': 'u', 'password': 'new'},
      }),
      throwsA(isA<SyncConflict>()),
    );
    expect(
      mergeSyncRecords({}, {
        _settings: {'optional': null},
      }, {})[_settings],
      {'optional': null},
    );
  });
}
