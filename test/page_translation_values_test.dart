import 'package:clear_download/page_translation_values.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'checks units, version components, percentages, and repeated values',
    () {
      final check = PageTranslationValues(
        'Verify version 1.20.3, free 1,024 MB, and wait 15 seconds twice. '
        'After 15 seconds, verify the 12.5% limit.',
      );
      expect(check.unmatched('请检查版本 1.2.3，释放 １，０２４ ＭＢ，等待15秒后检查 12.6％ 的限制。'), [
        'version 1.20.3',
        '15 seconds',
        '12.5%',
      ]);
      expect(
        check.unmatched(
          '检查百分之十二点五的限制。验证 1.20.3 版，释放1,024兆字节。'
          '等待十五秒，之后再等待15秒。',
        ),
        isEmpty,
      );
    },
  );

  test('equivalent times and decimal notation pass without retrying', () {
    final check = PageTranslationValues(
      'Allow 1 minute for the service. Wait 15 minutes for the scan. '
      'Set the delay to 0.5 hours. Reserve 2.50 GB and wait 10 to 15 seconds.',
    );
    expect(
      check.unmatched(
        '服务需要60秒。扫描请等待一刻钟。'
        '延迟设置为半小时。预留2.5 GB，等待10到15秒。',
      ),
      isEmpty,
    );
    expect(
      check.unmatched(
        '服务需要60秒。扫描请等待15秒。'
        '延迟设置为半小时。预留2.5 GiB，等待15到10秒。',
      ),
      ['15 minutes', '2.50 GB', '10 to 15 seconds'],
    );
  });

  test('handles only explicit versions and supported measurements', () {
    expect(
      PageTranslationValues(
        'See 2026.12.04 or 192.168.0.1, use file2, and run at 15 MB/s.',
      ).unmatched('打开指定的页面。'),
      isEmpty,
    );
    expect(
      PageTranslationValues(
        'Install v1.25 before saving.',
      ).unmatched('保存前请安装1.25 GB的文件。'),
      ['v1.25'],
    );
    expect(
      PageTranslationValues(
        'Stay on v1.25.3-beta.2.',
      ).unmatched('请继续使用版本1.25.3-beta.2。'),
      isEmpty,
    );
  });

  test('detects explicitly reversed limits and accepts equivalent wording', () {
    final check = PageTranslationValues(
      'Wait at least 15 seconds and use no more than 2 GB.',
    );
    expect(check.unmatched('最多等待15秒，使用至少2 GB。'), [
      'at least 15 seconds',
      'no more than 2 GB',
    ]);
    expect(check.unmatched('等待15秒以上，使用2GB以内。'), isEmpty);
    expect(check.unmatched('等待不少于15秒，使用不超过2 GB。'), isEmpty);
    expect(check.unmatched('等待15秒，使用2 GB。', requireBounds: true), [
      'at least 15 seconds',
      'no more than 2 GB',
    ]);
    final percent = PageTranslationValues('Reserve up to 12.5%.');
    expect(percent.unmatched('至少预留百分之十二点五。'), ['up to 12.5%']);
    expect(percent.unmatched('最多预留百分之十二点五。'), isEmpty);
  });

  test(
    'retranslates just the failed rows while keeping commands and constraints',
    () async {
      final inputs = [
        'Open the settings page.',
        'Do not run ZX81 until at least 15 seconds have passed.',
        'Install version 1.20.3 before enabling updates.',
        'The cache needs 2 GB of available storage.',
      ];
      final calls = <List<String>>[];
      final outputs = await translateWithValueChecks(inputs, (batch) async {
        calls.add(batch);
        if (calls.length == 1) {
          return ['打开设置。', '至少15分钟后方可运行ZX81。', '开启更新前安装1.2.3。', '缓存需要2 GB。'];
        }
        return ['至少等待ZX71秒后，才能运行ZX81。', '启用更新前请安装ZX71。'];
      }, isCurrent: () => true);

      expect(calls, [
        inputs,
        [
          'Do not run ZX81 until at least ZX71 seconds have passed.',
          'Install ZX71 before enabling updates.',
        ],
      ]);
      expect(outputs, [
        '打开设置。',
        '至少等待15秒后，才能运行ZX81。',
        '启用更新前请安装版本 1.20.3。',
        '缓存需要2 GB。',
      ]);
    },
  );

  test(
    'keeps the first translation when a retry loses protected data',
    () async {
      final inputs = [
        'Wait 15 seconds.',
        'Run ZX81 after 15 seconds.',
        'Wait for 15 seconds after releasing ZX71.',
        'Choose the 2 GB file.',
        'Wait for 15 seconds before restarting the app.',
      ];
      final initial = [
        '等待15分钟。',
        '15分钟后运行ZX81。',
        '松开ZX71后等待15分钟。',
        '请选择2 TB的文件。',
        '等待15分钟后重启应用程序。',
      ];
      var calls = 0;
      final output = await translateWithValueChecks(inputs, (batch) async {
        if (++calls == 1) return initial;
        expect(batch, hasLength(4));
        return ['请等待。', '等待ZX71秒后运行。', '请选择ZX71或ZX71。', '等待ZX71秒重启应用程序。'];
      }, isCurrent: () => true);
      expect(output, initial);
      expect(calls, 2);
      expect(PageTranslationValues(inputs[0]).unmatched(output[0]), [
        '15 seconds',
      ]);
    },
  );

  test(
    'preserves useful text after a failed retry and cancels stale requests',
    () async {
      const source = ['Wait for 15 seconds.'];
      const initial = ['等待15分钟。'];
      var calls = 0;
      expect(
        await translateWithValueChecks(source, (_) async {
          if (++calls == 1) return initial;
          throw Exception('engine unavailable');
        }, isCurrent: () => true),
        initial,
      );
      expect(calls, 2);

      var current = true;
      calls = 0;
      expect(
        await translateWithValueChecks(source, (_) async {
          calls++;
          current = false;
          return initial;
        }, isCurrent: () => current),
        initial,
      );
      expect(calls, 1);
    },
  );
}
