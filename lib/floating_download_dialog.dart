import 'package:flutter/material.dart';

import 'floating_dialog.dart';

class FloatingDownloadDialog extends StatelessWidget {
  const FloatingDownloadDialog({
    super.key,
    required this.title,
    required this.width,
    required this.child,
    this.subtitle,
    this.leading,
    this.action,
    this.closeTooltip = '关闭',
  });

  final String title;
  final double width;
  final Widget child;
  final String? subtitle;
  final Widget? leading;
  final Widget? action;
  final String closeTooltip;

  @override
  Widget build(BuildContext context) => FloatingDialogFrame(
    title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
    constraints: BoxConstraints.tightFor(width: width),
    subtitle: subtitle,
    leading: leading,
    action: action,
    closeTooltip: closeTooltip,
    child: child,
  );
}
