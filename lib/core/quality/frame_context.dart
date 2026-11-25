import 'dart:math' as math;
import 'dart:typed_data';

import 'quality_models.dart';

/// Shared per-frame evaluation context with lazy, cached math metrics.
///
/// Rules read metrics from [FrameContext] rather than recomputing histograms
/// or convolutions, keeping new rules cheap to add without editing worker code.
class FrameContext {
  FrameContext({
    required this.frame,
    required this.tilt,
    required this.timestampMs,
  });

  final LumaFrame frame;
  final TiltSnapshot tilt;
  final int timestampMs;

  Int32List? _roiHistogram;
  double? _roiMeanLuma;
  double? _roiLaplacianVariance;
  double? _normalizedSharpness;

  /// 256-bin histogram of the centered 1:1 ROI luma patch.
  Int32List get roiHistogram {
    _ensureRoiHistogram();
    return _roiHistogram!;
  }

  /// Mean canonical luma [0, 255] of the centered 1:1 ROI.
  double get roiMeanLuma {
    _ensureRoiHistogram();
    return _roiMeanLuma!;
  }

  /// Fraction [0.0, 1.0] of centered ROI pixels with luma >= [lumaThreshold].
  double roiFractionAtOrAbove(int lumaThreshold) {
    final total = frame.roiLuma.length;
    if (total == 0) return 0.0;
    final hist = roiHistogram;
    final start = lumaThreshold.clamp(0, 255);
    var count = 0;
    for (var i = start; i < 256; i++) {
      count += hist[i];
    }
    return count / total;
  }

  /// Raw 4-neighbor discrete Laplacian variance on the 1:1 ROI interior.
  double get roiLaplacianVariance {
    if (_roiLaplacianVariance != null) return _roiLaplacianVariance!;

    final w = frame.roiWidth;
    final h = frame.roiHeight;
    final roi = frame.roiLuma;

    if (w < 3 || h < 3 || roi.length < w * h) {
      _roiLaplacianVariance = 0.0;
      return 0.0;
    }

    var sum = 0;
    var sumSq = 0;
    final interiorW = w - 2;
    final interiorH = h - 2;
    final count = interiorW * interiorH;

    for (var y = 1; y < h - 1; y++) {
      final rowStart = y * w;
      for (var x = 1; x < w - 1; x++) {
        final idx = rowStart + x;
        final lap = roi[idx - 1] +
            roi[idx + 1] +
            roi[idx - w] +
            roi[idx + w] -
            (roi[idx] << 2);
        sum += lap;
        sumSq += lap * lap;
      }
    }

    final mean = sum / count;
    final variance = (sumSq / count) - (mean * mean);
    _roiLaplacianVariance = variance > 0.0 ? variance : 0.0;
    return _roiLaplacianVariance!;
  }

  /// Brightness-normalized Laplacian variance.
  ///
  /// Raw Laplacian variance scales with mean brightness squared. Normalizing
  /// relative to mid-gray (128) with a safe dark floor (32) keeps thresholds
  /// consistent between dim carved basalt inscriptions and bright metallic coins.
  double get normalizedSharpness {
    if (_normalizedSharpness != null) return _normalizedSharpness!;
    final effectiveMean = math.max(roiMeanLuma, 32.0);
    final gain = 128.0 / effectiveMean;
    _normalizedSharpness = roiLaplacianVariance * gain * gain;
    return _normalizedSharpness!;
  }

  void _ensureRoiHistogram() {
    if (_roiHistogram != null) return;
    final hist = Int32List(256);
    final roi = frame.roiLuma;
    var sum = 0;
    for (var i = 0; i < roi.length; i++) {
      final v = roi[i];
      hist[v]++;
      sum += v;
    }
    _roiHistogram = hist;
    _roiMeanLuma = roi.isEmpty ? 0.0 : sum / roi.length;
  }
}
