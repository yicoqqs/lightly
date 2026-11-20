/// Converts public GitHub web URLs into download URLs at submission time.
String resolveGitHubDownload(String source) {
  final uri = Uri.tryParse(source);
  if (uri == null ||
      !['http', 'https'].contains(uri.scheme) ||
      uri.host.toLowerCase() != 'github.com' ||
      uri.userInfo.isNotEmpty ||
      (uri.hasPort && uri.port != 443 && uri.port != 80)) {
    return source;
  }
  final parts = uri.pathSegments.toList();
  if (parts.isNotEmpty && parts.last.isEmpty) parts.removeLast();
  if (parts.length < 2 ||
      !parts.take(2).every(RegExp(r'^[A-Za-z0-9_.-]+$').hasMatch)) {
    return source;
  }
  final owner = parts[0];
  final repo = parts[1];
  if (parts.length == 2 && !repo.endsWith('.git')) {
    return Uri.https('github.com', '/$owner/$repo/archive/HEAD.zip').toString();
  }
  if (parts.length >= 5 && parts[2] == 'blob') {
    // GitHub resolves refs containing slashes before redirecting to raw data.
    parts[2] = 'raw';
    return Uri(
      scheme: 'https',
      host: 'github.com',
      pathSegments: parts,
    ).toString();
  }
  return source;
}
