import 'frame_context.dart';
import 'quality_gate_config.dart';
import 'quality_models.dart';
import 'quality_rule.dart';

/// Runs an ordered list of [QualityRule]s with per-rule recovery hysteresis
/// and consecutive-pass debouncing before enabling capture.
class QualityGatePipeline {
  QualityGatePipeline({
    required List<QualityRule> rules,
    int requiredConsecutivePassFrames = 3,
    double hysteresisFraction = 0.10,
    int glareLumaThresholdForTelemetry = 245,
  })  : _rules = List<QualityRule>.unmodifiable(rules),
        _requiredConsecutivePassFrames =
            requiredConsecutivePassFrames < 1 ? 1 : requiredConsecutivePassFrames,
        _hysteresisFraction = hysteresisFraction.clamp(0.0, 0.5),
        _glareLumaThresholdForTelemetry = glareLumaThresholdForTelemetry;

  factory QualityGatePipeline.fromConfig(
    QualityGateConfig config, {
    Map<String, QualityRule>? customRules,
  }) {
    return QualityGatePipeline(
      rules: config.buildRules(customRules: customRules),
      requiredConsecutivePassFrames: config.requiredConsecutivePassFrames,
      hysteresisFraction: config.hysteresisFraction,
      glareLumaThresholdForTelemetry: config.thresholds.glareLumaThreshold,
    );
  }

  List<QualityRule> _rules;
  int _requiredConsecutivePassFrames;
  double _hysteresisFraction;
  int _glareLumaThresholdForTelemetry;

  final Set<String> _failedRuleIds = <String>{};
  int _consecutivePassFrames = 0;

  List<QualityRule> get rules => _rules;
  int get requiredConsecutivePassFrames => _requiredConsecutivePassFrames;
  int get consecutivePassFrames => _consecutivePassFrames;

  /// Updates active rules and thresholds live (e.g. from Debug Calibration HUD)
  /// and clears stabilizer memory so slider changes give immediate feedback.
  void updateConfig(
    QualityGateConfig config, {
    Map<String, QualityRule>? customRules,
  }) {
    _rules = List<QualityRule>.unmodifiable(
      config.buildRules(customRules: customRules),
    );
    _requiredConsecutivePassFrames = config.requiredConsecutivePassFrames < 1
        ? 1
        : config.requiredConsecutivePassFrames;
    _hysteresisFraction = config.hysteresisFraction.clamp(0.0, 0.5);
    _glareLumaThresholdForTelemetry = config.thresholds.glareLumaThreshold;
    reset();
  }

  /// Clears hysteresis and consecutive-pass counters (call on mode switch or
  /// when resuming stream after capture).
  void reset() {
    _failedRuleIds.clear();
    _consecutivePassFrames = 0;
  }

  /// Evaluates all enabled rules in priority order against [frame] and [tilt].
  QualityEvaluation evaluate({
    required LumaFrame frame,
    required TiltSnapshot tilt,
    int timestampMs = 0,
  }) {
    final stopwatch = Stopwatch()..start();
    final context = FrameContext(
      frame: frame,
      tilt: tilt,
      timestampMs: timestampMs,
    );

    final results = <RuleResult>[];
    RuleResult? primaryFailure;

    for (final rule in _rules) {
      final wasFailed = _failedRuleIds.contains(rule.id);
      final result = rule.evaluate(
        context,
        previouslyFailed: wasFailed,
        hysteresisFraction: _hysteresisFraction,
      );
      results.add(result);

      if (result.passed) {
        _failedRuleIds.remove(rule.id);
      } else {
        _failedRuleIds.add(rule.id);
        primaryFailure ??= result;
      }
    }

    final allPassed = primaryFailure == null;
    if (allPassed) {
      _consecutivePassFrames++;
    } else {
      _consecutivePassFrames = 0;
    }

    final canCapture =
        allPassed && _consecutivePassFrames >= _requiredConsecutivePassFrames;

    // Populate telemetry lazily (most metrics are already cached by rules).
    final meanLuma = context.roiMeanLuma;
    final glareRatio =
        context.roiFractionAtOrAbove(_glareLumaThresholdForTelemetry);
    final rawSharpness = context.roiLaplacianVariance;
    final sharpness = context.normalizedSharpness;
    stopwatch.stop();

    return QualityEvaluation(
      canCapture: canCapture,
      allRulesPassedRaw: allPassed,
      consecutivePassFrames: _consecutivePassFrames,
      requiredPassFrames: _requiredConsecutivePassFrames,
      results: List<RuleResult>.unmodifiable(results),
      primaryFailure: primaryFailure,
      analysisTimeUs: stopwatch.elapsedMicroseconds,
      rawMinY: frame.rawMinY,
      rawMaxY: frame.rawMaxY,
      usedLimitedRangeLut: frame.usedLimitedRangeLut,
      roiMeanLuma: meanLuma,
      clippedHighlightRatio: glareRatio,
      rawSharpness: rawSharpness,
      normalizedSharpness: sharpness,
      tiltDegrees: tilt.tiltDegrees,
    );
  }
}
