import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:manetho_capture/core/quality/quality.dart';

LumaFrame _makeFrameFromRoi(Uint8List roi, int size) {
  return LumaFrame(
    roiLuma: roi,
    roiWidth: size,
    roiHeight: size,
    coarseLuma: roi,
    coarseWidth: size,
    coarseHeight: size,
    sourceWidth: size,
    sourceHeight: size,
    rawMinY: 0,
    rawMaxY: 255,
    usedLimitedRangeLut: false,
  );
}

Uint8List _stripedReliefPattern(int size, {required int dark, required int light}) {
  final out = Uint8List(size * size);
  for (var y = 0; y < size; y++) {
    for (var x = 0; x < size; x++) {
      // Simulated alternating carved inscription strokes (4 px period).
      final isRidge = ((x ~/ 2) + (y ~/ 2)).isEven;
      out[y * size + x] = isRidge ? light : dark;
    }
  }
  return out;
}

Uint8List _boxBlur3x3(Uint8List src, int size, {int passes = 1}) {
  var current = Uint8List.fromList(src);
  for (var p = 0; p < passes; p++) {
    final next = Uint8List(src.length);
    for (var y = 0; y < size; y++) {
      for (var x = 0; x < size; x++) {
        var sum = 0;
        var count = 0;
        for (var dy = -1; dy <= 1; dy++) {
          final ny = y + dy;
          if (ny < 0 || ny >= size) continue;
          for (var dx = -1; dx <= 1; dx++) {
            final nx = x + dx;
            if (nx < 0 || nx >= size) continue;
            sum += current[ny * size + nx];
            count++;
          }
        }
        next[y * size + x] = sum ~/ count;
      }
    }
    current = next;
  }
  return current;
}

