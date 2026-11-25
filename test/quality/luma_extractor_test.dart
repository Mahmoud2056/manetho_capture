import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:manetho_capture/core/quality/quality.dart';

void main() {
  group('LumaExtractor - YUV420', () {
    test('ignores row stride padding bytes and extracts clean center ROI', () {
      const width = 40;
      const height = 20;
      const padding = 24;
      const bytesPerRow = width + padding; // 64-byte aligned stride
      final bytes = Uint8List(height * bytesPerRow);

      // Fill padding with poison values (255) that would trigger glare if read.
      bytes.fillRange(0, bytes.length, 255);

      // Write deterministic luma inside valid image area: y * 5 + x.
      for (var y = 0; y < height; y++) {
        for (var x = 0; x < width; x++) {
          bytes[y * bytesPerRow + x] = (40 + y * 3 + x) & 0xFF;
        }
      }

      final extractor = LumaExtractor(
        roiFraction: 0.5,
        defaultYuvRangeMode: YuvRangeMode.full,
      );
      final frame = extractor.extractFromYuv420(
        yBytes: bytes,
        width: width,
        height: height,
        bytesPerRow: bytesPerRow,
      );

      // Centered square ROI on 40x20 with fraction 0.5 => 10x10 at (15, 5).
      expect(frame.roiWidth, 10);
      expect(frame.roiHeight, 10);
      expect(frame.usedLimitedRangeLut, isFalse);
      expect(frame.rawMaxY, lessThan(255)); // Padding never touched.

      for (var ry = 0; ry < 10; ry++) {
        for (var rx = 0; rx < 10; rx++) {
          final expected = 40 + (5 + ry) * 3 + (15 + rx);
          expect(frame.roiLuma[ry * 10 + rx], expected);
        }
      }
    });

    test('supports bytesPerPixel > 1 on Y plane', () {
      const width = 12;
      const height = 12;
      const bytesPerPixel = 2;
      const bytesPerRow = width * bytesPerPixel + 8;
      final bytes = Uint8List(height * bytesPerRow)..fillRange(0, height * bytesPerRow, 250);

      for (var y = 0; y < height; y++) {
        for (var x = 0; x < width; x++) {
          bytes[y * bytesPerRow + x * bytesPerPixel] = 100;
        }
      }

      final extractor = LumaExtractor(defaultYuvRangeMode: YuvRangeMode.full);
      final frame = extractor.extractFromYuv420(
        yBytes: bytes,
        width: width,
        height: height,
        bytesPerRow: bytesPerRow,
        bytesPerPixel: bytesPerPixel,
      );

      expect(frame.roiLuma.every((v) => v == 100), isTrue);
      expect(frame.coarseLuma.every((v) => v == 100), isTrue);
    });

    test('maps limited-range [16, 235] to full-range [0, 255]', () {
      expect(LumaExtractor.limitedRangeLut[0], 0);
      expect(LumaExtractor.limitedRangeLut[16], 0);
      expect(LumaExtractor.limitedRangeLut[126], 128);
      expect(LumaExtractor.limitedRangeLut[235], 255);
      expect(LumaExtractor.limitedRangeLut[255], 255);

      const width = 20;
      const height = 20;
      final bytes = Uint8List(width * height)..fillRange(0, width * height, 235);
      // Put studio black in top-left corner.
      bytes[0] = 16;

      final extractor = LumaExtractor(defaultYuvRangeMode: YuvRangeMode.auto);
      final frame = extractor.extractFromYuv420(
        yBytes: bytes,
        width: width,
        height: height,
        bytesPerRow: width,
      );

      expect(frame.usedLimitedRangeLut, isTrue);
      expect(frame.rawMinY, 16);
      expect(frame.rawMaxY, 235);
      // Studio white 235 stretches to canonical 255 so GlareRule detects it.
      expect(frame.roiLuma.every((v) => v == 255), isTrue);
      expect(frame.coarseLuma.first, 0);
    });

    test('auto mode ignores isolated hot pixel but latches full-range when >= 0.5%', () {
      const width = 40;
      const height = 40; // 1600 pixels
      final limitedWithNoise = Uint8List(width * height)
        ..fillRange(0, width * height, 128);
      // 1 hot pixel = 0.0625% < 0.5% threshold → stay limited range.
      limitedWithNoise[0] = 255;

      final extractor = LumaExtractor(
        defaultYuvRangeMode: YuvRangeMode.auto,
        coarseTargetMaxDim: 120, // step = 1, all 1600 pixels scanned
      );
      final frame1 = extractor.extractFromYuv420(
        yBytes: limitedWithNoise,
        width: width,
        height: height,
        bytesPerRow: width,
      );
      expect(frame1.usedLimitedRangeLut, isTrue);
      expect(extractor.isLatchedFullRange, isFalse);

      // Now feed a real full-range frame with 2% pixels at 252 (>= 245).
      final fullRange = Uint8List(width * height)
        ..fillRange(0, width * height, 128);
      for (var i = 0; i < 32; i++) {
        fullRange[i] = 252;
      }

      final frame2 = extractor.extractFromYuv420(
        yBytes: fullRange,
        width: width,
        height: height,
        bytesPerRow: width,
      );
      expect(frame2.usedLimitedRangeLut, isFalse);
      expect(extractor.isLatchedFullRange, isTrue);
      // Identity pass keeps 128 as 128 (whereas limited LUT maps 128 → 130).
      expect(frame2.roiLuma.first, 128);

      // Reset clears the session latch.
      extractor.resetRangeDetection();
      expect(extractor.isLatchedFullRange, isFalse);
    });

    test('throws ArgumentError on undersized stride or truncated buffer', () {
      final extractor = LumaExtractor();
      expect(
        () => extractor.extractFromYuv420(
          yBytes: Uint8List(100),
          width: 20,
          height: 10,
          bytesPerRow: 16, // < width
        ),
        throwsArgumentError,
      );
      expect(
        () => extractor.extractFromYuv420(
          yBytes: Uint8List(100),
          width: 20,
          height: 10,
          bytesPerRow: 20, // needs 200 bytes
        ),
        throwsArgumentError,
      );
    });
  });

  group('LumaExtractor - BGRA8888 (iOS)', () {
    test('respects BGRA byte order and ignores stride padding', () {
      const width = 12;
      const height = 12;
      const bytesPerRow = width * 4 + 16; // 64-byte IOSurface-like stride
      final bytes = Uint8List(height * bytesPerRow)..fillRange(0, height * bytesPerRow, 255);

      void fillColor(int b, int g, int r) {
        for (var y = 0; y < height; y++) {
          for (var x = 0; x < width; x++) {
            final off = y * bytesPerRow + x * 4;
            bytes[off] = b;
            bytes[off + 1] = g;
            bytes[off + 2] = r;
            bytes[off + 3] = 255;
          }
        }
      }

      final extractor = LumaExtractor();

      // Pure Green (highest Rec. 709 weight: 183 / 256 * 255 ≈ 182)
      fillColor(0, 255, 0);
      final greenFrame = extractor.extractFromBgra8888(
        bgraBytes: bytes,
        width: width,
        height: height,
        bytesPerRow: bytesPerRow,
      );
      expect(greenFrame.usedLimitedRangeLut, isFalse);
      expect(greenFrame.roiLuma.every((v) => v == 182), isTrue);

      // Pure Red (weight: 54 / 256 * 255 ≈ 54)
      fillColor(0, 0, 255);
      final redFrame = extractor.extractFromBgra8888(
        bgraBytes: bytes,
        width: width,
        height: height,
        bytesPerRow: bytesPerRow,
      );
      expect(redFrame.roiLuma.every((v) => v == 54), isTrue);

      // Pure Blue (weight: 19 / 256 * 255 ≈ 19)
      fillColor(255, 0, 0);
      final blueFrame = extractor.extractFromBgra8888(
        bgraBytes: bytes,
        width: width,
        height: height,
        bytesPerRow: bytesPerRow,
      );
      expect(blueFrame.roiLuma.every((v) => v == 19), isTrue);
    });

    test('produces rotation-invariant centered square ROI on 640x480 and 480x640', () {
      final extractor = LumaExtractor(roiFraction: 0.5, maxRoiSize: 240);
      final landscape = extractor.extractFromYuv420(
        yBytes: Uint8List(640 * 480)..fillRange(0, 640 * 480, 120),
        width: 640,
        height: 480,
        bytesPerRow: 640,
        rangeModeOverride: YuvRangeMode.full,
      );
      final portrait = extractor.extractFromYuv420(
        yBytes: Uint8List(480 * 640)..fillRange(0, 480 * 640, 120),
        width: 480,
        height: 640,
        bytesPerRow: 480,
        rangeModeOverride: YuvRangeMode.full,
      );

      expect(landscape.roiWidth, 240);
      expect(landscape.roiHeight, 240);
      expect(portrait.roiWidth, 240);
      expect(portrait.roiHeight, 240);
    });
  });
}
