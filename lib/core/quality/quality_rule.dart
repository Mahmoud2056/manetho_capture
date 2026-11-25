import 'frame_context.dart';
import 'quality_models.dart';

/// Contract for a single pluggable capture-quality rule.
///
/// Rules are strictly pure Dart and stateless; hysteresis history is passed in
/// via [previouslyFailed] so the pipeline owns temporal state cleanly.
abstract class QualityRule {
  const QualityRule();

  /// Stable unique identifier (used for ordering, toggling, and hysteresis).
  String get id;

  /// Human-readable label shown in the Debug Calibration HUD.
  String get displayName;

  /// Evaluates [context] against this rule.
  ///
  /// When [previouslyFailed] is true and [hysteresisFraction] > 0, recovery
  /// requires crossing slightly deeper into the passing zone while never
  /// allowing a threshold violation to pass.
  RuleResult evaluate(
    FrameContext context, {
    bool previouslyFailed = false,
    double hysteresisFraction = 0.0,
  });

  /// Helper for upper-bound rules (`metric <= threshold`, e.g., Glare, Tilt).
  static bool passesUpperBound({
    required double value,
    required double threshold,
    required bool previouslyFailed,
    required double hysteresisFraction,
  }) {
    final effectiveThreshold = previouslyFailed
        ? threshold * (1.0 - hysteresisFraction.clamp(0.0, 0.5))
        : threshold;
    return value <= effectiveThreshold;
  }

  /// Helper for lower-bound rules (`metric >= threshold`, e.g., TooDark, Blurry).
  static bool passesLowerBound({
    required double value,
    required double threshold,
    required bool previouslyFailed,
    required double hysteresisFraction,
  }) {
    final effectiveThreshold = previouslyFailed
        ? threshold * (1.0 + hysteresisFraction.clamp(0.0, 0.5))
        : threshold;
    return value >= effectiveThreshold;
  }
}
