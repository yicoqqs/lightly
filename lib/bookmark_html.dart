import 'dart:convert';

typedef BookmarkHtmlEntry = ({
  String id,
  String url,
  String title,
  String? folder,
});

const bookmarkFolderSeparator = ' ／ ';
const _html = HtmlEscape();
final _iconBase64 = RegExp(r'^[A-Za-z0-9+/=]{4,131072}$');

String _decode(String value) => value.replaceAllMapped(
  RegExp(
    r'&(#x[0-9a-f]+|#\d+|amp|quot|apos|lt|gt|nbsp);',
    caseSensitive: false,
  ),
  (match) {
    final entity = match[1]!.toLowerCase();
    const names = {
      'amp': '&',
      'quot': '"',
      'apos': "'",
      'lt': '<',
      'gt': '>',
      'nbsp': ' ',
    };
    if (!entity.startsWith('#')) return names[entity] ?? match[0]!;
    final hex = entity.startsWith('#x');
    final point = int.tryParse(
      entity.substring(hex ? 2 : 1),
      radix: hex ? 16 : 10,
    );
    return point != null &&
            point <= 0x10ffff &&
            (point < 0xd800 || point > 0xdfff)
        ? String.fromCharCode(point)
        : match[0]!;
  },
);

({
  List<BookmarkHtmlEntry> entries,
  Set<String> folders,
  Map<String, String> icons,
  Map<String, List<String>> order,
})
parseBookmarkHtml(String source) {
  if (!RegExp(
    r'<!DOCTYPE\s+NETSCAPE-Bookmark-file-1\s*>',
    caseSensitive: false,
  ).hasMatch(source)) {
    throw const FormatException('请选择浏览器导出的书签 HTML 文件');
  }
  final tokens = RegExp(
    r"""<!--[^]*?-->|<(?:(/)?DL\b[^>]*|H3\b[^>]*>([^]*?)</H3\s*|A\s+((?:"[^"]*"|'[^']*'|[^"'<>])*)>([^]*?)</A\s*)>""",
    caseSensitive: false,
  );
  final href = RegExp(
    r"""(?:^|\s)href\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))""",
    caseSensitive: false,
  );
  final entries = <BookmarkHtmlEntry>[];
  final icons = <String, String>{};
  final icon = RegExp(
    r'''(?:^|\s)icon\s*=\s*["']data:image/(?:png|jpeg|gif|webp|x-icon|vnd\.microsoft\.icon);base64,([A-Za-z0-9+/=]{4,131072})["']''',
    caseSensitive: false,
  );
  final folders = <String>{};
  final levels = <String?>[];
  final order = <String, List<String>>{};
  String? pendingFolder;
  for (final match in tokens.allMatches(source)) {
    if (match[0]!.startsWith('<!--')) continue;
    if (match[2] case final name?) {
      pendingFolder = _decode(name).replaceAll('\u0000', '\ufffd').trim();
    } else if (match[3] case final attributes?) {
      pendingFolder = null;
      final value = href.firstMatch(attributes);
      if (value == null) continue;
      final url = _decode(value[1] ?? value[2] ?? value[3]!).trim();
      final uri = Uri.tryParse(url);
      if (uri == null ||
          !{'http', 'https'}.contains(uri.scheme) ||
          uri.host.isEmpty) {
        continue;
      }
      final title = _decode(match[4]!).trim();
      if (icon.firstMatch(attributes)?[1] case final data?) {
        icons.putIfAbsent(uri.origin, () => data);
      }
      final id = entries.length.toString();
      order.putIfAbsent(levels.lastOrNull ?? '', () => []).add('url:$id');
      entries.add((
        id: id,
        url: url,
        title: title.isEmpty ? url : title,
        folder: levels.isEmpty ? null : levels.last,
      ));
    } else if (match[1] != null) {
      if (levels.isNotEmpty) levels.removeLast();
      pendingFolder = null;
    } else {
      final parent = levels.isEmpty ? null : levels.last;
      final name = pendingFolder;
      final folder = name == null || name.isEmpty
          ? parent
          : parent == null
          ? name
          : '$parent$bookmarkFolderSeparator$name';
      levels.add(folder);
      if (name != null && name.isNotEmpty && folder != null) {
        folders.add(folder);
        order.putIfAbsent(parent ?? '', () => []).add('folder:$folder');
      }
      pendingFolder = null;
    }
  }
  return (entries: entries, folders: folders, icons: icons, order: order);
}

