import 'package:flutter/material.dart';

import '../features/analysis/band_snr.dart';

/// EQ-curve mockup: suggested relative gain per deficit band,
/// derived by inverting the profile around its median — a visual guide for
/// the audiologist conversation, explicitly not a prescription and not
/// device control.
class EqCurveMockup extends StatelessWidget {
  final List<double> avgFreqSummaryDb;

  /// Optional simulated per-band gain offsets (HA simulation overlay).
  final List<double>? simulatedGainDb;

  const EqCurveMockup({
    super.key,
    required this.avgFreqSummaryDb,
    this.simulatedGainDb,
  });

  /// Suggested relative gain per band: median minus band value, clamped.
  static List<double> suggestedGainDb(List<double> avg) {
    final sorted = List<double>.from(avg)..sort();
    final median = sorted[4];
    return [for (final v in avg) (median - v).clamp(-12.0, 12.0)];
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          height: 140,
          child: CustomPaint(
            size: const Size.fromHeight(140),
            painter: _EqPainter(
              gains: suggestedGainDb(avgFreqSummaryDb),
              overlay: simulatedGainDb,
              lineColor: scheme.primary,
              overlayColor: scheme.tertiary,
              gridColor: scheme.outlineVariant,
            ),
          ),
        ),
        const SizedBox(height: 4),
        Text(
          '${deficitBandEdgesHz.first.round()} Hz – '
          '${deficitBandEdgesHz.last.round()} Hz · EQ curve (mockup), '
          'guidance for the fitting conversation, not a prescription',
          style: Theme.of(context).textTheme.bodySmall,
        ),
      ],
    );
  }
}

class _EqPainter extends CustomPainter {
  final List<double> gains;
  final List<double>? overlay;
  final Color lineColor;
  final Color overlayColor;
  final Color gridColor;
  _EqPainter({
    required this.gains,
    required this.overlay,
    required this.lineColor,
    required this.overlayColor,
    required this.gridColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final grid = Paint()
      ..color = gridColor
      ..strokeWidth = 1;
    // Zero line + ±12 dB frame.
    canvas.drawLine(Offset(0, size.height / 2),
        Offset(size.width, size.height / 2), grid);
    canvas.drawRect(
        Rect.fromLTWH(0, 0, size.width, size.height),
        grid..style = PaintingStyle.stroke);

    void polyline(List<double> values, Color color, double width) {
      final paint = Paint()
        ..color = color
        ..strokeWidth = width
        ..style = PaintingStyle.stroke
        ..strokeJoin = StrokeJoin.round;
      final path = Path();
      for (var b = 0; b < values.length; b++) {
        final x = size.width * (b + 0.5) / values.length;
        final y = size.height / 2 - (values[b] / 12.0) * (size.height / 2);
        if (b == 0) {
          path.moveTo(x, y);
        } else {
          path.lineTo(x, y);
        }
        canvas.drawCircle(Offset(x, y), 3, Paint()..color = color);
      }
      canvas.drawPath(path, paint);
    }

    polyline(gains, lineColor, 2);
    final ov = overlay;
    if (ov != null) polyline(ov, overlayColor, 1.5);
  }

  @override
  bool shouldRepaint(_EqPainter old) =>
      old.gains != gains || old.overlay != overlay;
}
