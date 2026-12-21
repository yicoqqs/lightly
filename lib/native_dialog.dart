import 'dart:async';
import 'dart:io';
import 'dart:ui' show FlutterView;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'floating_dialog.dart';

export 'floating_dialog.dart'
    show FloatingDialogFrame, FloatingDialogPresentation, WindowAlertDialog;

const _channel = MethodChannel('clear_download/dialog_window');

/// Lets shared prompts (e.g. a changed playback file) use the owning web
/// tab's presentation policy even when launched outside its first dialog.
class WebTabDialogScope extends InheritedWidget {
  const WebTabDialogScope({
    required this.tabId,
    required this.show,
    required super.child,
    super.key,
  });

  final int tabId;
  final Future<T?> Function<T>({
    required int tabId,
    required bool barrierDismissible,
    required WidgetBuilder builder,
  })
  show;

  @override
  bool updateShouldNotify(WebTabDialogScope oldWidget) =>
      tabId != oldWidget.tabId || show != oldWidget.show;
}

Future<T?> showAppDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool useRootNavigator = false,
  bool barrierDismissible = true,
  bool useNativeWindow = false,
}) async {
  if (!context.mounted) return null;
  if (useNativeWindow) {
    final native = await openWindowsDialog<T>(
      context: context,
      builder: builder,
      barrierDismissible: barrierDismissible,
    );
    if (native != null) return native.result;
  } else if (!useRootNavigator &&
      context.getInheritedWidgetOfExactType<FloatingDialogPresentation>() ==
          null) {
    final tab = context.getInheritedWidgetOfExactType<WebTabDialogScope>();
    if (tab != null) {
      return tab.show<T>(
        tabId: tab.tabId,
        builder: builder,
        barrierDismissible: barrierDismissible,
      );
    }
  }
  if (!context.mounted) return null;
  final floating =
      !useNativeWindow &&
      (Platform.isWindows || Platform.isLinux || Platform.isMacOS);
  return showDialog<T>(
    context: context,
    builder: floating
        ? (_) => FloatingDialogPresentation(child: Builder(builder: builder))
        : builder,
    useRootNavigator: useRootNavigator,
    barrierDismissible: barrierDismissible,
    barrierColor: floating ? const Color(0x38251C22) : null,
  );
}

Future<WindowsDialogResult<T>?> openWindowsDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  required bool barrierDismissible,
  int? tabId,
}) async {
  if (!Platform.isWindows) return null;
  final host = context.findAncestorStateOfType<_WindowsDialogHostState>();
  if (host == null) return null;
  return host.open<T>(context, builder, barrierDismissible, tabId: tabId);
}

class WindowsDialogResult<T> {
  const WindowsDialogResult(this.result, this.navigator);

  final Future<T?> result;
  final GlobalKey<NavigatorState> navigator;
}

class WindowsDialogHost extends StatefulWidget {
  const WindowsDialogHost({super.key, required this.child});

  final Widget child;

  @override
  State<WindowsDialogHost> createState() => _WindowsDialogHostState();
}

class _WindowsDialogHostState extends State<WindowsDialogHost> {
  final _dialogs = <int, _WindowDialog<Object?>>{};

  @override
  void initState() {
    super.initState();
    _channel.setMethodCallHandler((call) async {
      final dialog = _dialogs[call.arguments];
      if (dialog == null) return;
      if (call.method == 'closeRequested') {
        final navigator = dialog.navigator.currentState;
        if (navigator != null && navigator.canPop()) {
          await navigator.maybePop();
        } else {
          await _finish(dialog, null);
        }
      } else if (call.method == 'closed') {
        // The tab can be destroyed while a nested prompt is still waiting.
        dialog.navigator.currentState?.popUntil((route) => route.isFirst);
        await _finish(dialog, null, closeWindow: false);
      }
    });
  }

