import 'cloud_share.dart';
import 'download_engine.dart';
import 'quark_share.dart';

/// Uses the same provider adapter for preview and queued downloads.
class NativeCloudShareClient implements SharePreviewClient {
  NativeCloudShareClient(this.engine, this.share);

  final DownloadEngine engine;
  final CloudShare share;
  List<QuarkShareEntry>? _firstPage;

  static String source(CloudShare share) {
    return Uri.https(share.uri.host, share.uri.path).toString();
  }

  @override
  Future<QuarkShareSession> open(CloudShare share, {String? passcode}) async {
    final code = passcode ?? share.passcode ?? '';
    final preview = await _preview(code, '0');
    _firstPage = _entries(preview, '0');
    return QuarkShareSession(share.id, code, preview['title'] as String? ?? '');
  }

  @override
  Future<List<QuarkShareEntry>> list(
    QuarkShareSession session, {
    String directory = '0',
  }) async {
    if (_firstPage case final entries? when directory == '0') {
      _firstPage = null;
      return entries;
    }
    return _entries(await _preview(session.token, directory), directory);
  }

  Future<Map> _preview(String passcode, String directory) async {
    try {
      return await engine.call('previewCloudShare', [
            source(share),
            passcode,
            directory,
          ])
          as Map;
    } on StateError catch (error) {
      throw QuarkShareException(error.message);
    }
  }

  List<QuarkShareEntry> _entries(Map preview, String directory) => [
    for (final item in (preview['entries'] as List).cast<Map>())
      QuarkShareEntry(
        id: item['id'] as String,
        name: item['name'] as String,
        size: item['size'] as int,
        isDirectory: item['dir'] as bool,
        token: item['downloadable'] == false ? '' : item['id'] as String,
        parentId: directory,
      ),
  ];

  @override
  void close() => _firstPage = null;
}
