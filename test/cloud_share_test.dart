import 'package:clear_download/cloud_share.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('recognizes the YunX cloud share platforms and extracts their IDs', () {
    const cases = [
      (
        'https://pan.quark.cn/s/Ab12?pwd=abcd',
        CloudPlatform.quark,
        'Ab12',
        'abcd',
      ),
      ('https://drive.uc.cn/s/xy12', CloudPlatform.uc, 'xy12', null),
      ('https://pan.xunlei.com/s/ab_c-4', CloudPlatform.xunlei, 'ab_c-4', null),
      (
        '百度链接 https://pan.baidu.com/s/1Ab-c，提取码：x001',
        CloudPlatform.baidu,
        'Ab-c',
        'x001',
      ),
      (
        'https://yun.139.com/shareweb/#/w/i/Ab_cd',
        CloudPlatform.c139,
        'Ab_cd',
        null,
      ),
      (
        'https://123865.com/s/2785Vv-T4Ded',
        CloudPlatform.pan123,
        '2785Vv-T4Ded',
        null,
      ),
      (
        'https://901.share.123pan.cn/123pan/2785Vv-T4Ded',
        CloudPlatform.pan123,
        '2785Vv-T4Ded',
        null,
      ),
      (
        'https://www.123pan.cn/api/srr?sk=2785Vv-T4Ded&st=s',
        CloudPlatform.pan123,
        '2785Vv-T4Ded',
        null,
      ),
      (
        'https://115cdn.com/s/sws8lxs36jf?password=n307',
        CloudPlatform.pan115,
        'sws8lxs36jf',
        'n307',
      ),
      (
        'https://115.com/sws8lxs36jf-n307/',
        CloudPlatform.pan115,
        'sws8lxs36jf',
        'n307',
      ),
      (
        'https://www.guangyapan.com/s/a-b_1',
        CloudPlatform.guangya,
        'a-b_1',
        null,
      ),
      (
        'https://www.ilanzou.com/s/a-b_1?pass=abcd',
        CloudPlatform.ilanzou,
        'a-b_1',
        'abcd',
      ),
      (
        'https://my.lanzoux.com/abc123 密码 abcd',
        CloudPlatform.lanzou,
        'abc123',
        'abcd',
      ),
    ];
    for (final (input, platform, id, passcode) in cases) {
      final share = CloudShare.parse(input);
      expect(
        (share?.platform, share?.id, share?.passcode),
        (platform, id, passcode),
        reason: input,
      );
    }
  });

  test('does not treat lookalike hosts or embedded URLs as cloud shares', () {
    for (final input in [
      'https://pan.quark.cn.example.com/s/abc',
      'https://example.com/?url=https://pan.quark.cn/s/abc',
      'https://pan.quark.cn@evil.example/s/abc',
      'https://evil.example@pan.quark.cn/s/abc',
      'https://pan.quark.cn/download.zip',
    ]) {
      expect(CloudShare.parse(input), isNull, reason: input);
    }
  });
}
