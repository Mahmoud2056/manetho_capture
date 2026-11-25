import 'dart:math' as math;
import 'dart:typed_data';

import 'quality_models.dart';

/// Extracts canonical [0, 255] grayscale ROI and coarse buffers from raw
/// camera planes while handling row stride padding, BGRA8888 byte order,
/// and Android limited-range (studio-swing [16, 235]) YUV luma.
class LumaExtractor {
  LumaExtractor({
    this.roiFraction = 0.5,
    this.maxRoiSize = 240,
    this.coarseTargetMaxDim = 120,
    this.outOfRangeLatchRatio = 0.005,
    this.defaultYuvRangeMode = YuvRangeMode.auto,
  })  : assert(roiFraction > 0 && roiFraction <= 1.0),
        assert(maxRoiSize >= 3),
        assert(coarseTargetMaxDim >= 1);

  final double roiFraction;
  final int maxRoiSize;
  final int coarseTargetMaxDim;

  /// Fraction of pixels outside [11, 244] required to latch an Android YUV420
  /// stream as full-range in [YuvRangeMode.auto] mode (guards against isolated
  /// hot/dead pixels).
  final double outOfRangeLatchRatio;

  final YuvRangeMode defaultYuvRangeMode;

  bool _latchedFullRange = false;

  /// Whether [YuvRangeMode.auto] has observed full-range YUV pixels in this session.
  bool get isLatchedFullRange => _latchedFullRange;

  /// Resets auto range detection (call when re-initializing or switching cameras).
  void resetRangeDetection() {
    _latchedFullRange = false;
  }

  /// Studio-swing [16, 235] → full-range [0, 255] lookup table.
  static final Uint8List limitedRangeLut = Uint8List.fromList(
    List<int>.generate(256, (y) {
      if (y <= 16) return 0;
      if (y >= 235) return 255;
      return ((y - 16) * 255 + 109) ~/ 219;
    }),
  );

  /// Extracts centered 1:1 square ROI + strided coarse full-frame luma from an
  /// Android YUV420/NV21 luminance plane (`image.planes[0]`).
  LumaFrame extractFromYuv420({
    required Uint8List yBytes,
    required int width,
    required int height,
    required int bytesPerRow,
    int bytesPerPixel = 1,
    YuvRangeMode? rangeModeOverride,
  }) {
    if (width <= 0 || height <= 0) {
      throw ArgumentError('Invalid dimensions: ${width}x$height');
    }
    if (bytesPerPixel <= 0) {
      throw ArgumentError('bytesPerPixel must be positive: $bytesPerPixel');
    }
    final minRowBytes = (width - 1) * bytesPerPixel + 1;
    if (bytesPerRow < minRowBytes) {
      throw ArgumentError(
        'bytesPerRow ($bytesPerRow) is smaller than required row span ($minRowBytes).',
      );
    }
    final minLength = (height - 1) * bytesPerRow + minRowBytes;
    if (yBytes.length < minLength) {
      throw ArgumentError(
        'yBytes length (${yBytes.length}) is smaller than required ($minLength).',
      );
    }

    final mode = rangeModeOverride ?? defaultYuvRangeMode;

    // 1. Strided coarse pass first so auto-range detection sees the current frame.
    final step = _computeCoarseStep(width, height);
    final coarseWidth = ((width - 1) ~/ step) + 1;
    final coarseHeight = ((height - 1) ~/ step) + 1;
    final coarseLuma = Uint8List(coarseWidth * coarseHeight);

    var rawMin = 255;
    var rawMax = 0;
    var outOfStudioCount = 0;
    var dst = 0;

    for (var y = 0; y < height; y += step) {
      final rowOffset = y * bytesPerRow;
      for (var x = 0; x < width; x += step) {
        final raw = yBytes[rowOffset + x * bytesPerPixel];
        coarseLuma[dst++] = raw;
        if (raw < rawMin) rawMin = raw;
        if (raw > rawMax) rawMax = raw;
        if (raw <= 10 || raw >= 245) {
          outOfStudioCount++;
        }
      }
    }

    final bool useLimitedLut;
    switch (mode) {
      case YuvRangeMode.limited:
        useLimitedLut = true;
      case YuvRangeMode.full:
        useLimitedLut = false;
      case YuvRangeMode.auto:
        if (!_latchedFullRange &&
            coarseLuma.isNotEmpty &&
            (outOfStudioCount / coarseLuma.length) >= outOfRangeLatchRatio) {
          _latchedFullRange = true;
        }
        useLimitedLut = !_latchedFullRange;
    }

    final lut = limitedRangeLut;
    if (useLimitedLut) {
      for (var i = 0; i < coarseLuma.length; i++) {
        coarseLuma[i] = lut[coarseLuma[i]];
      }
    }

    // 2. Centered 1:1 native-resolution square ROI (invariant to 90°/270° rotation).
    final roiSize = _computeRoiSize(width, height);
    final startX = (width - roiSize) >> 1;
    final startY = (height - roiSize) >> 1;
    final roiLuma = Uint8List(roiSize * roiSize);

    var roiDst = 0;
    if (useLimitedLut) {
      if (bytesPerPixel == 1) {
        for (var y = 0; y < roiSize; y++) {
          var src = (startY + y) * bytesPerRow + startX;
          for (var x = 0; x < roiSize; x++) {
            roiLuma[roiDst++] = lut[yBytes[src++]];
          }
        }
      } else {
        for (var y = 0; y < roiSize; y++) {
          var src = (startY + y) * bytesPerRow + startX * bytesPerPixel;
          for (var x = 0; x < roiSize; x++) {
            roiLuma[roiDst++] = lut[yBytes[src]];
            src += bytesPerPixel;
          }
        }
      }
    } else {
      if (bytesPerPixel == 1) {
        for (var y = 0; y < roiSize; y++) {
          final srcStart = (startY + y) * bytesPerRow + startX;
          roiLuma.setRange(roiDst, roiDst + roiSize, yBytes, srcStart);
          roiDst += roiSize;
        }
      } else {
        for (var y = 0; y < roiSize; y++) {
          var src = (startY + y) * bytesPerRow + startX * bytesPerPixel;
          for (var x = 0; x < roiSize; x++) {
            roiLuma[roiDst++] = yBytes[src];
            src += bytesPerPixel;
          }
        }
      }
    }

    return LumaFrame(
      roiLuma: roiLuma,
      roiWidth: roiSize,
      roiHeight: roiSize,
      coarseLuma: coarseLuma,
      coarseWidth: coarseWidth,
      coarseHeight: coarseHeight,
      sourceWidth: width,
      sourceHeight: height,
      rawMinY: rawMin,
      rawMaxY: rawMax,
      usedLimitedRangeLut: useLimitedLut,
    );
  }

