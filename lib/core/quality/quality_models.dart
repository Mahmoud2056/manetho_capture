import 'dart:typed_data';

/// Target surface plane for camera alignment.
enum CaptureMode {
  /// Upright vertical inscription (stele, museum wall, relief panel).
  wall,

  /// Horizontal tabletop / floor subject (coins, flat embossed plaques).
  flat,
}

/// Strategy for handling Android YUV420 luma signal range.
enum YuvRangeMode {
  /// Defaults to limited-range [16, 235] → [0, 255] normalization and
  /// automatically latches to full-range if significant out-of-studio-swing
  /// pixels are observed.
  auto,

  /// Always stretch studio-swing [16, 235] to [0, 255].
  limited,

  /// Treat Y bytes as already full-range [0, 255].
  full,
}

/// Gimbal-lock-free tilt reading computed from the 3D gravity vector.
class TiltSnapshot {
  const TiltSnapshot({
    required this.mode,
    required this.tiltDegrees,
    this.levelX = 0.0,
    this.levelY = 0.0,
    this.hasReading = true,
  });

  const TiltSnapshot.uninitialized({this.mode = CaptureMode.flat})
      : tiltDegrees = 90.0,
        levelX = 0.0,
        levelY = 0.0,
        hasReading = false;

  /// Active target plane mode.
  final CaptureMode mode;

  /// Angular deviation from ideal alignment in degrees (0° = perfectly level).
  /// In [CaptureMode.flat], upside-down reads ~180°.
  final double tiltDegrees;

  /// Normalized [-1, 1] 2D spirit-level X offset for UI guidance.
  final double levelX;

  /// Normalized [-1, 1] 2D spirit-level Y offset for UI guidance.
  final double levelY;

  /// False before the first valid accelerometer sample is received.
  final bool hasReading;
}

/// Extracted grayscale frame buffers in canonical [0, 255] luma range.
class LumaFrame {
  const LumaFrame({
    required this.roiLuma,
    required this.roiWidth,
    required this.roiHeight,
    required this.coarseLuma,
    required this.coarseWidth,
    required this.coarseHeight,
    required this.sourceWidth,
    required this.sourceHeight,
    required this.rawMinY,
    required this.rawMaxY,
    required this.usedLimitedRangeLut,
  });

  /// 1:1 native-resolution centered square ROI used for sharpness & subject metrics.
  final Uint8List roiLuma;
  final int roiWidth;
  final int roiHeight;

  /// Strided full-frame luma grid for lightweight whole-frame diagnostics.
  final Uint8List coarseLuma;
  final int coarseWidth;
  final int coarseHeight;

  /// Original camera stream frame dimensions.
  final int sourceWidth;
  final int sourceHeight;

  /// Raw pre-LUT minimum and maximum luma sampled in the coarse pass.
  final int rawMinY;
  final int rawMaxY;

  /// Whether limited-range [16, 235] → [0, 255] normalization was applied.
  final bool usedLimitedRangeLut;
}

/// Result produced by a single [QualityRule] evaluation.
class RuleResult {
  const RuleResult({
    required this.ruleId,
    required this.displayName,
    required this.passed,
    required this.metricValue,
    required this.threshold,
    required this.formattedMetric,
    required this.guidance,
  });

  final String ruleId;
  final String displayName;
  final bool passed;
  final double metricValue;
  final double threshold;
  final String formattedMetric;
  final String guidance;
}

/// Aggregated gate decision and diagnostic telemetry for a single frame.
class QualityEvaluation {
  const QualityEvaluation({
    required this.canCapture,
    required this.allRulesPassedRaw,
    required this.consecutivePassFrames,
    required this.requiredPassFrames,
    required this.results,
    required this.primaryFailure,
    required this.analysisTimeUs,
    required this.rawMinY,
    required this.rawMaxY,
    required this.usedLimitedRangeLut,
    required this.roiMeanLuma,
    required this.clippedHighlightRatio,
    required this.rawSharpness,
    required this.normalizedSharpness,
    required this.tiltDegrees,
  });

  /// True only when all enabled rules pass for [requiredPassFrames] in a row.
  final bool canCapture;

  /// True if all enabled rules passed on this frame (before debounce).
  final bool allRulesPassedRaw;

  final int consecutivePassFrames;
  final int requiredPassFrames;

  /// Ordered results matching pipeline priority.
  final List<RuleResult> results;

  /// Highest-priority failing rule, or null when all enabled rules pass.
  final RuleResult? primaryFailure;

  /// Pure-Dart evaluation time in microseconds.
  final int analysisTimeUs;

  /// Raw luma range diagnostics for field calibration.
  final int rawMinY;
  final int rawMaxY;
  final bool usedLimitedRangeLut;

  /// Convenience telemetry for the Debug Calibration HUD.
  final double roiMeanLuma;
  final double clippedHighlightRatio;

  /// Raw 4-neighbor Laplacian variance (pre brightness normalization).
  final double rawSharpness;

  /// Brightness-normalized Laplacian variance evaluated by [BlurryRule].
  final double normalizedSharpness;
  final double tiltDegrees;
}
