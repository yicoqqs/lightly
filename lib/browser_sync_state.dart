import 'dart:convert';

import 'browser_sync_merge.dart';

/// Multi-value registers with vector clocks. A later observed edit supersedes
/// old values; concurrent edits remain available until explicitly resolved.
class SyncState {
  SyncState({
    Map<String, int>? clock,
    Map<String, List<Map<String, dynamic>>>? records,
  }) : clock = clock ?? {},
       records = records ?? {};

  final Map<String, int> clock;
  final Map<String, List<Map<String, dynamic>>> records;

  factory SyncState.fromJson(Map data) {
    if (data['format'] != 2 ||
        data['clock'] is! Map ||
        data['records'] is! Map) {
      throw const FormatException('Invalid sync state');
    }
    Map<String, int> readClock(Map value) {
      if (value.length > 512) throw const FormatException();
      return value.map((key, counter) {
        if (key is! String ||
            !RegExp(r'^(legacy|[a-f0-9]{32})$').hasMatch(key) ||
            counter is! int ||
            counter < 1 ||
            counter > 9007199254740991) {
          throw const FormatException();
        }
        return MapEntry(key, counter);
      });
    }

    final clock = readClock(data['clock'] as Map);
    final records = <String, List<Map<String, dynamic>>>{};
    if ((data['records'] as Map).length > 100000) throw const FormatException();
    for (final entry in (data['records'] as Map).entries) {
      final path = jsonDecode(entry.key as String);
      if (path is! List ||
          path.isEmpty ||
          path.length > 3 ||
          !path.every((part) => part is String)) {
        throw const FormatException();
      }
      if (entry.value is! List ||
          (entry.value as List).isEmpty ||
          (entry.value as List).length > 512) {
        throw const FormatException();
      }
      records[entry.key as String] = (entry.value as List).map((item) {
        final version = Map<String, dynamic>.from(item as Map);
        final vector = readClock(version['clock'] as Map);
        if (vector.isEmpty ||
            version['author'] is! String ||
            !vector.containsKey(version['author']) ||
            vector.entries.any((part) => (clock[part.key] ?? 0) < part.value) ||
            (version['deleted'] != true && !version.containsKey('value'))) {
          throw const FormatException();
        }
        return <String, dynamic>{
          'clock': vector,
          'author': version['author'],
          if (version['deleted'] == true)
            'deleted': true
          else
            'value': version['value'],
        };
      }).toList();
    }
    return SyncState(clock: clock, records: records);
  }

  factory SyncState.legacy(Map<String, dynamic> documents) => SyncState(
    clock: documents.isEmpty ? {} : {'legacy': 1},
    records: {
      for (final entry in flattenSyncRecords(documents).entries)
        entry.key: [
          {
            'clock': {'legacy': 1},
            'author': 'legacy',
            'value': entry.value,
          },
        ],
    },
  );

  Map<String, dynamic> toJson() => {
    'format': 2,
    'clock': clock,
    'records': records,
  };

  static bool _dominates(Map a, Map b) =>
      b.entries.every(
        (entry) => (a[entry.key] as int? ?? 0) >= (entry.value as int),
      ) &&
      a.entries.any(
        (entry) => (entry.value as int) > (b[entry.key] as int? ?? 0),
      );

  SyncState merge(SyncState other) {
    final vector = {...clock};
    for (final entry in other.clock.entries) {
      if (entry.value > (vector[entry.key] ?? 0)) {
        vector[entry.key] = entry.value;
      }
    }
    final result = <String, List<Map<String, dynamic>>>{};
    for (final key in {...records.keys, ...other.records.keys}) {
      final versions = <String, Map<String, dynamic>>{};
      for (final version in [...?records[key], ...?other.records[key]]) {
        final id = syncCanonical(version['clock']);
        if (versions.containsKey(id) &&
            syncCanonical(versions[id]) != syncCanonical(version)) {
          throw const FormatException('A device reused a revision');
        }
        versions[id] = version;
      }
      final retained =
          versions.values
              .where(
                (candidate) => !versions.values.any(
                  (other) => _dominates(
                    other['clock'] as Map,
                    candidate['clock'] as Map,
                  ),
                ),
              )
              .toList()
            ..sort(
              (a, b) => syncCanonical(
                a['clock'],
              ).compareTo(syncCanonical(b['clock'])),
            );
      result[key] = retained;
    }
    return SyncState(clock: vector, records: result);
  }

