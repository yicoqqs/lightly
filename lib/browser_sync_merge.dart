import 'dart:convert';

import 'bookmark_html.dart' show bookmarkFolderSeparator;

String syncCanonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return '{${keys.map((key) => '${jsonEncode(key)}:${syncCanonical(value[key])}').join(',')}}';
  }
  if (value is List) return '[${value.map(syncCanonical).join(',')}]';
  return jsonEncode(value);
}

class SyncConflict implements Exception {
  SyncConflict(this.keys);
  final List<String> keys;
}

const _missing = Object();

/// Compare against the last successful snapshot; absence represents deletion.
/// Logins remain atomic; settings merge by field, bookmarks by URL.
Map<String, dynamic> mergeSyncRecords(
  Map<String, dynamic> base,
  Map<String, dynamic> local,
  Map<String, dynamic> remote, {
  bool? preferLocal,
}) {
  final conflicts = <String>[];
  bool same(Object? a, Object? b) =>
      identical(a, _missing) || identical(b, _missing)
      ? identical(a, b)
      : syncCanonical(a) == syncCanonical(b);

  dynamic merge(
    dynamic before,
    dynamic here,
    dynamic there,
    String path, {
    bool recursive = true,
  }) {
    if (same(here, there) || same(there, before)) return here;
    if (same(here, before)) return there;
    if (recursive &&
        here is Map &&
        there is Map &&
        (before is Map || identical(before, _missing))) {
      final previous = before is Map ? before : const {};
      final result = <String, dynamic>{};
      for (final key in {...previous.keys, ...here.keys, ...there.keys}) {
        final value = merge(
          previous.containsKey(key) ? previous[key] : _missing,
          here.containsKey(key) ? here[key] : _missing,
          there.containsKey(key) ? there[key] : _missing,
          '$path / $key',
          // A bookmark's title and location form one record. Deleting it
          // while another device moves/renames it must be a conflict.
          recursive: !path.endsWith(' / entries'),
        );
        if (!identical(value, _missing)) result[key as String] = value;
      }
      return result;
    }
    // Independently inserted items do not conflict merely because a folder's
    // order list changed. Concurrent reordering of shared items still does.
    if (path.contains(' / order / ') &&
        here is List &&
        there is List &&
        (before is List || identical(before, _missing))) {
      final shared = here.where(there.contains).toSet();
      final left = here.where(shared.contains).toList();
      final right = there.where(shared.contains).toList();
      if (syncCanonical(left) == syncCanonical(right)) {
        final previous = before is List ? before : const [];
        final removed = previous
            .where((item) => !here.contains(item) || !there.contains(item))
            .toSet();
        return [
          ...here,
          ...there.where((item) => !here.contains(item)),
        ].where((item) => !removed.contains(item)).toList();
      }
    }
    if (preferLocal != null) return preferLocal ? here : there;
    conflicts.add(path);
    return here;
  }

  final result = <String, dynamic>{};
  for (final key in {...base.keys, ...local.keys, ...remote.keys}) {
    dynamic before = base.containsKey(key) ? base[key] : _missing;
    dynamic here = local.containsKey(key) ? local[key] : _missing;
    dynamic there = remote.containsKey(key) ? remote[key] : _missing;
    // Normalize only for comparing/merging, keeping the on-disk/cloud format.
    final bookmarks = key == 'file:bookmarks.json';
    if (bookmarks) {
      if (before is Map) before = _bookmarkRecords(before);
      if (here is Map) here = _bookmarkRecords(here);
      if (there is Map) there = _bookmarkRecords(there);
    }
    var value = merge(
      before,
      here,
      there,
      key,
      recursive: key.startsWith('file:'),
    );
    if (!identical(value, _missing)) {
      if (bookmarks) value = _bookmarkDocument(value as Map);
      result[key] = value;
    }
  }
  if (conflicts.isNotEmpty) throw SyncConflict(conflicts);
  return result;
}

