import 'dart:ui' show FlutterView, PlatformDispatcher, Scene, SemanticsUpdate;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class DialogTestBinding extends AutomatedTestWidgetsFlutterBinding {
  late final _dispatcher = DialogTestDispatcher(super.platformDispatcher);

  @override
  DialogTestDispatcher get platformDispatcher => _dispatcher;
}

class DialogTestDispatcher extends TestPlatformDispatcher {
  DialogTestDispatcher(PlatformDispatcher platformDispatcher)
    : super(platformDispatcher: platformDispatcher);

  TestFlutterView? dialogView;

  @override
  Iterable<TestFlutterView> get views => [...super.views, ?dialogView];

  @override
  FlutterView? view({required int id}) =>
      dialogView?.viewId == id ? dialogView : super.view(id: id);

  TestFlutterView addDialogView(WidgetTester tester) {
    final view = DialogTestView(tester);
    dialogView = view;
    addTearDown(() => dialogView = null);
    return view;
  }
}

class DialogTestView extends TestFlutterView {
  DialogTestView(WidgetTester tester)
    : super(
        view: tester.view,
        platformDispatcher: tester.platformDispatcher,
        display: tester.view.display,
      );

  @override
  int get viewId => 42;

  @override
  void render(Scene scene, {Size? size}) {}

  @override
  void updateSemantics(SemanticsUpdate update) => update.dispose();
}

// Omitting the second view simulates a native host that can't create a window.
void mockDialogWindow(
  WidgetTester tester,
  List<MethodCall> calls, {
  TestFlutterView? view,
}) {
  const channel = MethodChannel('clear_download/dialog_window');
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    calls.add(call);
    return switch (call.method) {
      'create' => view?.viewId,
      'layout' => view != null,
      _ => null,
    };
  });
  addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
}

void expectPageNotParked(Iterable<MethodCall> calls) {
  expect(
    calls.where(
      (call) =>
          call.method == 'captureBookmarkBackground' ||
          call.method == 'parkCurrentSitePanel' ||
          (call.method == 'select' && (call.arguments as Map)['id'] == -2),
    ),
    isEmpty,
  );
}
