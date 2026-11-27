import 'dart:convert';
import 'dart:io';

import 'bookmark_store.dart';
import 'browser_settings.dart';

typedef AndroidBookmark = ({String url, String title, String? folder});

class AndroidBrowserProfile {
  AndroidBrowserProfile(this.directory);

  final Directory directory;
  static const _defaultFolder = '\u0000';

  File get _bookmarks => File('${directory.path}/bookmarks.json');
  File get _bar => File('${directory.path}/bookmarks-bar.json');
  File get preferencesFile => File('${directory.path}/browser-settings.json');

  Map<String, dynamic> _document() => _bookmarks.existsSync()
      ? Map<String, dynamic>.from(
          jsonDecode(_bookmarks.readAsStringSync()) as Map,
        )
      : {};

  Map<String, dynamic> _entries(Map<String, dynamic> document) =>
      document['bookmarks'] is Map
      ? Map<String, dynamic>.from(document['bookmarks'] as Map)
      : document;

  String _url(String key) => key.split(_defaultFolder).first;

  bool get openBookmarksInNewTab => _document()['openInNewTab'] != false;

  bool get bookmarkBar =>
      _bar.existsSync() && jsonDecode(_bar.readAsStringSync()) == true;

  set bookmarkBar(bool visible) =>
      withProfileFileWriteLock(_bar, () => _write(_bar, visible));

  BrowserPreferences get preferences =>
      BrowserPreferences.load(preferencesFile);

  List<AndroidBookmark> readBookmarks() {
    final document = _document();
    final locations = document['locations'] as Map? ?? const {};
    final entries = _entries(document);
    final order = document['order'] as Map? ?? const {};
    final keys = <String>{
      for (final list in order.values.whereType<List>())
        for (final item in list.whereType<String>())
          if (item.startsWith('url:')) item.substring(4),
      ...entries.keys,
    };
    final result = <AndroidBookmark>[
      for (final key in keys)
        if (entries[key] case final String title)
          (
            url: _url(key),
            title: title,
            folder: _folderLabel(locations[key], document),
          ),
    ];
    if (document['sortByName'] == true) {
      result.sort(
        (a, b) => a.title.toLowerCase().compareTo(b.title.toLowerCase()),
      );
    }
    return result;
  }

  String? _folderLabel(Object? location, Map<String, dynamic> document) =>
      location is! String ||
          location.isEmpty ||
          location == _defaultFolder ||
          (location == '收藏夹' && document['defaultFolderId'] != _defaultFolder)
      ? null
      : location;

  void importLegacyBookmarks(Iterable<AndroidBookmark> bookmarks) {
    withProfileFileWriteLock(_bookmarks, () {
      final document = _document();
      final entries = _entries(document);
      final existingUrls = entries.keys.map(_url).toSet();
      var added = false;
      for (final bookmark in bookmarks) {
        if (existingUrls.add(bookmark.url)) {
          entries[bookmark.url] = bookmark.title;
          added = true;
        }
      }
      if (!added) return;
      if (document['bookmarks'] is Map) document['bookmarks'] = entries;
      _write(_bookmarks, document);
    });
  }

  bool toggleBookmark(String url, String title) =>
      withProfileFileWriteLock(_bookmarks, () {
        final document = _document();
        final entries = _entries(document);
        final matching = entries.containsKey(url)
            ? url
            : entries.keys.where((key) => _url(key) == url).firstOrNull;
        if (matching == null) {
          entries[url] = title;
        } else {
          entries.remove(matching);
        }
        if (document['bookmarks'] is Map) {
          document['bookmarks'] = entries;
          final locations = Map<String, dynamic>.from(
            document['locations'] as Map? ?? {},
          );
          final order = Map<String, dynamic>.from(
            document['order'] as Map? ?? {},
          );
          if (matching == null) {
            locations[url] = _defaultFolder;
            order[''] = [...?order[''] as List?, 'url:$url'];
          } else {
            locations.remove(matching);
            order.updateAll(
              (_, items) => items is List
                  ? items.where((item) => item != 'url:$matching').toList()
                  : items,
            );
          }
          document['locations'] = locations;
          document['order'] = order;
        }
        _write(_bookmarks, document);
        return matching == null;
      });

  void _write(File file, Object data) {
    final temporary = File('${file.path}.android.tmp');
    temporary.writeAsStringSync(jsonEncode(data), flush: true);
    temporary.renameSync(file.path);
  }
}
