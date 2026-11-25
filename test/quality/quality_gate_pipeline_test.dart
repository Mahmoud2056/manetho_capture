import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:manetho_capture/core/quality/quality.dart';

LumaFrame _sharpWellLitFrame({int size = 32}) {
  final roi = Uint8List(size * size);
  for (var y = 0; y < size; y++) {
    for (var x = 0; x < size; x++) {
      roi[y * size + x] = ((x ~/ 2) + (y ~/ 2)).isEven ? 155 : 95;
    }
  }
  return LumaFrame(
    roiLuma: roi,
    roiWidth: size,
    roiHeight: size,
    coarseLuma: roi,
    coarseWidth: size,
    coarseHeight: size,
    sourceWidth: size,
    sourceHeight: size,
    rawMinY: 95,
    rawMaxY: 155,
    usedLimitedRangeLut: false,
  );
}

LumaFrame _flatUniformFrame(int luma, {int size = 32}) {
  final roi = Uint8List(size * size)..fillRange(0, size * size, luma);
  return LumaFrame(
    roiLuma: roi,
    roiWidth: size,
    roiHeight: size,
    coarseLuma: roi,
    coarseWidth: size,
    coarseHeight: size,
    sourceWidth: size,
    sourceHeight: size,
    rawMinY: luma,
    rawMaxY: luma,
    usedLimitedRangeLut: false,
  );
}

class _AlwaysFailCustomRule extends QualityRule {
  const _AlwaysFailCustomRule();

  static const String ruleId = 'custom_framing';

  @override
  String get id => ruleId;

  @override
  String get displayName => 'Framing';

  @override
  RuleResult evaluate(
    FrameContext context, {
    bool previouslyFailed = false,
    double hysteresisFraction = 0.0,
  }) {
    return const RuleResult(
      ruleId: ruleId,
      displayName: 'Framing',
      passed: false,
      metricValue: 0.0,
      threshold: 1.0,
      formattedMetric: '0%',
      guidance: 'Center inscription inside frame',
    );
  }
}