void main() {
  const flatLevel = TiltSnapshot(mode: CaptureMode.flat, tiltDegrees: 1.5);

  group('GlareRule', () {
    test('fails when clipped highlights exceed threshold and catches limited-range Y=235 glare', () {
      const width = 40;
      const height = 40;
      // Limited-range Android frame: background 120, specular highlight 235 (10% of ROI).
      final yBytes = Uint8List(width * height)..fillRange(0, width * height, 120);
      for (var y = 10; y < 14; y++) {
        for (var x = 10; x < 30; x++) {
          yBytes[y * width + x] = 235;
        }
      }

      final extractor = LumaExtractor(roiFraction: 0.5);
      final frame = extractor.extractFromYuv420(
        yBytes: yBytes,
        width: width,
        height: height,
        bytesPerRow: width,
      );
      expect(frame.usedLimitedRangeLut, isTrue);

      final ctx = FrameContext(frame: frame, tilt: flatLevel, timestampMs: 1);
      final result = const GlareRule().evaluate(ctx);

      expect(const GlareRule().maxGlareRatio, 0.08);
      expect(result.passed, isFalse);
      expect(result.metricValue, closeTo(0.20, 0.01));
      expect(result.guidance, isNotEmpty);
    });

    test('passes when specular highlights are below 8% default coin tolerance', () {
      const size = 20;
      final roi = Uint8List(size * size)..fillRange(0, size * size, 128);
      // 20 bright pixels out of 400 = 5% (passes default 8% coin tolerance).
      for (var i = 0; i < 20; i++) {
        roi[i] = 255;
      }

      final ctx = FrameContext(
        frame: _makeFrameFromRoi(roi, size),
        tilt: flatLevel,
        timestampMs: 1,
      );
      final result = const GlareRule().evaluate(ctx);

      expect(result.passed, isTrue);
      expect(result.metricValue, closeTo(0.05, 0.001));
    });
  });

  group('TooDarkRule', () {
    test('fails on underexposed ROI and passes on properly exposed ROI', () {
      const size = 20;
      final darkRoi = Uint8List(size * size)..fillRange(0, size * size, 35);
      final goodRoi = Uint8List(size * size)..fillRange(0, size * size, 110);

      final darkRes = const TooDarkRule(minMeanLuma: 55).evaluate(
        FrameContext(frame: _makeFrameFromRoi(darkRoi, size), tilt: flatLevel, timestampMs: 1),
      );
      final goodRes = const TooDarkRule(minMeanLuma: 55).evaluate(
        FrameContext(frame: _makeFrameFromRoi(goodRoi, size), tilt: flatLevel, timestampMs: 2),
      );

      expect(darkRes.passed, isFalse);
      expect(darkRes.metricValue, closeTo(35.0, 0.01));
      expect(goodRes.passed, isTrue);
      expect(goodRes.metricValue, closeTo(110.0, 0.01));
    });
  });

  group('TiltRule', () {
    test('fails before sensor delivers a reading', () {
      final roi = Uint8List(16)..fillRange(0, 16, 120);
      final ctx = FrameContext(
        frame: _makeFrameFromRoi(roi, 4),
        tilt: const TiltSnapshot.uninitialized(mode: CaptureMode.flat),
        timestampMs: 1,
      );
      final res = const TiltRule(maxTiltDegrees: 8.0).evaluate(ctx);

      expect(res.passed, isFalse);
      expect(res.formattedMetric, '--°');
    });

    test('adapts guidance text between flat and wall modes and rejects inverted phone', () {
      final roi = Uint8List(16)..fillRange(0, 16, 120);
      const rule = TiltRule(maxTiltDegrees: 8.0);

      final flatFail = rule.evaluate(
        FrameContext(
          frame: _makeFrameFromRoi(roi, 4),
          tilt: const TiltSnapshot(mode: CaptureMode.flat, tiltDegrees: 14.0),
          timestampMs: 1,
        ),
      );
      final wallFail = rule.evaluate(
        FrameContext(
          frame: _makeFrameFromRoi(roi, 4),
          tilt: const TiltSnapshot(mode: CaptureMode.wall, tiltDegrees: 14.0),
          timestampMs: 2,
        ),
      );
      final invertedFail = rule.evaluate(
        FrameContext(
          frame: _makeFrameFromRoi(roi, 4),
          tilt: const TiltSnapshot(mode: CaptureMode.flat, tiltDegrees: 179.0),
          timestampMs: 3,
        ),
      );

      expect(flatFail.passed, isFalse);
      expect(flatFail.guidance.toLowerCase(), contains('flatter'));
      expect(wallFail.passed, isFalse);
      expect(wallFail.guidance.toLowerCase(), contains('wall'));
      expect(invertedFail.passed, isFalse);
    });
  });

  group('BlurryRule', () {
    test('separates sharp relief edges from blurred edges', () {
      const size = 40;
      final sharp = _stripedReliefPattern(size, dark: 90, light: 160);
      final blurry = _boxBlur3x3(sharp, size, passes: 4);

      const rule = BlurryRule(minSharpness: 80.0);
      final sharpRes = rule.evaluate(
        FrameContext(frame: _makeFrameFromRoi(sharp, size), tilt: flatLevel, timestampMs: 1),
      );
      final blurryRes = rule.evaluate(
        FrameContext(frame: _makeFrameFromRoi(blurry, size), tilt: flatLevel, timestampMs: 2),
      );

      expect(sharpRes.passed, isTrue);
      expect(blurryRes.passed, isFalse);
      expect(sharpRes.metricValue, greaterThan(blurryRes.metricValue * 5));
    });

    test('brightness normalization keeps dark basalt and bright coin scores consistent', () {
      const size = 40;
      // Same 30% relative contrast at 2x different brightness levels:
      // Dark stone: 50 / 78 (mean = 64, delta = 28)
      // Bright coin: 150 / 234 (mean = 192, delta = 84 = 3 * 28)
      final darkStone = _stripedReliefPattern(size, dark: 50, light: 78);
      final brightCoin = _stripedReliefPattern(size, dark: 150, light: 234);

      final darkCtx = FrameContext(
        frame: _makeFrameFromRoi(darkStone, size),
        tilt: flatLevel,
        timestampMs: 1,
      );
      final brightCtx = FrameContext(
        frame: _makeFrameFromRoi(brightCoin, size),
        tilt: flatLevel,
        timestampMs: 2,
      );

      // Raw Laplacian variance differs by ~9x, while normalized sharpness matches closely!
      expect(brightCtx.roiLaplacianVariance / darkCtx.roiLaplacianVariance, closeTo(9.0, 0.2));
      expect(brightCtx.normalizedSharpness / darkCtx.normalizedSharpness, closeTo(1.0, 0.05));
    });
  });
}