class _BookmarkFolder {
  final folders = <String, _BookmarkFolder>{};
  final entries = <BookmarkHtmlEntry>[];

  _BookmarkFolder folder(String path) {
    var node = this;
    for (final name in path.split(bookmarkFolderSeparator)) {
      node = node.folders.putIfAbsent(name, _BookmarkFolder.new);
    }
    return node;
  }

  void write(
    StringBuffer out,
    String indent,
    String path,
    Map<String, List<String>> order,
    Map<String, String> icons,
  ) {
    out.writeln('$indent<DL><p>');
    final inner = '$indent    ';
    final rows = <(String, void Function())>[
      for (final entry in entries)
        (
          'url:${entry.id}',
          () {
            final uri = Uri.tryParse(entry.url);
            final data =
                uri != null && (uri.scheme == 'https' || uri.scheme == 'http')
                ? icons[uri.origin]
                : null;
            final mime = switch (data) {
              final String value when value.startsWith('iVBORw0KGgo') => 'png',
              final String value when value.startsWith('/9j/') => 'jpeg',
              final String value when value.startsWith('R0lGOD') => 'gif',
              final String value when value.startsWith('UklGR') => 'webp',
              final String value when value.startsWith('AAABAA') => 'x-icon',
              _ => null,
            };
            final icon =
                data == null || mime == null || !_iconBase64.hasMatch(data)
                ? ''
                : ' ICON="data:image/$mime;base64,$data"';
            out.writeln(
              '$inner<DT><A HREF="${_html.convert(entry.url)}"$icon>'
              '${_html.convert(entry.title)}</A>',
            );
          },
        ),
      for (final child in folders.entries)
        (
          'folder:${path.isEmpty ? child.key : '$path$bookmarkFolderSeparator${child.key}'}',
          () {
            final childPath = path.isEmpty
                ? child.key
                : '$path$bookmarkFolderSeparator${child.key}';
            out.writeln('$inner<DT><H3>${_html.convert(child.key)}</H3>');
            child.value.write(out, inner, childPath, order, icons);
          },
        ),
    ];
    final ranks = <String, int>{};
    for (final key in order[path] ?? const <String>[]) {
      ranks.putIfAbsent(key, () => ranks.length);
    }
    final indexed = rows.asMap().entries.toList();
    indexed.sort(
      (a, b) => (ranks[a.value.$1] ?? ranks.length + a.key).compareTo(
        ranks[b.value.$1] ?? ranks.length + b.key,
      ),
    );
    for (final row in indexed) {
      row.value.$2();
    }
    out.writeln('$indent</DL><p>');
  }
}

String exportBookmarkHtml(
  Iterable<BookmarkHtmlEntry> entries,
  Iterable<String> folders, {
  Map<String, List<String>> order = const {},
  Map<String, String> icons = const {},
}) {
  final root = _BookmarkFolder();
  for (final folder in folders) {
    root.folder(folder);
  }
  for (final entry in entries) {
    final folder = entry.folder;
    (folder == null ? root : root.folder(folder)).entries.add(entry);
  }
  final out = StringBuffer('''<!DOCTYPE NETSCAPE-Bookmark-file-1>
<META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
<TITLE>Bookmarks</TITLE>
<H1>Bookmarks</H1>
''');
  root.write(out, '', '', order, icons);
  return out.toString();
}
