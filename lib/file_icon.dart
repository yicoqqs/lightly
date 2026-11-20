import 'package:flutter/material.dart';

Widget fileIconTile(
  ColorScheme colors,
  String icon, {
  bool highlighted = false,
  bool warm = false,
}) {
  return Container(
    width: 34,
    height: 34,
    alignment: Alignment.center,
    decoration: BoxDecoration(
      color: warm
          ? colors.secondaryContainer
          : highlighted
          ? colors.primaryContainer
          : colors.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(8),
    ),
    child: Image.asset(
      'assets/file-icons/$icon.png',
      width: 21,
      height: 21,
      excludeFromSemantics: true,
      color: warm
          ? colors.onSecondaryContainer
          : highlighted
          ? colors.onPrimaryContainer
          : colors.onSurfaceVariant,
    ),
  );
}

String fileIconForName(String name) {
  final dot = name.lastIndexOf('.');
  final extension = dot < 0 ? '' : name.substring(dot + 1).toLowerCase();
  return switch (extension) {
    'wav' ||
    'flac' ||
    'mp3' ||
    'aac' ||
    'm4a' ||
    'ogg' ||
    'opus' ||
    'wma' ||
    'ape' ||
    'aiff' ||
    'm4b' ||
    'alac' ||
    'dsf' ||
    'dff' => 'file-audio',
    'mp4' ||
    'mkv' ||
    'mov' ||
    'avi' ||
    'webm' ||
    'wmv' ||
    'm4v' ||
    'ts' ||
    'flv' ||
    'rmvb' ||
    'm2ts' ||
    'mpeg' ||
    'mpg' ||
    'm3u8' => 'file-video',
    'jpg' ||
    'jpeg' ||
    'png' ||
    'webp' ||
    'gif' ||
    'bmp' ||
    'heic' ||
    'svg' ||
    'tif' ||
    'tiff' ||
    'avif' ||
    'ico' ||
    'raw' ||
    'dng' ||
    'psd' ||
    'cr2' ||
    'nef' => 'file-image',
    'zip' ||
    'rar' ||
    '7z' ||
    'tar' ||
    'gz' ||
    'bz2' ||
    'xz' ||
    'tgz' ||
    'zst' ||
    'cab' ||
    '001' => 'file-archive',
    'pdf' ||
    'epub' ||
    'mobi' ||
    'azw' ||
    'azw3' ||
    'djvu' ||
    'cbz' ||
    'cbr' => 'book-open',
    'xls' ||
    'xlsx' ||
    'xlsm' ||
    'csv' ||
    'ods' ||
    'tsv' ||
    'numbers' => 'file-spreadsheet',
    'ppt' || 'pptx' || 'odp' || 'key' => 'presentation',
    'doc' ||
    'docx' ||
    'txt' ||
    'rtf' ||
    'odt' ||
    'md' ||
    'wps' ||
    'pages' ||
    'log' ||
    'srt' ||
    'ass' ||
    'ssa' ||
    'vtt' ||
    'lrc' ||
    'cue' => 'file-text',
    'json' ||
    'xml' ||
    'html' ||
    'htm' ||
    'css' ||
    'js' ||
    'jsx' ||
    'tsx' ||
    'py' ||
    'dart' ||
    'java' ||
    'rs' ||
    'kt' ||
    'c' ||
    'cpp' ||
    'h' ||
    'cs' ||
    'go' ||
    'php' ||
    'sql' ||
    'ini' ||
    'yaml' ||
    'yml' ||
    'toml' ||
    'conf' => 'file-code',
    'exe' ||
    'msi' ||
    'msix' ||
    'apk' ||
    'aab' ||
    'ipa' ||
    'deb' ||
    'rpm' ||
    'bat' ||
    'cmd' ||
    'sh' ||
    'ps1' ||
    'dll' => 'file-terminal',
    'iso' || 'img' || 'dmg' || 'vhd' || 'vhdx' || 'vmdk' => 'disc-3',
    'ttf' || 'otf' || 'woff' || 'woff2' || 'ttc' => 'file-type',
    'torrent' => 'magnet',
    _ => 'file',
  };
}