void main() {
  const levelTilt = TiltSnapshot(mode: CaptureMode.flat, tiltDegrees: 2.0);
  const badTilt = TiltSnapshot(mode: CaptureMode.flat, tiltDegrees: 20.0);

  group('QualityGatePipeline - Priority & Extensibility', () {
    test('enforces priority order Glare > TooDark > Tilt > Blurry', () {
      final pipeline = QualityGatePipeline.fromConfig(
        const QualityGateConfig(
          requiredConsecutivePassFrames: 1,
          hysteresisFraction: 0.0,
        ),
      );

      // Frame that fails Glare, Tilt, and Blurry (all white 255 = glare + flat/blurry).
      final glareTiltBlur = pipeline.evaluate(
        frame: _flatUniformFrame(255),
        tilt: badTilt,
      );
      expect(glareTiltBlur.canCapture, isFalse);
      expect(glareTiltBlur.primaryFailure?.ruleId, GlareRule.ruleId);

      // Frame that fails TooDark, Tilt, and Blurry (uniform 20).
      final darkTiltBlur = pipeline.evaluate(
        frame: _flatUniformFrame(20),
        tilt: badTilt,
      );
      expect(darkTiltBlur.primaryFailure?.ruleId, TooDarkRule.ruleId);

      // Frame that fails Tilt and Blurry (uniform 128).
      final tiltBlur = pipeline.evaluate(
        frame: _flatUniformFrame(128),
        tilt: badTilt,
      );
      expect(tiltBlur.primaryFailure?.ruleId, TiltRule.ruleId);

      // Frame that fails only Blurry (uniform 128, level tilt).
      final onlyBlur = pipeline.evaluate(
        frame: _flatUniformFrame(128),
        tilt: levelTilt,
      );
      expect(onlyBlur.primaryFailure?.ruleId, BlurryRule.ruleId);
    });

    test('reordering ruleOrder changes primaryFailure cleanly', () {
      final pipeline = QualityGatePipeline.fromConfig(
        const QualityGateConfig(
          ruleOrder: <String>[
            TiltRule.ruleId,
            BlurryRule.ruleId,
            TooDarkRule.ruleId,
            GlareRule.ruleId,
          ],
          requiredConsecutivePassFrames: 1,
        ),
      );

      // Fails Glare, Tilt, and Blurry — Tilt is now #1 priority.
      final eval = pipeline.evaluate(
        frame: _flatUniformFrame(255),
        tilt: badTilt,
      );
      expect(eval.primaryFailure?.ruleId, TiltRule.ruleId);
      expect(
        eval.results.map((r) => r.ruleId).toList(),
        <String>[TiltRule.ruleId, BlurryRule.ruleId, TooDarkRule.ruleId, GlareRule.ruleId],
      );
    });

    test('supports plugging in a custom QualityRule without altering pipeline code', () {
      final pipeline = QualityGatePipeline.fromConfig(
        const QualityGateConfig(
          ruleOrder: <String>[
            _AlwaysFailCustomRule.ruleId,
            ...QualityGateConfig.defaultRuleOrder,
          ],
          requiredConsecutivePassFrames: 1,
        ),
        customRules: <String, QualityRule>{
          _AlwaysFailCustomRule.ruleId: const _AlwaysFailCustomRule(),
        },
      );

      final eval = pipeline.evaluate(
        frame: _sharpWellLitFrame(),
        tilt: levelTilt,
      );
      expect(eval.canCapture, isFalse);
      expect(eval.primaryFailure?.ruleId, _AlwaysFailCustomRule.ruleId);
    });
  });

  group('QualityGatePipeline - Hard-Block Debounce & Hysteresis', () {
    test('requires K consecutive passing frames to unlock and hard-blocks immediately on failure', () {
      final pipeline = QualityGatePipeline.fromConfig(
        const QualityGateConfig(
          requiredConsecutivePassFrames: 3,
          hysteresisFraction: 0.0,
        ),
      );
      final goodFrame = _sharpWellLitFrame();

      final e1 = pipeline.evaluate(frame: goodFrame, tilt: levelTilt);
      expect(e1.allRulesPassedRaw, isTrue);
      expect(e1.canCapture, isFalse);
      expect(e1.consecutivePassFrames, 1);

      final e2 = pipeline.evaluate(frame: goodFrame, tilt: levelTilt);
      expect(e2.canCapture, isFalse);
      expect(e2.consecutivePassFrames, 2);

      final e3 = pipeline.evaluate(frame: goodFrame, tilt: levelTilt);
      expect(e3.canCapture, isTrue);
      expect(e3.consecutivePassFrames, 3);

      // Single bad frame immediately hard-blocks capture and resets counter.
      final e4 = pipeline.evaluate(frame: goodFrame, tilt: badTilt);
      expect(e4.canCapture, isFalse);
      expect(e4.consecutivePassFrames, 0);
      expect(e4.primaryFailure?.ruleId, TiltRule.ruleId);
    });

    test('hysteresis prevents border flicker after failure and resets on updateConfig', () {
      final pipeline = QualityGatePipeline.fromConfig(
        const QualityGateConfig(
          thresholds: QualityThresholds(maxTiltDegrees: 10.0),
          requiredConsecutivePassFrames: 1,
          hysteresisFraction: 0.20, // Recovery requires <= 8.0° after failing
        ),
      );
      final goodFrame = _sharpWellLitFrame();

      // First frame at 9.5° passes (no prior failure).
      final passInitial = pipeline.evaluate(
        frame: goodFrame,
        tilt: const TiltSnapshot(mode: CaptureMode.flat, tiltDegrees: 9.5),
      );
      expect(passInitial.canCapture, isTrue);

      // Exceeds 10° → fails.
      final failed = pipeline.evaluate(
        frame: goodFrame,
        tilt: const TiltSnapshot(mode: CaptureMode.flat, tiltDegrees: 10.5),
      );
      expect(failed.canCapture, isFalse);

      // Drops back to 9.5° → still blocked by hysteresis (needs <= 8.0°).
      final stillBlocked = pipeline.evaluate(
        frame: goodFrame,
        tilt: const TiltSnapshot(mode: CaptureMode.flat, tiltDegrees: 9.5),
      );
      expect(stillBlocked.canCapture, isFalse);

      // Reaches 7.8° → recovers cleanly.
      final recovered = pipeline.evaluate(
        frame: goodFrame,
        tilt: const TiltSnapshot(mode: CaptureMode.flat, tiltDegrees: 7.8),
      );
      expect(recovered.canCapture, isTrue);

      // Fail again, then updateConfig via slider → resets hysteresis immediately.
      pipeline.evaluate(
        frame: goodFrame,
        tilt: const TiltSnapshot(mode: CaptureMode.flat, tiltDegrees: 11.0),
      );
      pipeline.updateConfig(
        const QualityGateConfig(
          thresholds: QualityThresholds(maxTiltDegrees: 10.0),
          requiredConsecutivePassFrames: 1,
          hysteresisFraction: 0.20,
        ),
      );
      final immediateAfterSlider = pipeline.evaluate(
        frame: goodFrame,
        tilt: const TiltSnapshot(mode: CaptureMode.flat, tiltDegrees: 9.5),
      );
      expect(immediateAfterSlider.canCapture, isTrue);
    });
  });
}
