import '../frame_context.dart';
import '../quality_models.dart';
import '../quality_rule.dart';

/// Rejects frames captured at an oblique angle relative to the target surface
/// plane ([CaptureMode.wall] for vertical stelae, [CaptureMode.flat] for coins).
class TiltRule extends QualityRule {
  const TiltRule({
    this.maxTiltDegrees = 8.0,
  });

  static const String ruleId = 'tilt';

  /// Maximum allowed deviation from target plane alignment in degrees.
  final double maxTiltDegrees;

  @override
  String get id => ruleId;

  @override
  String get displayName => 'Tilt';

  @override
  RuleResult evaluate(
    FrameContext context, {
    bool previouslyFailed = false,
    double hysteresisFraction = 0.0,
  }) {
    final tilt = context.tilt;
    if (!tilt.hasReading) {
      return RuleResult(
        ruleId: id,
        displayName: displayName,
        passed: false,
        metricValue: tilt.tiltDegrees,
        threshold: maxTiltDegrees,
        formattedMetric: '--°',
        guidance: 'Waiting for level sensor...',
      );
    }

    final passed = QualityRule.passesUpperBound(
      value: tilt.tiltDegrees,
      threshold: maxTiltDegrees,
      previouslyFailed: previouslyFailed,
      hysteresisFraction: hysteresisFraction,
    );

    final failMessage = tilt.mode == CaptureMode.flat
        ? 'Hold phone flatter over the subject'
        : 'Hold phone straighter toward the wall';

    return RuleResult(
      ruleId: id,
      displayName: displayName,
      passed: passed,
      metricValue: tilt.tiltDegrees,
      threshold: maxTiltDegrees,
      formattedMetric: '${tilt.tiltDegrees.toStringAsFixed(1)}°',
      guidance: passed ? '' : failMessage,
    );
  }
}
