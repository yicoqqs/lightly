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

/// Local web downloads can require the session of the browser that opened them.
bool isLocalBrowserDownload(Uri uri) {
  if (uri.scheme != 'http' && uri.scheme != 'https') return false;
  final host = uri.host;
  if (host == 'localhost' || host == 'localhost.') return true;
  final address = InternetAddress.tryParse(host);
  if (address == null) return false;
  final bytes = address.rawAddress;
  if (address.type == InternetAddressType.IPv4) {
    final first = bytes[0];
    final second = bytes[1];
    return first == 10 ||
        first == 127 ||
        (first == 169 && second == 254) ||
        (first == 172 && second >= 16 && second <= 31) ||
        (first == 192 && second == 168);
  }
  return address.isLoopback ||
      (bytes[0] & 0xfe) == 0xfc ||
      (bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80);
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
