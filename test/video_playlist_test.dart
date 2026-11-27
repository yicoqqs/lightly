import 'dart:io';

import 'package:clear_download/video_playlist.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory directory;
  late String first;

  File file(String name) => File.fromUri(directory.uri.resolve(name));

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('clear_video_playlist_');
    first = (await file('Episode 1.mp4').create()).path;
    await file('Episode 10.MKV').create();
    await file('Episode 2.avi').create();
    await file('Episode 3.srt').create();
    await Directory.fromUri(directory.uri.resolve('extras.mp4/')).create();
    await file('extras.mp4/extra.mp4').create();
  });

  tearDown(() => directory.delete(recursive: true));

  test(
    'loads playable files in the current directory in episode order',
    () async {
      final playlist = (await VideoPlaylist.load(first))!;
      expect(playlist.items.map((item) => item.name), [
        'Episode 1.mp4',
        'Episode 2.avi',
        'Episode 10.MKV',
      ]);
      expect(playlist.adjacent(forward: false), isNull);
      expect(playlist.nextOnEnd, 1);
      playlist.currentIndex = 2;
      expect(playlist.nextOnEnd, isNull);
      expect(
        await VideoPlaylist.load('http://127.0.0.1:1234/preview/id'),
        isNull,
      );
    },
  );

  test(
    'repeat wraps the list and shuffle visits every video in one pass',
    () async {
      final playlist = (await VideoPlaylist.load(first))!;
      playlist.setMode(VideoPlaylistMode.repeat);
      expect(playlist.adjacent(forward: false), 2);
      playlist.currentIndex = 2;
      expect(playlist.nextOnEnd, 0);

      playlist.setMode(VideoPlaylistMode.shuffle);
      final visited = {playlist.currentIndex};
      for (var index = 1; index < playlist.items.length; index++) {
        final previous = playlist.currentIndex;
        playlist.currentIndex = playlist.nextOnEnd!;
        expect(visited.add(playlist.currentIndex), isTrue);
        expect(playlist.adjacent(forward: false), previous);
      }
      expect(playlist.nextOnEnd, 2);
    },
  );

  test(
    'a one-video playlist can repeat without enabling episode controls',
    () async {
      final playlist = (await VideoPlaylist.load(
        file('extras.mp4/extra.mp4').path,
      ))!;
      playlist.setMode(VideoPlaylistMode.repeat);
      expect(playlist.nextOnEnd, 0);
      expect(playlist.adjacent(forward: false), isNull);
      expect(playlist.adjacent(forward: true), isNull);
    },
  );
}
