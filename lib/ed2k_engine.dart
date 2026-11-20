class Ed2kLink {
  const Ed2kLink(this.name, this.size);
  final String name;
  final int size;

  static Ed2kLink? parse(String source) {
    final match = RegExp(
      r'^ed2k://\|file\|([^|]+)\|([0-9]+)\|[0-9a-f]{32}\|(?:[^|]*\|)*/(?:\|sources,[^|]+\|/)?$',
      caseSensitive: false,
    ).firstMatch(source.trim());
    if (match == null) return null;
    final size = int.tryParse(match[2]!);
    if (size == null || size <= 0) return null;
    var name = match[1]!;
    try {
      name = Uri.decodeComponent(name);
    } on FormatException {
      // Some clients leave literal percent characters in the filename.
    }
    return Ed2kLink(name, size);
  }
}

class Ed2kTaskMissing implements Exception {}
