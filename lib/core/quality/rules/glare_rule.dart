import '../frame_context.dart';
import '../quality_models.dart';
import '../quality_rule.dart';

/// Rejects frames with excessive blown-out specular highlights in the center ROI
/// (common on metallic coins, glass museum cases, and polished stone).
class GlareRule extends QualityRule {
  const GlareRule({
    this.maxGlareRatio = 0.08,
    this.glareLumaThreshold = 245,
  });

  static const String ruleId = 'glare';

  /// Maximum allowed fraction [0.0, 1.0] of ROI pixels >= [glareLumaThreshold].
  final double maxGlareRatio;

  /// Canonical luma value [0, 255] above which a pixel counts as clipped glare.
  final int glareLumaThreshold;

  @override
  String get id => ruleId;

  @override
  String get displayName => 'Glare';

  @override
  RuleResult evaluate(
    FrameContext context, {
    bool previouslyFailed = false,
    double hysteresisFraction = 0.0,
  }) {
    final ratio = context.roiFractionAtOrAbove(glareLumaThreshold);
    final passed = QualityRule.passesUpperBound(
      value: ratio,
      threshold: maxGlareRatio,
      previouslyFailed: previouslyFailed,
      hysteresisFraction: hysteresisFraction,
    );

    return RuleResult(
      ruleId: id,
      displayName: displayName,
      passed: passed,
      metricValue: ratio,
      threshold: maxGlareRatio,
      formattedMetric: '${(ratio * 100.0).toStringAsFixed(1)}%',
      guidance: passed ? '' : 'Too much glare — angle away from light',
    );
  }
}
