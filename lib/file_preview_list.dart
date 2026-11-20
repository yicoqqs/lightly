import 'package:flutter/material.dart';

class FilePreviewList extends StatelessWidget {
  const FilePreviewList({
    super.key,
    required this.controller,
    required this.itemCount,
    required this.itemBuilder,
  });

  final ScrollController controller;
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ScrollConfiguration(
      behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
      child: Scrollbar(
        controller: controller,
        thumbVisibility: true,
        child: ListView.separated(
          controller: controller,
          primary: false,
          padding: const EdgeInsets.only(right: 8),
          itemCount: itemCount,
          itemBuilder: itemBuilder,
          separatorBuilder: (_, _) =>
              Divider(height: 1, indent: 54, color: colors.outlineVariant),
        ),
      ),
    );
  }
}
