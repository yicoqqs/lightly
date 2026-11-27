import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'quick_transfer_protocol.dart';

class QuickTransferRadar extends StatefulWidget {
  const QuickTransferRadar({
    super.key,
    required this.offers,
    required this.scanning,
    required this.onSelected,
  });

  final List<QuickTransferOffer> offers;
  final bool scanning;
  final ValueChanged<QuickTransferOffer> onSelected;

  @override
  State<QuickTransferRadar> createState() => _QuickTransferRadarState();
}

class _QuickTransferRadarState extends State<QuickTransferRadar>
    with SingleTickerProviderStateMixin {
  late final _animation = AnimationController(
    vsync: this,
    duration: const Duration(seconds: 9),
    value: 0.55,
  );
  double? _heldTurn;

  bool get _moving =>
      widget.scanning && !MediaQuery.disableAnimationsOf(context);

  void _updateMotion() {
    if (_moving) {
      if (!_animation.isAnimating) _animation.repeat();
    } else {
      _animation.stop();
      _heldTurn = null;
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _updateMotion();
  }

  @override
  void didUpdateWidget(covariant QuickTransferRadar oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.scanning != oldWidget.scanning) _updateMotion();
  }

  @override
  void dispose() {
    _animation.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final moving = _moving;
    final devices = widget.offers.take(4).toList(growable: false);
    return Column(
      children: [
        Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 210),
            child: AspectRatio(
              aspectRatio: 1,
              child: MouseRegion(
                // Keep the targets steady when the user moves in to click.
                onEnter: (_) {
                  if (moving) setState(() => _heldTurn = _animation.value);
                },
                onExit: (_) {
                  if (_heldTurn != null) setState(() => _heldTurn = null);
                },
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    Positioned.fill(
                      child: RepaintBoundary(
                        child: CustomPaint(
                          painter: _RadarGrid(
                            colors: colors,
                            scan: moving ? _animation : null,
                          ),
                        ),
                      ),
                    ),
                    ExcludeSemantics(
                      child: CircleAvatar(
                        backgroundColor: colors.primaryContainer,
                        foregroundColor: colors.onPrimaryContainer,
                        child: const Icon(Icons.wifi_tethering_rounded),
                      ),
                    ),
                    if (devices.isNotEmpty)
                      Positioned.fill(child: _deviceLayer(devices, moving)),
                  ],
                ),
              ),
            ),
          ),
        ),
        if (widget.offers.length > devices.length)
          Wrap(
            alignment: WrapAlignment.center,
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final offer in widget.offers.skip(devices.length))
                Tooltip(
                  message: _deviceTooltip(offer),
                  child: ActionChip(
                    label: Text(offer.name, overflow: TextOverflow.ellipsis),
                    side: BorderSide(color: _connectionColor(offer, colors)),
                    onPressed: () => widget.onSelected(offer),
                  ),
                ),
            ],
          ),
      ],
    );
  }

  Widget _deviceLayer(List<QuickTransferOffer> devices, bool moving) =>
      LayoutBuilder(
        builder: (context, constraints) {
          final side = constraints.maxWidth;
          final width = math.min(82.0, side * 0.39);
          final height = math.min(
            side * 0.39,
            40 + MediaQuery.textScalerOf(context).scale(16),
          );
          final maxDistance = (side - math.max(width, height)) / 2;
          final center = Offset(side / 2, side / 2);
          return AnimatedBuilder(
            animation: _animation,
            builder: (context, _) {
              final turn = _heldTurn ?? _animation.value;
              return Stack(
                children: [
                  for (final (index, offer) in devices.indexed)
                    _deviceAt(
                      offer,
                      width: width,
                      height: height,
                      position:
                          center +
                          Offset.fromDirection(
                            -math.pi / 3 + 2 * math.pi * index / devices.length,
                            maxDistance *
                                (moving
                                    ? 0.79 +
                                          0.21 *
                                              math.cos(
                                                2 *
                                                    math.pi *
                                                    (turn + index * 0.19),
                                              )
                                    : 0.86),
                          ),
                    ),
                ],
              );
            },
          );
        },
      );

  Widget _deviceAt(
    QuickTransferOffer offer, {
    required double width,
    required double height,
    required Offset position,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Positioned(
      key: ValueKey(offer.id),
      width: width,
      height: height,
      left: position.dx - width / 2,
      top: position.dy - height / 2,
      child: Tooltip(
        message: _deviceTooltip(offer),
        child: TextButton(
          onPressed: () => widget.onSelected(offer),
          style: TextButton.styleFrom(padding: const EdgeInsets.all(2)),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              DecoratedBox(
                decoration: BoxDecoration(
                  color: colors.surface,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: _connectionColor(offer, colors),
                    width: 2,
                  ),
                ),
                child: SizedBox.square(
                  dimension: 30,
                  child: Icon(
                    Icons.devices_rounded,
                    color: colors.onSurface,
                    size: 17,
                  ),
                ),
              ),
              const SizedBox(height: 2),
              Flexible(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: colors.surface,
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Text(
                      offer.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelSmall,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Color _connectionColor(QuickTransferOffer offer, ColorScheme colors) {
    if (offer.requiresCode) return colors.error;
    return colors.brightness == Brightness.dark
        ? const Color(0xff77d49a)
        : const Color(0xff25834f);
  }

  String _deviceTooltip(QuickTransferOffer offer) {
    final status = offer.requiresCode ? '需要配对码' : '免配对码';
    return '${offer.name} · ${offer.address.address} · $status';
  }
}

class _RadarGrid extends CustomPainter {
  _RadarGrid({required this.colors, this.scan}) : super(repaint: scan);

  final ColorScheme colors;
  final Animation<double>? scan;

  @override
  void paint(Canvas canvas, Size size) {
    final center = size.center(Offset.zero);
    final radius = size.shortestSide / 2 - 1;
    final bounds = Rect.fromCircle(center: center, radius: radius);
    canvas.drawCircle(
      center,
      radius,
      Paint()..color = colors.primaryContainer.withValues(alpha: 0.22),
    );
    final outline = Paint()
      ..color = colors.outlineVariant
      ..style = PaintingStyle.stroke;
    for (var ring = 1; ring <= 4; ring++) {
      canvas.drawCircle(center, radius * ring / 4, outline);
    }
    outline.color = colors.outlineVariant.withValues(alpha: 0.45);
    canvas.drawLine(
      center - Offset(radius, 0),
      center + Offset(radius, 0),
      outline,
    );
    canvas.drawLine(
      center - Offset(0, radius),
      center + Offset(0, radius),
      outline,
    );

    final turn = scan?.value;
    if (turn == null) return;
    final sweep = (turn * 2) % 1;
    final angle = sweep * 2 * math.pi;
    canvas.drawCircle(
      center,
      radius,
      Paint()
        ..shader = SweepGradient(
          colors: [
            Colors.transparent,
            colors.primary.withValues(alpha: 0.30),
            Colors.transparent,
          ],
          stops: const [0, 0.20, 0.202],
          transform: GradientRotation(angle - 0.20 * 2 * math.pi),
        ).createShader(bounds),
    );
    outline.color = colors.primary.withValues(alpha: (1 - sweep) * 0.24);
    canvas.drawCircle(center, radius * sweep, outline);
  }

  @override
  bool shouldRepaint(_RadarGrid oldDelegate) =>
      colors != oldDelegate.colors || scan != oldDelegate.scan;
}
