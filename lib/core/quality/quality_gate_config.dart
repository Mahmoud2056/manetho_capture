import 'quality_rule.dart';
import 'rules/blurry_rule.dart';
import 'rules/glare_rule.dart';
import 'rules/tilt_rule.dart';
import 'rules/too_dark_rule.dart';

/// Tunable thresholds exposed to the live Debug Calibration HUD sliders.
class QualityThresholds {
  const QualityThresholds({
    this.maxGlareRatio = 0.08,
    this.glareLumaThreshold = 245,
    this.minMeanLuma = 55.0,
    this.maxTiltDegrees = 8.0,
    this.minSharpness = 80.0,
  });

  /// Max allowed fraction of clipped pixels in center ROI (0.08 = 8%).
  final double maxGlareRatio;

  /// Canonical luma [0, 255] at or above which a pixel counts as glare.
  final int glareLumaThreshold;

  /// Min acceptable mean canonical luma [0, 255] in center ROI.
  final double minMeanLuma;

  /// Max allowed tilt angle in degrees relative to the target plane.
  final double maxTiltDegrees;

  /// Min acceptable brightness-normalized Laplacian variance in center ROI.
  final double minSharpness;

  QualityThresholds copyWith({
    double? maxGlareRatio,
    int? glareLumaThreshold,
    double? minMeanLuma,
    double? maxTiltDegrees,
    double? minSharpness,
  }) {
    return QualityThresholds(
      maxGlareRatio: maxGlareRatio ?? this.maxGlareRatio,
      glareLumaThreshold: glareLumaThreshold ?? this.glareLumaThreshold,
      minMeanLuma: minMeanLuma ?? this.minMeanLuma,
      maxTiltDegrees: maxTiltDegrees ?? this.maxTiltDegrees,
      minSharpness: minSharpness ?? this.minSharpness,
    );
  }

  @override
  bool operator ==(Object other) {
    return identical(this, other) ||
        other is QualityThresholds &&
            other.maxGlareRatio == maxGlareRatio &&
            other.glareLumaThreshold == glareLumaThreshold &&
            other.minMeanLuma == minMeanLuma &&
            other.maxTiltDegrees == maxTiltDegrees &&
            other.minSharpness == minSharpness;
  }

  @override
  int get hashCode => Object.hash(
        maxGlareRatio,
        glareLumaThreshold,
        minMeanLuma,
        maxTiltDegrees,
        minSharpness,
      );
}

/// Single source of truth for rule priority order, thresholds, and stabilization.
///
/// - **Reorder rules:** change [defaultRuleOrder] (or pass [ruleOrder]).
/// - **Tune live:** pass updated [QualityThresholds] via [copyWith].
/// - **Add a rule:** create a [QualityRule] subclass and register it in
///   [buildRules] (or pass via `customRules`).
class QualityGateConfig {
  const QualityGateConfig({
    this.thresholds = const QualityThresholds(),
    this.ruleOrder = defaultRuleOrder,
    this.disabledRuleIds = const <String>{},
    this.requiredConsecutivePassFrames = 3,
    this.hysteresisFraction = 0.10,
  });

  /// Default priority order: Glare > TooDark > Tilt > Blurry.
  static const List<String> defaultRuleOrder = <String>[
    GlareRule.ruleId,
    TooDarkRule.ruleId,
    TiltRule.ruleId,
    BlurryRule.ruleId,
  ];

  final QualityThresholds thresholds;
  final List<String> ruleOrder;
  final Set<String> disabledRuleIds;

  /// Number of consecutive all-pass frames before [QualityEvaluation.canCapture]
  /// unlocks the shutter button.
  final int requiredConsecutivePassFrames;

  /// Recovery margin [0.0, 0.5] applied after a rule fails to prevent flicker.
  final double hysteresisFraction;

  QualityGateConfig copyWith({
    QualityThresholds? thresholds,
    List<String>? ruleOrder,
    Set<String>? disabledRuleIds,
    int? requiredConsecutivePassFrames,
    double? hysteresisFraction,
  }) {
    return QualityGateConfig(
      thresholds: thresholds ?? this.thresholds,
      ruleOrder: ruleOrder ?? this.ruleOrder,
      disabledRuleIds: disabledRuleIds ?? this.disabledRuleIds,
      requiredConsecutivePassFrames:
          requiredConsecutivePassFrames ?? this.requiredConsecutivePassFrames,
      hysteresisFraction: hysteresisFraction ?? this.hysteresisFraction,
    );
  }

  /// Instantiates the active [QualityRule] list in configured priority order.
  List<QualityRule> buildRules({Map<String, QualityRule>? customRules}) {
    final registry = <String, QualityRule>{
      GlareRule.ruleId: GlareRule(
        maxGlareRatio: thresholds.maxGlareRatio,
        glareLumaThreshold: thresholds.glareLumaThreshold,
      ),
      TooDarkRule.ruleId: TooDarkRule(
        minMeanLuma: thresholds.minMeanLuma,
      ),
      TiltRule.ruleId: TiltRule(
        maxTiltDegrees: thresholds.maxTiltDegrees,
      ),
      BlurryRule.ruleId: BlurryRule(
        minSharpness: thresholds.minSharpness,
      ),
      ...?customRules,
    };

    final ordered = <QualityRule>[];
    for (final ruleId in ruleOrder) {
      if (disabledRuleIds.contains(ruleId)) continue;
      final rule = registry[ruleId];
      if (rule != null) {
        ordered.add(rule);
      }
    }
    return ordered;
  }
}
