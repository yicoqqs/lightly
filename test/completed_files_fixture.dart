import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// Only the temporary directory is touched. Never invoke the system shell.
void useFixtureRecycleBin(Directory root) {
  if (!Platform.isWindows) return;
  const channel = MethodChannel('clear_download/completed_files');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  var next = 0;
  messenger.setMockMethodCallHandler(channel, (call) async {
    final args = call.arguments as List;
    final file = File(args.first as String);
    expect(file.absolute.path, startsWith(root.absolute.path));
    if (!file.existsSync()) return null;
    final stamp = fixtureStamp(file);
    if (call.method == 'identity') return stamp;
    expect(call.method, 'recycle');
    if (stamp != args.last) return false;
    file.renameSync('${root.path}/.recycled-${next++}');
    return true;
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
}

String fixtureStamp(File file) {
  final stat = file.statSync();
  return 'stat-${stat.size}-${stat.modified.microsecondsSinceEpoch}-${stat.changed.microsecondsSinceEpoch}';
}