  Future<WindowsDialogResult<T>?> open<T>(
    BuildContext source,
    WidgetBuilder builder,
    bool barrierDismissible, {
    int? tabId,
  }) async {
    final themes = InheritedTheme.capture(from: source, to: context);
    final direction = Directionality.of(source);
    final int? id;
    try {
      id = await _channel.invokeMethod<int>('create', {
        'owner': View.of(source).viewId,
        'engine': WidgetsBinding.instance.platformDispatcher.engineId,
        if (tabId != null) ...{
          'tab': tabId,
          'dismissOnPageInput': barrierDismissible,
        },
      });
    } on PlatformException {
      return null;
    } on MissingPluginException {
      return null;
    }
    if (id == null) return null;
    FlutterView? findView() => WidgetsBinding.instance.platformDispatcher.views
        .where((view) => view.viewId == id)
        .firstOrNull;
    var view = findView();
    if (view == null) {
      // The platform reply can arrive just before the view metrics.
      await WidgetsBinding.instance.endOfFrame.timeout(
        const Duration(milliseconds: 500),
        onTimeout: () {},
      );
      view = findView();
    }
    if (!mounted || !source.mounted || view == null) {
      await _channel.invokeMethod<void>('close', id);
      return null;
    }
    final dialog = _WindowDialog<T>(
      view: view,
      themes: themes,
      direction: direction,
      builder: builder,
      barrierDismissible: barrierDismissible,
    );
    setState(() => _dialogs[dialog.view.viewId] = dialog);
    final visible = await dialog.visible.future.timeout(
      const Duration(seconds: 2),
      onTimeout: () => false,
    );
    if (!visible) {
      await _finish(dialog, null);
      return null;
    }
    return WindowsDialogResult(dialog.completion.future, dialog.navigator);
  }

  Future<void> _finish<T>(
    _WindowDialog<T> dialog,
    T? result, {
    bool closeWindow = true,
  }) async {
    final id = dialog.view.viewId;
    if (_dialogs.remove(id) == null) return;
    if (mounted) setState(() {});
    try {
      if (closeWindow) {
        await WidgetsBinding.instance.endOfFrame;
        await _channel.invokeMethod<void>('close', id);
      }
    } finally {
      if (!dialog.visible.isCompleted) dialog.visible.complete(false);
      if (!dialog.completion.isCompleted) dialog.completion.complete(result);
    }
  }

  @override
  void dispose() {
    _channel.setMethodCallHandler(null);
    for (final dialog in _dialogs.values) {
      if (!dialog.visible.isCompleted) dialog.visible.complete(false);
      if (!dialog.completion.isCompleted) dialog.completion.complete(null);
      unawaited(_channel.invokeMethod<void>('close', dialog.view.viewId));
    }
    _dialogs.clear();
    super.dispose();
  }

