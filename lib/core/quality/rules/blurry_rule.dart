import '../frame_context.dart';
import '../quality_models.dart';
import '../quality_rule.dart';

/// Rejects out-of-focus or motion-blurred frames using brightness-normalized
/// Laplacian variance on the 1:1 native-resolution center ROI.
class BlurryRule extends QualityRule {
  const BlurryRule({
    this.minSharpness = 80.0,
  });

  static const String ruleId = 'blurry';

  /// Minimum brightness-normalized Laplacian variance required to pass.
  final double minSharpness;

  @override
  String get id => ruleId;

  @override
  String get displayName => 'Sharpness';

  @override
  RuleResult evaluate(
    FrameContext context, {
    bool previouslyFailed = false,
    double hysteresisFraction = 0.0,
  }) {
    final sharpness = context.normalizedSharpness;
    final passed = QualityRule.passesLowerBound(
      value: sharpness,
      threshold: minSharpness,
      previouslyFailed: previouslyFailed,
      hysteresisFraction: hysteresisFraction,
    );

    return RuleResult(
      ruleId: id,
      displayName: displayName,
      passed: passed,
      metricValue: sharpness,
      threshold: minSharpness,
      formattedMetric: sharpness.toStringAsFixed(0),
      guidance: passed ? '' : 'Blurry — hold steady or adjust distance',
    );
  }
}
