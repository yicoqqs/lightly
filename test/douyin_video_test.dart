import 'package:clear_download/douyin_video.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('recognizes short and full links in Douyin share text', () {
    expect(
      DouyinLink.parse('复制打开抖音 https://v.douyin.com/abc123/。')?.uri.toString(),
      'https://v.douyin.com/abc123/',
    );
    expect(
      DouyinLink.parse(
        'https://www.iesdouyin.com/share/video/1234567890/?x=1',
      )?.uri.toString(),
      'https://www.douyin.com/video/1234567890',
    );
    expect(
      DouyinLink.parse('https://v.douyin.com.example.org/abc123/'),
      isNull,
    );
    expect(DouyinLink.parse('https://user@v.douyin.com/abc123/'), isNull);
  });

  test('recognizes only a single numeric work ID on the Douyin feed', () {
    expect(
      DouyinLink.parse(
        'https://www.douyin.com/jingxuan?modal_id=7706444912656534810',
      )?.uri.toString(),
      'https://www.douyin.com/video/7706444912656534810',
    );
    for (final url in [
      'https://www.douyin.com/jingxuan?modal_id=invalid',
      'https://www.douyin.com/jingxuan?modal_id=1234567890&modal_id=9876543210',
      'https://www.douyin.com.example.org/jingxuan?modal_id=1234567890',
    ]) {
      expect(DouyinLink.parse(url), isNull);
    }
  });

  test('extracts a short link from copied share text with a trailing code', () {
    const text =
        '4.15 复制打开抖音，看看【游戏鹅的作品】T1一比三出局后舆论转向 '
        '韩网倒戈力挺BLG夺冠 ... https://v.douyin.com/Yr5lJsiwikA/ '
        '01/08 B@t.re NJI:/ :7pm  ';
    expect(
      DouyinLink.parse(text)?.uri.toString(),
      'https://v.douyin.com/Yr5lJsiwikA/',
    );
  });

  test('rejects media addresses outside the supported HTTPS domains', () {
    expect(
      DouyinVideo.fromJson({'url': 'https://v3-web.douyinvod.com/a.mp4'}).title,
      '抖音视频',
    );
    for (final url in [
      'https://douyinvod.com.example.org/a.mp4',
      'http://v3-web.douyinvod.com/a.mp4',
      'https://127.0.0.1/a.mp4',
    ]) {
      expect(() => DouyinVideo.fromJson({'url': url}), throwsFormatException);
    }
  });
}
