import 'package:clear_download/cloud_share.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('previews UC and ordinary Lanzou share messages with the passcode', () {
    const uc = 'https://drive.uc.cn/s/xy12';
    const lanzou = 'https://wwn.lanzouf.com/b01abc';
    for (final (link, platform) in [
      (uc, CloudPlatform.uc),
      (lanzou, CloudPlatform.lanzou),
    ]) {
      final share = CloudShare.singlePreviewPaste('分享文件\n链接：$link\n提取码：a4Bx');
      expect((share?.platform, share?.passcode), (platform, 'a4Bx'));
      expect(
        CloudShare.singlePreviewPaste('$link\nhttps://example.com/a'),
        isNull,
      );
    }
    expect(
      CloudShare.singlePreviewPaste('https://www.ilanzou.com/s/xy12'),
      isNull,
    );
  });

  test('parses Xunlei share messages and both URL passcode formats', () {
    final share = CloudShare.singleXunleiPaste(
      '迅雷网盘分享\n链接：https://pan.xunlei.com/s/ab_c-4\n'
      '提取码：a1b2\n复制这段内容后打开迅雷 App',
    );
    expect((share?.id, share?.passcode), ('ab_c-4', 'a1b2'));
    for (final parameter in ['pass_code', 'pwd']) {
      final link = 'https://pan.xunlei.com/s/ab_c-4?$parameter=b2c3';
      expect(CloudShare.parse(link)?.passcode, 'b2c3');
      expect(
        CloudShare.singleXunleiPaste('$link\nhttps://example.com/file'),
        isNull,
      );
    }
  });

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

  test('does not parse removed cloud share formats', () {
    for (final input in [
      'https://pan.baidu.com/s/1Example?pwd=a001',
      'https://www.alipan.com/s/Example',
      'https://www.alipan.com/t/Example',
      'https://www.aliyundrive.com/s/Example',
      'https://www.guangyapan.com/s/example_1?code=A1b2',
    ]) {
      expect(CloudShare.parse(input), isNull, reason: input);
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