  Widget _view<T>(_WindowDialog<T> dialog) => View(
    key: ValueKey(dialog.view.viewId),
    view: dialog.view,
    child: DefaultTextEditingShortcuts(
      child: Directionality(
        textDirection: dialog.direction,
        child: dialog.themes.wrap(
          _DialogContent<T>(
            dialog: dialog,
            onClosed: (result) => _finish(dialog, result),
          ),
        ),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) => ViewAnchor(
    view: ViewCollection(
      views: [for (final dialog in _dialogs.values) _view(dialog)],
    ),
    child: widget.child,
  );
}

class _WindowDialog<T> {
  _WindowDialog({
    required this.view,
    required this.themes,
    required this.direction,
    required this.builder,
    required this.barrierDismissible,
  });

  final FlutterView view;
  final CapturedThemes themes;
  final TextDirection direction;
  final WidgetBuilder builder;
  final bool barrierDismissible;
  final navigator = GlobalKey<NavigatorState>();
  final visible = Completer<bool>();
  final completion = Completer<T?>();
}

class _DialogContent<T> extends StatefulWidget {
  const _DialogContent({required this.dialog, required this.onClosed});

  final _WindowDialog<T> dialog;
  final Future<void> Function(T?) onClosed;

  @override
  State<_DialogContent<T>> createState() => _DialogContentState<T>();
}

typedef _WindowRect = (int, int, int, int, int);

class _DialogContentState<T> extends State<_DialogContent<T>> {
  List<_WindowRect> _lastBounds = const [];
  int? _lastShadow;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_show()));
    WidgetsBinding.instance.addPostFrameCallback(_trackBounds);
  }

  Future<void> _show() async {
    if (!mounted) return;
    final dialog = widget.dialog;
    final navigator = dialog.navigator.currentState!;
    final result = await navigator.push<T>(
      DialogRoute<T>(
        context: navigator.context,
        barrierColor: Colors.transparent,
        barrierDismissible: dialog.barrierDismissible,
        animationStyle: AnimationStyle.noAnimation,
        builder: (_) =>
            FloatingDialogPresentation(child: Builder(builder: dialog.builder)),
      ),
    );
    if (mounted) await widget.onClosed(result);
  }

  void _trackBounds(Duration _) {
    if (!mounted) return;
    _reportBounds();
    // Register for the next rendered frame without requesting one. The
    // dialog and its menus can resize independently of the Flutter view.
    WidgetsBinding.instance.addPostFrameCallback(_trackBounds);
  }

  void _reportBounds() {
    final view = widget.dialog.view;
    final scale = view.devicePixelRatio;
    final bounds = <_WindowRect>[];
    int? shadow;

    // Clip the host window to the dialog and any menus opened in its Navigator.
    // The full viewport gives menus room to open beyond the dialog's edges.
    void visit(Element element) {
      final material = element.widget;
      if (material is Material &&
          (material.type == MaterialType.card ||
              material.type == MaterialType.transparency)) {
        final box = element.findRenderObject();
        if (box is RenderBox && box.hasSize && !box.size.isEmpty) {
          final rect = MatrixUtils.transformRect(
            box.getTransformTo(null),
            Offset.zero & box.size,
          );
          if (rect.isFinite && !rect.isEmpty) {
            final shape = material.shape;
            final radius = shape is RoundedRectangleBorder
                ? shape.borderRadius.resolve(widget.dialog.direction).topLeft.x
                : 0.0;
            if (element.findAncestorWidgetOfExactType<FloatingDialogFrame>() !=
                null) {
              shadow = bounds.length;
            }
            bounds.add((
              (rect.left * scale).floor(),
              (rect.top * scale).floor(),
              (rect.right * scale).ceil(),
              (rect.bottom * scale).ceil(),
              (radius * scale).round(),
            ));
          }
          return;
        }
      }
      element.visitChildElements(visit);
    }

    widget.dialog.navigator.currentContext?.visitChildElements(visit);
    if (bounds.isEmpty ||
        (listEquals(_lastBounds, bounds) && _lastShadow == shadow)) {
      return;
    }
    _lastBounds = bounds;
    _lastShadow = shadow;
    unawaited(_showBounds(bounds, shadow));
  }

  Future<void> _showBounds(List<_WindowRect> bounds, int? shadow) async {
    final visible = widget.dialog.visible;
    var shown = false;
    try {
      shown =
          await _channel.invokeMethod<bool>('layout', {
            'id': widget.dialog.view.viewId,
            if (shadow != null) 'shadow': shadow,
            'bounds': [
              for (final (left, top, right, bottom, radius) in bounds)
                [left, top, right, bottom, radius],
            ],
          }) ??
          false;
    } on PlatformException {
      // A failed native presentation can fall back to the in-app route.
    }
    if (!visible.isCompleted) visible.complete(shown);
  }

  @override
  Widget build(BuildContext context) => HeroControllerScope.none(
    child: CallbackShortcuts(
      bindings: {
        if (widget.dialog.barrierDismissible)
          const SingleActivator(LogicalKeyboardKey.escape): () =>
              unawaited(widget.dialog.navigator.currentState?.maybePop()),
      },
      child: Navigator(
        key: widget.dialog.navigator,
        onGenerateRoute: (_) => PageRouteBuilder<void>(
          pageBuilder: (_, _, _) => const SizedBox.expand(),
        ),
      ),
    ),
  );
}
