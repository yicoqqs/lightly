import 'package:clear_download/bookmark_html.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('HTML round trip preserves mixed order, nested directories and icons', () {
    const origin = 'https://example.com';
    const png =
        'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jR1sAAAAASUVORK5CYII=';
    final html = exportBookmarkHtml(
      [
        (id: 'a', url: '$origin/a', title: 'A', folder: null),
        (id: 'b', url: '$origin/a', title: 'B', folder: null),
        (id: 'c', url: '$origin/c', title: 'C', folder: '资料'),
        (id: 'copy', url: '$origin/a', title: 'A', folder: null),
      ],
      ['资料', '资料 ／ 子目录'],
      order: {
        '': ['url:copy', 'folder:资料', 'url:b', 'url:a'],
        '资料': ['folder:资料 ／ 子目录', 'url:c'],
      },
      icons: {origin: png},
    );
    final restored = parseBookmarkHtml(html);
    expect(restored.order[''], ['url:0', 'folder:资料', 'url:2', 'url:3']);
    expect(restored.order['资料'], ['folder:资料 ／ 子目录', 'url:1']);
    expect(restored.entries.map((entry) => entry.title), ['A', 'C', 'B', 'A']);
    expect(restored.folders, {'资料', '资料 ／ 子目录'});
    expect(restored.icons, {origin: png});
  });
}
