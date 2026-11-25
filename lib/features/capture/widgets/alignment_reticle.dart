import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/quality/quality_models.dart';

/// Draws the centered square ROI matching [LumaExtractor]'s exact analyzed patch,
/// plus a gimbal-lock-free 2D spirit-level bubble and tap-to-focus ring.
///
/// Must be layered directly inside the same [AspectRatio] box as [CameraPreview]
/// so reticle geometry maps 1:1 to the camera stream ROI.
class AlignmentReticle extends StatelessWidget {
  const AlignmentReticle({
    super.key,
    required this.roiSideFraction,
    required this.tilt,
    required this.maxTiltDegrees,
    required this.evaluation,
    this.focusTapNormalized,
  });

  /// Fraction of the shorter preview edge covered by the square ROI (e.g. 0.5).
  final double roiSideFraction;
  final TiltSnapshot tilt;
  final double maxTiltDegrees;
  final QualityEvaluation? evaluation;
  final Offset? focusTapNormalized;

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: CustomPaint(
        painter: _AlignmentReticlePainter(
          roiSideFraction: roiSideFraction,
          tilt: tilt,
          maxTiltDegrees: maxTiltDegrees,
          evaluation: evaluation,
          focusTapNormalized: focusTapNormalized,
        ),
        size: Size.infinite,
      ),
    );
  }
}

class _AlignmentReticlePainter extends CustomPainter {
  _AlignmentReticlePainter({
    required this.roiSideFraction,
    required this.tilt,
    required this.maxTiltDegrees,
    required this.evaluation,
    required this.focusTapNormalized,
  });

  final double roiSideFraction;
  final TiltSnapshot tilt;
  final double maxTiltDegrees;
  final QualityEvaluation? evaluation;
  final Offset? focusTapNormalized;

  @override
  void paint(Canvas canvas, Size size) {
    final shortSide = math.min(size.width, size.height);
    final roiSide = shortSide * roiSideFraction.clamp(0.15, 1.0);
    final center = Offset(size.width / 2, size.height / 2);
    final roiRect = Rect.fromCenter(
      center: center,
      width: roiSide,
      height: roiSide,
    );

    // Subtle outside scrim so the analyzed ROI boundary stays clear.
    final outsidePath = Path()
      ..addRect(Offset.zero & size)
      ..addRRect(RRect.fromRectAndRadius(roiRect, const Radius.circular(10)))
      ..fillType = PathFillType.evenOdd;
    canvas.drawPath(
      outsidePath,
      Paint()..color = const Color(0x45000000),
    );

    final Color frameColor;
    if (evaluation?.canCapture == true) {
      frameColor = const Color(0xFF22C55E); // Ready green
    } else if (evaluation?.allRulesPassedRaw == true) {
      frameColor = const Color(0xFFF59E0B); // Stabilizing amber
    } else {
      frameColor = Colors.white.withValues(alpha: 0.85);
    }

    // Crisp corner brackets around the exact analyzed ROI square.
    final cornerLen = math.min(24.0, roiSide * 0.18);
    final bracketPaint = Paint()
      ..color = frameColor
      ..strokeWidth = 3.0
      ..style = PaintingStyle.stroke
      ..strokeCap = StrokeCap.round;

    _drawCorner(canvas, roiRect.topLeft, cornerLen, 1, 1, bracketPaint);
    _drawCorner(canvas, roiRect.topRight, cornerLen, -1, 1, bracketPaint);
    _drawCorner(canvas, roiRect.bottomLeft, cornerLen, 1, -1, bracketPaint);
    _drawCorner(canvas, roiRect.bottomRight, cornerLen, -1, -1, bracketPaint);

    // Thin inner ROI hairline.
    canvas.drawRect(
      roiRect,
      Paint()
        ..color = frameColor.withValues(alpha: 0.25)
        ..strokeWidth = 1.0
        ..style = PaintingStyle.stroke,
    );

    // 2D spirit-level bubble at center.
    _drawSpiritLevel(canvas, center);

    // Tap-to-focus indicator ring.
    if (focusTapNormalized != null) {
      final tapPos = Offset(
        focusTapNormalized!.dx * size.width,
        focusTapNormalized!.dy * size.height,
      );
      canvas.drawCircle(
        tapPos,
        24.0,
        Paint()
          ..color = const Color(0xFFFBBF24)
          ..strokeWidth = 2.0
          ..style = PaintingStyle.stroke,
      );
    }
  }

  void _drawCorner(
    Canvas canvas,
    Offset origin,
    double len,
    double dx,
    double dy,
    Paint paint,
  ) {
    canvas.drawLine(origin, origin + Offset(dx * len, 0), paint);
    canvas.drawLine(origin, origin + Offset(0, dy * len), paint);
  }

  void _drawSpiritLevel(Canvas canvas, Offset center) {
    const outerRadius = 26.0;
    const maxDisplayDeg = 25.0;
    final targetRadius =
        (maxTiltDegrees / maxDisplayDeg).clamp(0.15, 0.9) * outerRadius;

    // Outer reference ring + crosshair ticks.
    final guidePaint = Paint()
      ..color = Colors.white.withValues(alpha: 0.35)
      ..strokeWidth = 1.2
      ..style = PaintingStyle.stroke;
    canvas.drawCircle(center, outerRadius, guidePaint);

    final tiltOk = tilt.hasReading && tilt.tiltDegrees <= maxTiltDegrees;
    final targetPaint = Paint()
      ..color = tiltOk
          ? const Color(0xFF22C55E).withValues(alpha: 0.85)
          : Colors.white.withValues(alpha: 0.6)
      ..strokeWidth = 1.5
      ..style = PaintingStyle.stroke;
    canvas.drawCircle(center, targetRadius, targetPaint);

    if (!tilt.hasReading) return;

    // Map normalized (levelX, levelY) onto outerRadius with sin(25°) full scale.
    final sinMax = math.sin(maxDisplayDeg * math.pi / 180.0);
    var bx = (tilt.levelX / sinMax) * outerRadius;
    var by = (tilt.levelY / sinMax) * outerRadius;
    final dist = math.sqrt(bx * bx + by * by);
    if (dist > outerRadius) {
      bx = (bx / dist) * outerRadius;
      by = (by / dist) * outerRadius;
    }

    final bubbleCenter = center + Offset(bx, by);
    final bubbleColor =
        tiltOk ? const Color(0xFF22C55E) : const Color(0xFFF59E0B);

    canvas.drawCircle(
      bubbleCenter,
      6.0,
      Paint()..color = bubbleColor,
    );
    canvas.drawCircle(
      bubbleCenter,
      6.0,
      Paint()
        ..color = Colors.black.withValues(alpha: 0.5)
        ..strokeWidth = 1.0
        ..style = PaintingStyle.stroke,
    );
  }

  @override
  bool shouldRepaint(covariant _AlignmentReticlePainter oldDelegate) {
    return oldDelegate.roiSideFraction != roiSideFraction ||
        oldDelegate.maxTiltDegrees != maxTiltDegrees ||
        oldDelegate.tilt.tiltDegrees != tilt.tiltDegrees ||
        oldDelegate.tilt.levelX != tilt.levelX ||
        oldDelegate.tilt.levelY != tilt.levelY ||
        oldDelegate.tilt.hasReading != tilt.hasReading ||
        oldDelegate.evaluation?.canCapture != evaluation?.canCapture ||
        oldDelegate.evaluation?.allRulesPassedRaw !=
            evaluation?.allRulesPassedRaw ||
        oldDelegate.focusTapNormalized != focusTapNormalized;
  }
}
