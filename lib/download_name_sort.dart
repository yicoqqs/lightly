final _nameParts = RegExp(r'[0-9]+|[^0-9]+');

int compareDownloadNames(String a, String b) {
  final left = a.toLowerCase();
  final right = b.toLowerCase();
  final leftParts = _nameParts.allMatches(left).iterator;
  final rightParts = _nameParts.allMatches(right).iterator;
  while (leftParts.moveNext()) {
    if (!rightParts.moveNext()) return 1;
    final leftPart = leftParts.current[0]!;
    final rightPart = rightParts.current[0]!;
    final leftStartsWithDigit =
        leftPart.codeUnitAt(0) >= 48 && leftPart.codeUnitAt(0) <= 57;
    final rightStartsWithDigit =
        rightPart.codeUnitAt(0) >= 48 && rightPart.codeUnitAt(0) <= 57;
    final comparison = leftStartsWithDigit && rightStartsWithDigit
        ? BigInt.parse(leftPart).compareTo(BigInt.parse(rightPart))
        : leftPart.compareTo(rightPart);
    if (comparison != 0) return comparison;
  }
  if (rightParts.moveNext()) return -1;
  return left.compareTo(right);
}