  /// Extracts centered 1:1 square ROI + strided coarse full-frame luma from an
  /// iOS BGRA8888 buffer (`image.planes[0]`, byte order B, G, R, A).
  LumaFrame extractFromBgra8888({
    required Uint8List bgraBytes,
    required int width,
    required int height,
    required int bytesPerRow,
  }) {
    if (width <= 0 || height <= 0) {
      throw ArgumentError('Invalid dimensions: ${width}x$height');
    }
    final minRowBytes = width * 4;
    if (bytesPerRow < minRowBytes) {
      throw ArgumentError(
        'bytesPerRow ($bytesPerRow) is smaller than width * 4 ($minRowBytes).',
      );
    }
    final minLength = (height - 1) * bytesPerRow + minRowBytes;
    if (bgraBytes.length < minLength) {
      throw ArgumentError(
        'bgraBytes length (${bgraBytes.length}) is smaller than required ($minLength).',
      );
    }

    // 1. Strided coarse pass.
    final step = _computeCoarseStep(width, height);
    final coarseWidth = ((width - 1) ~/ step) + 1;
    final coarseHeight = ((height - 1) ~/ step) + 1;
    final coarseLuma = Uint8List(coarseWidth * coarseHeight);

    var rawMin = 255;
    var rawMax = 0;
    var dst = 0;

    for (var y = 0; y < height; y += step) {
      final rowOffset = y * bytesPerRow;
      for (var x = 0; x < width; x += step) {
        final offset = rowOffset + (x << 2);
        final b = bgraBytes[offset];
        final g = bgraBytes[offset + 1];
        final r = bgraBytes[offset + 2];
        // Rec. 709 integer luminance: (0.2126 R + 0.7152 G + 0.0722 B).
        final luma = (54 * r + 183 * g + 19 * b + 128) >> 8;
        coarseLuma[dst++] = luma;
        if (luma < rawMin) rawMin = luma;
        if (luma > rawMax) rawMax = luma;
      }
    }

    // 2. Centered 1:1 square ROI.
    final roiSize = _computeRoiSize(width, height);
    final startX = (width - roiSize) >> 1;
    final startY = (height - roiSize) >> 1;
    final roiLuma = Uint8List(roiSize * roiSize);

    var roiDst = 0;
    for (var y = 0; y < roiSize; y++) {
      var offset = (startY + y) * bytesPerRow + (startX << 2);
      for (var x = 0; x < roiSize; x++) {
        final b = bgraBytes[offset];
        final g = bgraBytes[offset + 1];
        final r = bgraBytes[offset + 2];
        roiLuma[roiDst++] = (54 * r + 183 * g + 19 * b + 128) >> 8;
        offset += 4;
      }
    }

    return LumaFrame(
      roiLuma: roiLuma,
      roiWidth: roiSize,
      roiHeight: roiSize,
      coarseLuma: coarseLuma,
      coarseWidth: coarseWidth,
      coarseHeight: coarseHeight,
      sourceWidth: width,
      sourceHeight: height,
      rawMinY: rawMin,
      rawMaxY: rawMax,
      usedLimitedRangeLut: false,
    );
  }

  int _computeCoarseStep(int width, int height) {
    final maxDim = math.max(width, height);
    return math.max(1, maxDim ~/ coarseTargetMaxDim);
  }

  int _computeRoiSize(int width, int height) {
    final minDim = math.min(width, height);
    final desired = (minDim * roiFraction).round();
    final clamped =
        desired.clamp(math.min(3, minDim), math.min(maxRoiSize, minDim));
    return clamped.toInt();
  }
}