  List<String> get conflicts => [
    for (final entry in records.entries)
      if (entry.value.map(_valueIdentity).toSet().length > 1 &&
          !_isIcon(entry.key) &&
          _mergedOrder(entry.key, entry.value) == null)
        entry.key,
  ];

  static String _valueIdentity(Map version) => version['deleted'] == true
      ? 'deleted'
      : 'value:${syncCanonical(version['value'])}';

  /// Sorting is stable across devices. Conflicting candidates are only used
  /// after the user explicitly chooses the remote candidate in the UI.
  Map<String, dynamic> values() => {
    for (final entry in records.entries)
      if (entry.value.last['deleted'] != true)
        entry.key:
            _mergedOrder(entry.key, entry.value) ?? entry.value.last['value'],
  };

  static bool _isIcon(String key) {
    final path = jsonDecode(key) as List;
    return path.length == 3 &&
        path[0] == 'file:bookmarks.json' &&
        path[1] == 'icons';
  }

  static List<String>? _mergedOrder(
    String key,
    List<Map<String, dynamic>> versions,
  ) {
    final path = jsonDecode(key) as List;
    if (path.length != 3 ||
        path[0] != 'file:bookmarks.json' ||
        path[1] != 'order' ||
        versions.any(
          (item) => item['deleted'] == true || item['value'] is! List,
        )) {
      return null;
    }
    final edges = <String, Set<String>>{};
    for (final version in versions) {
      final items = (version['value'] as List).cast<String>();
      for (final item in items) {
        edges.putIfAbsent(item, () => {});
      }
      for (var i = 1; i < items.length; i++) {
        if (items[i - 1] != items[i]) edges[items[i - 1]]!.add(items[i]);
      }
    }
    final incoming = {for (final item in edges.keys) item: 0};
    for (final next in edges.values) {
      for (final item in next) {
        incoming[item] = incoming[item]! + 1;
      }
    }
    final result = <String>[];
    while (incoming.isNotEmpty) {
      final available =
          incoming.keys.where((item) => incoming[item] == 0).toList()..sort();
      if (available.isEmpty) return null;
      final item = available.first;
      result.add(item);
      incoming.remove(item);
      for (final next in edges[item]!) {
        incoming[next] = incoming[next]! - 1;
      }
    }
    return result;
  }

  SyncState edit(
    String device,
    Map<String, dynamic> before,
    Map<String, dynamic> after, {
    int minimumCounter = 0,
  }) {
    final changed = {...before.keys, ...after.keys}
        .where(
          (key) =>
              before.containsKey(key) != after.containsKey(key) ||
              syncCanonical(before[key]) != syncCanonical(after[key]),
        )
        .toList();
    if (changed.isEmpty) return this;
    final vector = {...clock};
    final old = vector[device] ?? 0;
    vector[device] = (old > minimumCounter ? old : minimumCounter) + 1;
    return SyncState(
      clock: vector,
      records: {
        ...records,
        for (final key in changed)
          key: [
            {
              'clock': vector,
              'author': device,
              if (after.containsKey(key))
                'value': after[key]
              else
                'deleted': true,
            },
          ],
      },
    );
  }

  SyncState resolve(
    String device,
    Map<String, dynamic> choices,
    List<String> keys,
  ) {
    if (keys.isEmpty) return this;
    final vector = {...clock, device: (clock[device] ?? 0) + 1};
    return SyncState(
      clock: vector,
      records: {
        ...records,
        for (final key in keys)
          key: [
            {
              'clock': vector,
              'author': device,
              if (choices.containsKey(key))
                'value': choices[key]
              else
                'deleted': true,
            },
          ],
      },
    );
  }
}
