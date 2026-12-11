import 'package:flutter/material.dart';

/// Enables the floating style for a dialog's content.
class FloatingDialogPresentation extends InheritedWidget {
  const FloatingDialogPresentation({super.key, required super.child});

  static bool enabled(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<FloatingDialogPresentation>() !=
      null;

  @override
  bool updateShouldNotify(FloatingDialogPresentation oldWidget) => false;
}

class FloatingDialogFrame extends StatefulWidget {
  const FloatingDialogFrame({
    super.key,
    required this.title,
    required this.child,
    this.constraints,
    this.sizeToContent = false,
    this.subtitle,
    this.leading,
    this.action,
    this.closeTooltip = '关闭',
    this.canClose = true,
  });

  final Widget title;
  final Widget child;
  final BoxConstraints? constraints;
  final bool sizeToContent;
  final String? subtitle;
  final Widget? leading;
  final Widget? action;
  final String closeTooltip;
  final bool canClose;

  @override
  State<FloatingDialogFrame> createState() => _FloatingDialogFrameState();
}

class _FloatingDialogFrameState extends State<FloatingDialogFrame> {
  static const _inset = EdgeInsets.all(16);
  final _panel = GlobalKey();
  Alignment _alignment = Alignment.center;

  double _moveAxis(double alignment, double delta, double travel) => travel > 0
      ? (alignment + 2 * delta / travel).clamp(-1.0, 1.0)
      : alignment;

  void _move(Offset delta, Size available) {
    final panel = _panel.currentContext?.findRenderObject();
    if (panel is! RenderBox || !panel.hasSize) return;
    final alignment = Alignment(
      _moveAxis(_alignment.x, delta.dx, available.width - panel.size.width),
      _moveAxis(_alignment.y, delta.dy, available.height - panel.size.height),
    );
    if (alignment != _alignment) setState(() => _alignment = alignment);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final padding = _inset + MediaQuery.viewInsetsOf(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final panel = Column(
          key: _panel,
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            DecoratedBox(
              decoration: BoxDecoration(
                color: colors.surfaceContainerLow,
                border: Border(
                  bottom: BorderSide(color: colors.outlineVariant),
                ),
              ),
              child: Padding(
                padding: const EdgeInsets.only(right: 6),
                child: Row(
                  children: [
                    Expanded(
                      child: MouseRegion(
                        cursor: SystemMouseCursors.move,
                        child: GestureDetector(
                          behavior: HitTestBehavior.opaque,
                          onPanUpdate: (details) => _move(
                            details.delta,
                            padding.deflateSize(constraints.biggest),
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 10,
                            ),
                            child: Row(
                              children: [
                                if (widget.leading case final leading?) ...[
                                  leading,
                                  const SizedBox(width: 10),
                                ],
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      DefaultTextStyle(
                                        style: theme.textTheme.titleMedium!,
                                        child: Semantics(
                                          header: true,
                                          child: widget.title,
                                        ),
                                      ),
                                      if (widget.subtitle case final subtitle?)
                                        Text(
                                          subtitle,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: theme.textTheme.bodySmall
                                              ?.copyWith(
                                                color: colors.onSurfaceVariant,
                                              ),
                                        ),
                                    ],
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                    if (widget.action case final action?) action,
                    IconButton(
                      tooltip: widget.closeTooltip,
                      onPressed: widget.canClose
                          ? () => Navigator.of(context).maybePop()
                          : null,
                      icon: const Icon(Icons.close, size: 19),
                    ),
                  ],
                ),
              ),
            ),
            Flexible(child: widget.child),
          ],
        );
        return Dialog(
          alignment: _alignment,
          insetPadding: _inset,
          constraints: widget.constraints,
          elevation: 22,
          shadowColor: colors.shadow.withValues(alpha: 0.55),
          backgroundColor: colors.surface,
          surfaceTintColor: Colors.transparent,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(color: colors.outlineVariant),
          ),
          clipBehavior: Clip.antiAlias,
          child: widget.sizeToContent ? IntrinsicWidth(child: panel) : panel,
        );
      },
    );
  }
}

/// Uses a standard AlertDialog unless its route opts into the floating style.
class WindowAlertDialog extends StatelessWidget {
  const WindowAlertDialog({
    super.key,
    required this.title,
    this.icon,
    this.content,
    this.actions = const [],
    this.constraints,
    this.scrollable = false,
    this.titlePadding,
    this.contentPadding,
    this.actionsPadding,
    this.actionsAlignment = MainAxisAlignment.end,
    this.shape,
    this.closeTooltip = '关闭',
    this.canClose = true,
    this.legacyCloseButton,
  });

  final Widget title;
  final Widget? icon;
  final Widget? content;
  final List<Widget> actions;
  final BoxConstraints? constraints;
  final bool scrollable;
  final EdgeInsetsGeometry? titlePadding;
  final EdgeInsetsGeometry? contentPadding;
  final EdgeInsetsGeometry? actionsPadding;
  final MainAxisAlignment actionsAlignment;
  final ShapeBorder? shape;
  final String closeTooltip;
  final bool canClose;
  final Widget? legacyCloseButton;

  @override
  Widget build(BuildContext context) {
    if (!FloatingDialogPresentation.enabled(context)) {
      return AlertDialog(
        icon: icon,
        title: legacyCloseButton == null
            ? title
            : Row(
                children: [
                  Expanded(child: title),
                  legacyCloseButton!,
                ],
              ),
        content: content,
        actions: actions.isEmpty ? null : actions,
        constraints: constraints,
        scrollable: scrollable,
        titlePadding: titlePadding,
        contentPadding: contentPadding,
        actionsPadding: actionsPadding,
        actionsAlignment: actionsAlignment,
        shape: shape,
      );
    }

    final body = content == null
        ? null
        : Padding(
            padding:
                contentPadding ?? const EdgeInsets.fromLTRB(24, 16, 24, 20),
            child: DefaultTextStyle(
              style: Theme.of(context).textTheme.bodyMedium!,
              child: content!,
            ),
          );
    return FloatingDialogFrame(
      title: title,
      leading: icon,
      constraints: constraints,
      sizeToContent: true,
      closeTooltip: closeTooltip,
      canClose: canClose,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (body != null)
            Flexible(
              child: scrollable ? SingleChildScrollView(child: body) : body,
            ),
          if (actions.isNotEmpty)
            Padding(
              padding:
                  actionsPadding ?? const EdgeInsets.fromLTRB(24, 0, 24, 20),
              child: OverflowBar(
                alignment: actionsAlignment,
                spacing: 8,
                overflowAlignment: OverflowBarAlignment.end,
                children: actions,
              ),
            ),
        ],
      ),
    );
  }
}
