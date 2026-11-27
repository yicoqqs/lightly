import 'package:flutter/material.dart';

class CloudSessionRow extends StatelessWidget {
  const CloudSessionRow({
    super.key,
    required this.icon,
    required this.title,
    required this.status,
    this.detail,
    this.message,
    this.busy = false,
    this.error = false,
    this.ready = false,
    this.actions = const [],
  });

  final IconData icon;
  final String title;
  final String status;
  final String? detail;
  final String? message;
  final bool busy;
  final bool error;
  final bool ready;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final statusBackground = error
        ? colors.errorContainer
        : ready
        ? colors.tertiaryContainer
        : colors.surfaceContainerHigh;
    final statusColor = error
        ? colors.onErrorContainer
        : ready
        ? colors.onTertiaryContainer
        : colors.onSurfaceVariant;
    final info = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 10,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(title, style: theme.textTheme.titleMedium),
            DecoratedBox(
              decoration: BoxDecoration(
                color: statusBackground,
                borderRadius: BorderRadius.circular(20),
              ),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                child: Text(
                  status,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: statusColor,
                  ),
                ),
              ),
            ),
          ],
        ),
        if (detail case final text?) ...[
          const SizedBox(height: 5),
          Text(
            text,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
        ],
        if (message case final text?) ...[
          const SizedBox(height: 5),
          Text(
            text,
            style: theme.textTheme.bodySmall?.copyWith(color: colors.error),
          ),
        ],
      ],
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox.square(
            dimension: 42,
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: colors.primaryContainer,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, color: colors.onPrimaryContainer, size: 22),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final wide =
                    constraints.maxWidth >= 580 &&
                    MediaQuery.textScalerOf(context).scale(14) <= 18;
                final buttons = Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  alignment: wide ? WrapAlignment.end : WrapAlignment.start,
                  children: actions,
                );
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (wide && actions.isNotEmpty)
                      Row(
                        children: [
                          Expanded(child: info),
                          const SizedBox(width: 16),
                          ConstrainedBox(
                            constraints: BoxConstraints(
                              maxWidth: constraints.maxWidth * .48,
                            ),
                            child: buttons,
                          ),
                        ],
                      )
                    else ...[
                      info,
                      if (actions.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        buttons,
                      ],
                    ],
                    if (busy) ...[
                      const SizedBox(height: 8),
                      const LinearProgressIndicator(minHeight: 2),
                    ],
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
