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

Uri? resolveBrowserInput(String input) {
  final value = input.trim();
  if (value.isEmpty) return null;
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
