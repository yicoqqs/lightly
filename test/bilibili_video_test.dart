import 'package:clear_download/bilibili_video.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('detects B 站 share text, short links and selected parts', () {
    final link = BilibiliLink.parse(
      '【B站视频】 https://www.bilibili.com/video/BV1GJ411x7h7/?p=2&share_source=copy',
    );
    expect(link?.id, 'BV1GJ411x7h7');
    expect(link?.page, 2);
    expect(BilibiliLink.parse('https://b23.tv/AbCd123')?.id, isNull);
    expect(
      BilibiliLink.parse(
        'https://www.bilibili.com.evil.example/video/BV1GJ411x7h7',
      ),
      isNull,
    );
    expect(
      BilibiliLink.parse('https://www.bilibili.com/video/av12345')?.id,
      'av12345',
    );
    expect(
      BilibiliLink.isUnsupportedWork(
        Uri.parse('https://www.bilibili.com/cheese/play/ep123'),
      ),
      isTrue,
    );
  });

  test('maps the requested P to the corresponding B 站 cid', () {
    final video = BilibiliVideo.fromJson({
      'bvid': 'BV1GJ411x7h7',
      'title': '作品',
      'pages': [
        {'cid': 10, 'part': '第一段'},
        {'cid': 20, 'part': '第二段'},
      ],
    }, 2);
    expect(video.parts[video.initialPart].cid, 20);
  });

  test('accepts a full single-file stream and rejects trial playback', () {
    const stream = {
      'url': 'https://test.bilivideo.com/video.mp4',
      'size': 1024,
    };
    final result = BilibiliClient.parseMedia({
      'quality': 64,
      'durl': [stream],
    });
    expect(result.qualities[result.qualityCode], '720P');
    expect(result.size, 1024);
    expect(
      () => BilibiliClient.parseMedia({
        'is_preview': 1,
        'durl': [stream],
      }),
      throwsFormatException,
    );
    expect(
      () => BilibiliClient.parseMedia({
        'durl': [stream, stream],
      }),
      throwsFormatException,
    );
  });

  test(
    'lists only resolutions available to the anonymous playback request',
    () {
      final result = BilibiliClient.parseMedia({
        'quality': 64,
        'accept_quality': [80, 64, 32, 16],
        'support_formats': [
          {'quality': 32, 'need_login': true},
        ],
        'durl': [
          {'url': 'https://test.bilivideo.com/video.mp4', 'size': 1024},
        ],
      });
      expect(result.qualityCode, 64);
      expect(result.qualities, {64: '720P', 16: '360P'});
    },
  );

  test(
    'DASH uses returned resolutions and pairs selected video with audio',
    () {
      Map<String, Object> video(
        int code,
        String name,
        int codec,
        int bitrate,
      ) => {
        'id': code,
        'baseUrl': 'https://test.bilivideo.com/$name.m4s',
        'codecid': codec,
        'bandwidth': bitrate,
      };
      final data = {
        'accept_quality': [120, 80, 64],
        'dash': {
          'video': [
            video(80, '1080-hevc', 12, 6000),
            video(80, '1080-avc', 7, 5000),
            video(64, '720', 7, 3000),
          ],
          'audio': [
            {
              'base_url': 'https://test.bilivideo.com:8082/audio.m4s',
              'backup_url': [
                'https://test.bilivideo.com/audio.m4s',
                'https://external.example/audio.m4s',
                'https://test.bilivideo.com/audio.m4s',
                'https://backup.bilivideo.cn/audio.m4s',
              ],
              'bandwidth': 100,
            },
          ],
        },
      };
      final hd = BilibiliClient.parseDash(data)!;
      expect(hd.qualityCode, 80);
      expect(hd.qualities, {80: '1080P', 64: '720P'});
      expect(hd.url.path, '/1080-avc.m4s');
      expect(hd.audioUrl?.path, '/audio.m4s');
      expect(hd.audioBackups.map((url) => url.host), ['backup.bilivideo.cn']);
      expect(BilibiliClient.parseDash(data, requested: 64)?.qualityCode, 64);
      expect(
        () => BilibiliClient.parseDash({...data, 'is_preview': true}),
        throwsFormatException,
      );
    },
  );
}
