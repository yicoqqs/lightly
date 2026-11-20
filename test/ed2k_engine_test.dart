import 'package:clear_download/ed2k_engine.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('parses file links with optional sources and rejects non-file links', () {
    const hash = '0123456789abcdef0123456789abcdef';
    final link = Ed2kLink.parse(
      'ed2k://|file|sample%20file.zip|1024|$hash|/|sources,example.com:4662|/',
    );
    expect(link?.name, 'sample file.zip');
    expect(link?.size, 1024);
    expect(Ed2kLink.parse('ed2k://|server|example.com|4661|/'), isNull);
    expect(Ed2kLink.parse('ed2k://|file|x.zip|0|$hash|/'), isNull);
  });
}
