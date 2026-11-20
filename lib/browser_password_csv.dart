/// Reads the UTF-8 CSV produced by Chromium's password export.
List<List<String>> readBrowserPasswordCsv(String source) {
  final rows = <List<String>>[];
  var row = <String>[];
  final field = StringBuffer();
  var quoted = false;
  var closedQuote = false;

  void endField() {
    row.add(field.toString());
    field.clear();
    closedQuote = false;
  }

  void endRow() {
    endField();
    if (row.any((value) => value.isNotEmpty)) rows.add(row);
    row = [];
  }

  for (var i = source.startsWith('\ufeff') ? 1 : 0; i < source.length; i++) {
    final char = source[i];
    if (quoted) {
      if (char != '"') {
        field.write(char);
      } else if (i + 1 < source.length && source[i + 1] == '"') {
        field.write('"');
        i++;
      } else {
        quoted = false;
        closedQuote = true;
      }
    } else if (char == ',') {
      endField();
    } else if (char == '\r' || char == '\n') {
      endRow();
      if (char == '\r' && i + 1 < source.length && source[i + 1] == '\n') i++;
    } else if (closedQuote || (char == '"' && field.isNotEmpty)) {
      throw const FormatException('Invalid CSV field');
    } else if (char == '"') {
      quoted = true;
    } else {
      field.write(char);
    }
  }
  if (quoted) throw const FormatException('Unterminated CSV field');
  endRow();
  return rows;
}
