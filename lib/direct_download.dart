import 'dart:io';

const directDownloadExtensions = {
  '.zip',
  '.7z',
  '.rar',
  '.tar',
  '.gz',
  '.iso',
  '.exe',
  '.msi',
  '.apk',
};

String? downloadLinkFilename(Uri uri) {
  final name = uri.pathSegments.lastOrNull;
  if (name == null) return null;
  final dot = name.lastIndexOf('.');
  if (dot < 0 ||
      !directDownloadExtensions.contains(name.substring(dot).toLowerCase())) {
    return null;
  }
  return name;
}

/// A URL typed into the address bar may still be an HTML page. Let the
/// browser handle it when HEAD is refused or doesn't identify a download.
Future<bool> isDirectAttachment(Uri uri) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 3);
  try {
    final request = await client
        .headUrl(uri)
        .timeout(const Duration(seconds: 3));
    final response = await request.close().timeout(const Duration(seconds: 3));
    return response.statusCode == HttpStatus.ok &&
        (response.headers.contentType?.mimeType == 'application/octet-stream' ||
            response.headers
                    .value('content-disposition')
                    ?.toLowerCase()
                    .startsWith('attachment') ==
                true);
  } on Exception {
    return false;
  } finally {
    client.close(force: true);
  }
}
