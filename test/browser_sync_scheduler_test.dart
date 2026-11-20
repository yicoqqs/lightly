import 'dart:async';

import 'package:clear_download/browser_sync_scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'A changed local snapshot retries shortly without network backoff',
    (tester) async {
      var calls = 0;
      final scheduler = BrowserSyncScheduler(
        now: tester.binding.clock.now,
        onChanged: () {},
        run: (_) async {
          calls++;
          return SyncAttempt.deferred;
        },
      );
      addTearDown(scheduler.stop);
      scheduler.start();
      await tester.pump(Duration.zero);
      expect(calls, 1);
      expect(scheduler.backingOff, isFalse);
      await tester.pump(const Duration(seconds: 4));
      expect(calls, 1);
      await tester.pump(const Duration(seconds: 1));
      expect(calls, 2);
      scheduler.stop();
    },
  );

  testWidgets(
    'Startup runs once; local edits debounce; remote polling waits five minutes',
    (tester) async {
      final calls = <bool>[];
      final scheduler = BrowserSyncScheduler(
        now: tester.binding.clock.now,
        onChanged: () {},
        run: (localOnly) async {
          calls.add(localOnly);
          return SyncAttempt.success;
        },
      );
      addTearDown(scheduler.stop);
      scheduler.start();
      await tester.pump(Duration.zero);
      expect(calls, [false]);
      scheduler.localChanged();
      await tester.pump(const Duration(seconds: 3));
      scheduler.localChanged();
      await tester.pump(const Duration(seconds: 4));
      expect(calls, [false]);
      await tester.pump(const Duration(seconds: 1));
      expect(calls, [false, true]);
      await tester.pump(const Duration(minutes: 4, seconds: 59));
      expect(calls, hasLength(2));
      await tester.pump(const Duration(seconds: 1));
      expect(calls, [false, true, false]);
      scheduler.stop();
    },
  );

  testWidgets('Unchanged local checks preserve the existing remote deadline', (
    tester,
  ) async {
    final calls = <bool>[];
    final scheduler = BrowserSyncScheduler(
      now: tester.binding.clock.now,
      onChanged: () {},
      run: (localOnly) async {
        calls.add(localOnly);
        return localOnly ? SyncAttempt.unchanged : SyncAttempt.success;
      },
    );
    addTearDown(scheduler.stop);
    scheduler.start();
    await tester.pump(Duration.zero);
    final deadline = scheduler.nextAttempt;
    await tester.pump(const Duration(minutes: 1));
    scheduler.localChanged();
    await tester.pump(const Duration(seconds: 5));
    expect(scheduler.nextAttempt, deadline);
    await tester.pump(const Duration(minutes: 3, seconds: 55));
    expect(calls, [false, true, false]);
    scheduler.stop();
  });

  testWidgets(
    'Failures back off and local edits cannot bypass the retry delay',
    (tester) async {
      var calls = 0;
      final scheduler = BrowserSyncScheduler(
        now: tester.binding.clock.now,
        onChanged: () {},
        run: (_) async {
          calls++;
          return SyncAttempt.retry;
        },
      );
      addTearDown(scheduler.stop);
      scheduler.start();
      await tester.pump(Duration.zero);
      for (final minutes in [1, 2, 4, 8, 16, 30, 30]) {
        final previous = calls;
        scheduler.localChanged();
        await tester.pump(
          Duration(minutes: minutes) - const Duration(seconds: 1),
        );
        expect(calls, previous);
        await tester.pump(const Duration(seconds: 1));
        expect(calls, previous + 1);
      }
      scheduler.stop();
    },
  );

  testWidgets(
    'Server retry delay is respected; manual success resets backoff',
    (tester) async {
      var calls = 0;
      final scheduler = BrowserSyncScheduler(
        now: tester.binding.clock.now,
        onChanged: () {},
        run: (_) async {
          calls++;
          return SyncAttempt.retry;
        },
      );
      addTearDown(scheduler.stop);
      scheduler.retryAfter = const Duration(minutes: 10);
      scheduler.start();
      await tester.pump(Duration.zero);
      await tester.pump(const Duration(minutes: 9));
      expect(calls, 1);
      scheduler.stop();
      scheduler.resumeAfterManual(SyncAttempt.success);
      expect(scheduler.backingOff, isFalse);
      await tester.pump(const Duration(minutes: 5));
      expect(calls, 2);
      scheduler.stop();
    },
  );

  testWidgets('Conflicts and invalid configuration pause automatic requests', (
    tester,
  ) async {
    var calls = 0;
    final scheduler = BrowserSyncScheduler(
      now: tester.binding.clock.now,
      onChanged: () {},
      run: (_) async {
        calls++;
        return SyncAttempt.blocked;
      },
    );
    addTearDown(scheduler.stop);
    scheduler.start();
    await tester.pump(Duration.zero);
    scheduler.localChanged();
    await tester.pump(const Duration(hours: 1));
    expect(calls, 1);
    expect(scheduler.nextAttempt, isNull);
    scheduler.stop();
    scheduler.resumeAfterManual(SyncAttempt.success);
    expect(scheduler.nextAttempt, isNotNull);
    scheduler.stop();
    await tester.pump(const Duration(hours: 1));
    expect(calls, 1);
  });

  testWidgets(
    'Edits during an in-flight sync are queued, and disabling prevents rescheduling',
    (tester) async {
      var pending = Completer<SyncAttempt>();
      var calls = 0;
      final scheduler = BrowserSyncScheduler(
        now: tester.binding.clock.now,
        onChanged: () {},
        run: (_) {
          calls++;
          return pending.future;
        },
      );
      addTearDown(scheduler.stop);
      scheduler.start();
      await tester.pump(Duration.zero);
      scheduler.localChanged();
      pending.complete(SyncAttempt.success);
      await tester.pump(Duration.zero);
      pending = Completer<SyncAttempt>();
      await tester.pump(const Duration(seconds: 5));
      expect(calls, 2);
      scheduler.stop();
      pending.complete(SyncAttempt.success);
      await tester.pump(Duration.zero);
      await tester.pump(const Duration(hours: 1));
      expect(calls, 2);
      expect(scheduler.nextAttempt, isNull);
    },
  );
}
