import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:manetho_capture/core/quality/quality.dart';

LumaFrame _sharpFrame({int size = 64}) {
  final roi = Uint8List(size * size);
  for (var y = 0; y < size; y++) {
    for (var x = 0; x < size; x++) {
      roi[y * size + x] = ((x ~/ 2) + (y ~/ 2)).isEven ? 160 : 90;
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
    rawMinY: 90,
    rawMaxY: 160,
    usedLimitedRangeLut: false,
  );
}

void main() {
  test('QualityAnalysisWorker evaluates frames across isolate and supports live config updates', () async {
    final worker = QualityAnalysisWorker();
    await worker.start(
      initialConfig: const QualityGateConfig(
        requiredConsecutivePassFrames: 2,
        hysteresisFraction: 0.0,
      ),
    );
    addTearDown(worker.dispose);

    const levelTilt = TiltSnapshot(mode: CaptureMode.flat, tiltDegrees: 2.0);
    final frame = _sharpFrame();

    // Frame 1 passes rules but still needs 2 consecutive frames to unlock shutter.
    final e1 = await worker.analyze(frame: frame, tilt: levelTilt, timestampMs: 100);
    expect(e1, isNotNull);
    expect(e1!.allRulesPassedRaw, isTrue);
    expect(e1.canCapture, isFalse);
    expect(e1.consecutivePassFrames, 1);

    // Frame 2 unlocks shutter.
    final e2 = await worker.analyze(frame: frame, tilt: levelTilt, timestampMs: 300);
    expect(e2, isNotNull);
    expect(e2!.canCapture, isTrue);
    expect(e2.consecutivePassFrames, 2);

    // Live slider update tightens tilt threshold below 2.0° → fails immediately.
    worker.updateConfig(
      const QualityGateConfig(
        thresholds: QualityThresholds(maxTiltDegrees: 1.0),
        requiredConsecutivePassFrames: 1,
      ),
    );
    final e3 = await worker.analyze(frame: frame, tilt: levelTilt, timestampMs: 500);
    expect(e3, isNotNull);
    expect(e3!.canCapture, isFalse);
    expect(e3.primaryFailure?.ruleId, TiltRule.ruleId);

    // Reset works cleanly.
    worker.reset();
    await worker.dispose();
    expect(worker.isRunning, isFalse);

    // Post-dispose analyze returns null cleanly without throwing.
    final afterDispose = await worker.analyze(frame: frame, tilt: levelTilt);
    expect(afterDispose, isNull);
  });

  test('QualityAnalysisWorker drops concurrent frame while busy (single-in-flight)', () async {
    final worker = QualityAnalysisWorker();
    await worker.start();
    addTearDown(worker.dispose);

    const levelTilt = TiltSnapshot(mode: CaptureMode.flat, tiltDegrees: 1.0);
    final frame = _sharpFrame(size: 120);

    final firstFuture = worker.analyze(frame: frame, tilt: levelTilt);
    expect(worker.isBusy, isTrue);

    // Immediate second call while first is in flight must drop and return null.
    final dropped = await worker.analyze(frame: frame, tilt: levelTilt);
    expect(dropped, isNull);

    final firstResult = await firstFuture;
    expect(firstResult, isNotNull);
    expect(worker.isBusy, isFalse);
  });
}
