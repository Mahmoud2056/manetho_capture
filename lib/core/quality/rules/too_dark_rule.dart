import '../frame_context.dart';
import '../quality_models.dart';
import '../quality_rule.dart';

/// Rejects underexposed subjects whose center-ROI mean luma is too dark to
/// resolve carved grooves cleanly.
class TooDarkRule extends QualityRule {
  const TooDarkRule({
    this.minMeanLuma = 55.0,
  });

  static const String ruleId = 'too_dark';

  /// Minimum acceptable canonical mean luma [0, 255] in the center ROI.
  final double minMeanLuma;

  @override
  String get id => ruleId;

  @override
  String get displayName => 'Brightness';

  @override
  RuleResult evaluate(
    FrameContext context, {
    bool previouslyFailed = false,
    double hysteresisFraction = 0.0,
  }) {
    final meanLuma = context.roiMeanLuma;
    final passed = QualityRule.passesLowerBound(
      value: meanLuma,
      threshold: minMeanLuma,
      previouslyFailed: previouslyFailed,
      hysteresisFraction: hysteresisFraction,
    );

    return RuleResult(
      ruleId: id,
      displayName: displayName,
      passed: passed,
      metricValue: meanLuma,
      threshold: minMeanLuma,
      formattedMetric: '${meanLuma.toStringAsFixed(0)} / 255',
      guidance: passed ? '' : 'Too dark — move into better light',
    );
  }
}