Map<String, dynamic> _bookmarkRecords(Map data) {
  final structured = data['bookmarks'] is Map;
  final entries = structured ? data['bookmarks'] as Map : data;
  final legacy = data['defaultFolderId'] != '\u0000';
  String folder(dynamic value) =>
      legacy && value == '收藏夹' ? '\u0000' : value as String;
  final locations = structured ? data['locations'] as Map? ?? {} : const {};
  final order = <String, dynamic>{
    if (structured && data['order'] is Map)
      for (final entry in (data['order'] as Map).entries)
        folder(entry.key): entry.value,
  };
  final rootOrder = order.remove('\u0000');
  if (rootOrder != null) order.putIfAbsent('', () => rootOrder);
  return {
    'entries': {
      for (final entry in entries.entries)
        entry.key: {
          'title': entry.value,
          'location': folder(locations[entry.key] ?? '\u0000'),
        },
    },
    'folders': {
      '\u0000': true,
      if (structured)
        for (final name in data['folders'] as List? ?? []) folder(name): true,
    },
    'icons': structured ? data['icons'] as Map? ?? {} : const {},
    'order': order,
    'metadata': {
      'sortByName': data['sortByName'] == true,
      'openInNewTab': data['openInNewTab'] != false,
      if (structured)
        for (final entry in data.entries)
          if (![
            'bookmarks',
            'locations',
            'folders',
            'icons',
            'order',
            'defaultFolderId',
            'sortByName',
            'openInNewTab',
          ].contains(entry.key))
            entry.key: entry.value,
    },
  };
}

Map<String, dynamic> _bookmarkDocument(Map data) {
  final entries = data['entries'] as Map;
  final folders = (data['folders'] as Map).keys.cast<String>().toSet()
    ..add('\u0000');
  // A deleted folder can still be needed by a bookmark another device added.
  // Retain it instead of silently moving that bookmark to the root.
  for (final entry in entries.values.cast<Map>()) {
    folders.add(entry['location'] as String);
  }
  for (final folder in folders.toList()) {
    final parts = folder.split(bookmarkFolderSeparator);
    for (var i = 1; i < parts.length; i++) {
      folders.add(parts.take(i).join(bookmarkFolderSeparator));
    }
  }
  return {
    ...data['metadata'] as Map,
    'defaultFolderId': '\u0000',
    'bookmarks': {
      for (final entry in entries.entries)
        entry.key: (entry.value as Map)['title'],
    },
    'locations': {
      for (final entry in entries.entries)
        entry.key: (entry.value as Map)['location'],
    },
    'folders': folders.toList()..sort(),
    'icons': data['icons'],
    'order': {
      for (final entry in (data['order'] as Map).entries)
        if (entry.key == '' || folders.contains(entry.key))
          entry.key: [
            for (final item in entry.value as List)
              if (item is String &&
                  (item.startsWith('url:') &&
                          entries.containsKey(item.substring(4)) ||
                      item.startsWith('folder:') &&
                          folders.contains(item.substring(7))))
                item,
          ],
    },
  };
}

/// Stable per-item keys for the multi-device protocol. Passwords stay atomic.
Map<String, dynamic> flattenSyncRecords(Map<String, dynamic> documents) {
  final result = <String, dynamic>{};
  void put(List<String> path, dynamic value) =>
      result[jsonEncode(path)] = value;
  for (final entry in documents.entries) {
    if (!entry.key.startsWith('file:') || entry.value is! Map) {
      put([entry.key], entry.value);
      continue;
    }
    put([entry.key], true); // Keeps intentionally empty documents.
    if (entry.key == 'file:bookmarks.json') {
      final normalized = _bookmarkRecords(entry.value as Map);
      for (final group in normalized.entries) {
        for (final item in (group.value as Map).entries) {
          put([entry.key, group.key, item.key as String], item.value);
        }
      }
    } else {
      for (final item in (entry.value as Map).entries) {
        put([entry.key, item.key as String], item.value);
      }
    }
  }
  return result;
}

Map<String, dynamic> expandSyncRecords(Map<String, dynamic> records) {
  final result = <String, dynamic>{};
  final bookmarks = <String, dynamic>{
    for (final group in ['entries', 'folders', 'icons', 'order', 'metadata'])
      group: <String, dynamic>{},
  };
  var hasBookmarks = false;
  for (final entry in records.entries) {
    final path = (jsonDecode(entry.key) as List).cast<String>();
    if (path.isEmpty || path.length > 3) throw const FormatException();
    final file = path.first;
    if (file == 'file:bookmarks.json') {
      hasBookmarks = true;
      if (path.length == 3 && bookmarks.containsKey(path[1])) {
        (bookmarks[path[1]] as Map)[path[2]] = entry.value;
      } else if (path.length != 1 || entry.value != true) {
        throw const FormatException();
      }
    } else if (path.length == 2 && file.startsWith('file:')) {
      (result.putIfAbsent(file, () => <String, dynamic>{}) as Map)[path[1]] =
          entry.value;
    } else if (path.length == 1) {
      if (file.startsWith('file:') &&
          entry.value == true &&
          file != 'file:bookmarks-bar.json') {
        result.putIfAbsent(file, () => <String, dynamic>{});
      } else {
        result[file] = entry.value;
      }
    } else {
      throw const FormatException();
    }
  }
  if (hasBookmarks) {
    result['file:bookmarks.json'] = _bookmarkDocument(bookmarks);
  }
  return result;
}
