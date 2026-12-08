import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

final class _WinHttpProxyConfig extends Struct {
  @Int32()
  external int autoDetect;

  external Pointer<Utf16> autoConfigUrl;
  external Pointer<Utf16> proxy;
  external Pointer<Utf16> bypass;
}

/// Reads the current Windows user's manual proxy for an HTTPS media request.
String? windowsMediaProxy(Uri target) {
  if (!Platform.isWindows || target.scheme != 'https') return null;
  final readConfig = DynamicLibrary.open('winhttp.dll').lookupFunction<
    Int32 Function(Pointer<_WinHttpProxyConfig>),
    int Function(Pointer<_WinHttpProxyConfig>)
  >('WinHttpGetIEProxyConfigForCurrentUser');
  final freeString = DynamicLibrary.open('kernel32.dll')
      .lookupFunction<Pointer<Void> Function(Pointer<Void>),
        Pointer<Void> Function(Pointer<Void>)>('GlobalFree');
  final config = calloc<_WinHttpProxyConfig>();
  try {
    if (readConfig(config) == 0 || config.ref.proxy == nullptr) return null;
    if (config.ref.bypass != nullptr) {
      for (final entry in config.ref.bypass.toDartString().toLowerCase().split(';')) {
        final pattern = entry.trim();
        if (pattern.isEmpty) continue;
        final host = target.host.toLowerCase();
        if (pattern == '<local>' && !host.contains('.')) return null;
        final wildcard = RegExp.escape(pattern).replaceAll(r'\*', '.*');
        if (RegExp('^$wildcard\$').hasMatch(host)) return null;
      }
    }
    String? server;
    for (final entry in config.ref.proxy.toDartString().split(';')) {
      final separator = entry.indexOf('=');
      if (separator == -1) {
        server ??= entry.trim();
      } else if (entry.substring(0, separator).trim().toLowerCase() == 'https') {
        server = entry.substring(separator + 1).trim();
        break;
      }
    }
    if (server == null || server.isEmpty) return null;
    final uri = Uri.tryParse(server.contains('://') ? server : 'http://$server');
    if (uri == null || uri.scheme != 'http' || uri.host.isEmpty ||
        uri.userInfo.isNotEmpty || uri.hasQuery || uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      return null;
    }
    final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
    return 'PROXY $host:${uri.port}';
  } finally {
    for (final string in [config.ref.autoConfigUrl, config.ref.proxy, config.ref.bypass]) {
      if (string != nullptr) freeString(string.cast());
    }
    calloc.free(config);
  }
}
