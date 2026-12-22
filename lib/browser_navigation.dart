const browserDownloadsTab = -1;

/// Selection of browser and application tabs, independent of the renderer.
class BrowserNavigation {
  int _active = 0;
  int _lastWebTab = 0;
  bool _downloadsOpen = false;

  int get active => _active;
  int get lastWebTab => _lastWebTab;
  bool get downloadsOpen => _downloadsOpen;
  bool get showingDownloads => _active == browserDownloadsTab;

  void select(int tab) {
    _active = tab;
    if (tab >= 0) _lastWebTab = tab;
    if (showingDownloads) _downloadsOpen = true;
  }

  void replaceWebTab(int oldTab, int newTab) {
    if (_lastWebTab == oldTab) _lastWebTab = newTab;
    if (_active == oldTab) _active = newTab;
  }

  int? preferredWebTab(Iterable<int> openTabs) =>
      openTabs.contains(_lastWebTab) ? _lastWebTab : openTabs.lastOrNull;

  /// Returns the tab to select if the Downloads tab was in the foreground.
  int? closeDownloads(Iterable<int> openWebTabs) {
    _downloadsOpen = false;
    return showingDownloads ? preferredWebTab(openWebTabs) : null;
  }
}

Uri? browserWebAddress(String? value) {
  final uri = value == null ? null : Uri.tryParse(value);
  return uri != null &&
          (uri.scheme == 'http' || uri.scheme == 'https') &&
          uri.host.isNotEmpty &&
          uri.userInfo.isEmpty
      ? uri
      : null;
}

const browserExtensionsUrl = 'chrome://extensions/';

Uri? browserExtensionsPage(String value) {
  if (value == 'chrome://extensions') return Uri.parse(browserExtensionsUrl);
  if (value.startsWith(browserExtensionsUrl)) {
    return Uri.tryParse(value);
  }
  return null;
}

String _withoutPathQuotes(String value) =>
    value.length >= 2 && value.startsWith('"') && value.endsWith('"')
    ? value.substring(1, value.length - 1)
    : value;

final _drivePath = RegExp(r'^[a-zA-Z]:[\\/]');
final _fileScheme = RegExp(r'^file:', caseSensitive: false);

bool _localInput(String value) =>
    _drivePath.hasMatch(value) ||
    _fileScheme.hasMatch(value) ||
    value.startsWith(r'\\') ||
    value.startsWith('//');

// A typed file URL is already escaped. Explorer's "Copy as path" yields a
// quoted native path, where # and % are literal characters in the file name.
Uri? browserLocalHtmlAddress(String input) {
  final value = _withoutPathQuotes(input.trim());
  if (value.contains(RegExp(r'[\x00-\x1f\x7f]'))) return null;
  try {
    final Uri uri;
    if (_drivePath.hasMatch(value)) {
      uri = Uri.file(value, windows: true);
    } else {
      if (!_fileScheme.hasMatch(value) ||
          !RegExp(
            r'^file:/{1,3}[a-z]:/',
            caseSensitive: false,
          ).hasMatch(value) ||
          value.contains(r'\') ||
          value.contains(RegExp(r'%(?![a-fA-F0-9]{2})'))) {
        return null;
      }
      uri = Uri.parse(value);
    }
    final segments = uri.pathSegments;
    if (uri.scheme != 'file' ||
        uri.authority.isNotEmpty ||
        segments.length < 2 ||
        !RegExp(r'^[a-zA-Z]:$').hasMatch(segments.first) ||
        !RegExp(r'\.html?$', caseSensitive: false).hasMatch(segments.last)) {
      return null;
    }
    final invalid = RegExp(r'[\x00-\x1f\x7f\\/:*?"<>|]');
    for (final part in segments.skip(1)) {
      if (part.isEmpty ||
          invalid.hasMatch(part) ||
          part.endsWith('.') ||
          part.endsWith(' ')) {
        return null;
      }
    }
    return Uri.file(segments.join(r'\'), windows: true).replace(
      query: uri.hasQuery ? uri.query : null,
      fragment: uri.hasFragment ? uri.fragment : null,
    );
  } on FormatException {
    return null;
  } on ArgumentError {
    return null;
  }
}

Uri? resolveBrowserInput(String input) {
  final value = input.trim();
  if (value.isEmpty) return null;
  // Never disclose an unsupported local path to a search engine.
  if (_localInput(_withoutPathQuotes(value))) {
    return browserLocalHtmlAddress(value);
  }
  if (value.toLowerCase().startsWith('view-source:') &&
      _localInput(
        _withoutPathQuotes(value.substring('view-source:'.length).trim()),
      )) {
    return null;
  }
  final explicit = browserWebAddress(value);
  if (explicit != null) return explicit;
  if (!value.contains(RegExp(r'\s|://'))) {
    final inferred = browserWebAddress('https://$value');
    if (inferred != null &&
        (inferred.host.contains('.') || inferred.host == 'localhost')) {
      return inferred;
    }
  }
  return Uri.https('www.bing.com', '/search', {'q': value});
}
