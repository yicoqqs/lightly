import 'dart:io';

import 'package:clear_download/video_playback_preferences.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('restores local player preferences across instances', () {
    final directory = Directory.systemTemp.createTempSync('lightly-player-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/video-playback.json');
    final first = VideoPlaybackPreferences(file);
    final second = VideoPlaybackPreferences(file);

    expect(first.load(), (volume: 100, speedIndex: 1));
    expect(second.load(), (volume: 100, speedIndex: 1));
    first.save(volume: 0);
    second.save(speedIndex: 3);
    expect(VideoPlaybackPreferences(file).load(), (volume: 0, speedIndex: 3));

    first.save(volume: 37);
    expect(VideoPlaybackPreferences(file).load(), (volume: 37, speedIndex: 3));
  });

  test('invalid local preferences fall back per field', () {
    final directory = Directory.systemTemp.createTempSync('lightly-player-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File('${directory.path}/video-playback.json')
      ..writeAsStringSync('{"volume":42,"speedIndex":99}');

    expect(VideoPlaybackPreferences(file).load(), (volume: 42, speedIndex: 1));
    file.writeAsStringSync('invalid');
    expect(VideoPlaybackPreferences(file).load(), (volume: 100, speedIndex: 1));
  });
}
