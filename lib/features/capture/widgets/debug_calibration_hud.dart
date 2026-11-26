import 'package:flutter/material.dart';

import '../../../core/quality/quality.dart';

/// Live field-calibration overlay showing camera stream FPS, isolate timing,
/// raw Y range / studio-swing LUT status, side-by-side luma + raw/normalized
/// sharpness, per-rule status, and live threshold sliders.
class DebugCalibrationHud extends StatelessWidget {
  const DebugCalibrationHud({
    super.key,
    required this.evaluation,
    required this.previewFps,
    required this.analysisFps,
    required this.captureMode,
    required this.config,
    required this.onConfigChanged,
  });

  final QualityEvaluation? evaluation;
  final double previewFps;
  final double analysisFps;
  final CaptureMode captureMode;
  final QualityGateConfig config;
  final ValueChanged<QualityGateConfig> onConfigChanged;

  static const TextStyle _monoStyle = TextStyle(
    fontFamily: 'monospace',
    fontSize: 11.5,
    color: Colors.white,
    fontFeatures: <FontFeature>[FontFeature.tabularFigures()],
  );

  @override
  Widget build(BuildContext context) {
    final thresholds = config.thresholds;
    final eval = evaluation;

    return ConstrainedBox(
      constraints: const BoxConstraints(maxHeight: 330),
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 12),
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
        decoration: BoxDecoration(
          color: const Color(0xD90B0F19),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: Colors.white24),
        ),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  const Text(
                    'DEBUG CALIBRATION',
                    style: TextStyle(
                      color: Color(0xFF93C5FD),
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 0.8,
                    ),
                  ),
                  const Spacer(),
                  if (eval != null)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: eval.usedLimitedRangeLut
                            ? const Color(0xFF1D4ED8)
                            : const Color(0xFF374151),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        eval.usedLimitedRangeLut ? 'LUT 16-235' : 'FULL 0-255',
                        style: const TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w600,
                          color: Colors.white,
                        ),
                      ),
                    ),
                  const SizedBox(width: 8),
                  GestureDetector(
                    onTap: () => onConfigChanged(const QualityGateConfig()),
                    child: const Text(
                      'Reset',
                      style: TextStyle(
                        color: Color(0xFFFBBF24),
                        fontSize: 11.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 12,
                runSpacing: 4,
                children: [
                  _MetricText(
                    label: 'Preview FPS',
                    value: previewFps.toStringAsFixed(1),
                  ),
                  _MetricText(
                    label: 'Analysis FPS',
                    value: analysisFps.toStringAsFixed(1),
                  ),
                  _MetricText(
                    label: 'Eval',
                    value: eval == null
                        ? '--'
                        : '${(eval.analysisTimeUs / 1000.0).toStringAsFixed(2)}ms',
                  ),
                  _MetricText(
                    label: 'RawY',
                    value:
                        eval == null ? '--' : '${eval.rawMinY}..${eval.rawMaxY}',
                  ),
                  _MetricText(
                    label: 'Mode',
                    value: captureMode == CaptureMode.flat ? 'FLAT' : 'WALL',
                  ),
                ],
              ),
              const SizedBox(height: 4),
              // Side-by-side Luma + Raw/Normalized Sharpness + Glare + Tilt
              // for checking low-light ISO noise amplification on real hardware.
              Wrap(
                spacing: 12,
                runSpacing: 4,
                children: [
                  _MetricText(
                    label: 'Luma',
                    value:
                        eval == null ? '--' : eval.roiMeanLuma.toStringAsFixed(1),
                  ),
                  _MetricText(
                    label: 'RawSharp',
                    value: eval == null
                        ? '--'
                        : eval.rawSharpness.toStringAsFixed(1),
                  ),
                  _MetricText(
                    label: 'NormSharp',
                    value: eval == null
                        ? '--'
                        : eval.normalizedSharpness.toStringAsFixed(1),
                  ),
                  _MetricText(
                    label: 'Glare',
                    value: eval == null
                        ? '--'
                        : '${(eval.clippedHighlightRatio * 100).toStringAsFixed(1)}%',
                  ),
                  _MetricText(
                    label: 'Tilt',
                    value: eval == null
                        ? '--'
                        : '${eval.tiltDegrees.toStringAsFixed(1)}°',
                  ),
                ],
              ),
              if (eval != null) ...[
                const SizedBox(height: 6),
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  children: eval.results
                      .map((r) => _RuleChip(result: r))
                      .toList(growable: false),
                ),
              ],
              const Divider(color: Colors.white24, height: 14),
              _ThresholdSlider(
                label: 'Max Glare',
                valueText: '${(thresholds.maxGlareRatio * 100).toStringAsFixed(0)}%',
                value: (thresholds.maxGlareRatio * 100).clamp(1.0, 25.0),
                min: 1.0,
                max: 25.0,
                divisions: 24,
                onChanged: (v) => onConfigChanged(
                  config.copyWith(
                    thresholds: thresholds.copyWith(maxGlareRatio: v / 100.0),
                  ),
                ),
              ),
              _ThresholdSlider(
                label: 'Min Luma',
                valueText: thresholds.minMeanLuma.toStringAsFixed(0),
                value: thresholds.minMeanLuma.clamp(15.0, 140.0),
                min: 15.0,
                max: 140.0,
                divisions: 25,
                onChanged: (v) => onConfigChanged(
                  config.copyWith(
                    thresholds: thresholds.copyWith(minMeanLuma: v),
                  ),
                ),
              ),
              _ThresholdSlider(
                label: 'Max Tilt',
                valueText: '${thresholds.maxTiltDegrees.toStringAsFixed(0)}°',
                value: thresholds.maxTiltDegrees.clamp(2.0, 25.0),
                min: 2.0,
                max: 25.0,
                divisions: 23,
                onChanged: (v) => onConfigChanged(
                  config.copyWith(
                    thresholds: thresholds.copyWith(maxTiltDegrees: v),
                  ),
                ),
              ),
              _ThresholdSlider(
                label: 'Min Sharp',
                valueText: thresholds.minSharpness.toStringAsFixed(0),
                value: thresholds.minSharpness.clamp(10.0, 300.0),
                min: 10.0,
                max: 300.0,
                divisions: 29,
                onChanged: (v) => onConfigChanged(
                  config.copyWith(
                    thresholds: thresholds.copyWith(minSharpness: v),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _MetricText extends StatelessWidget {
  const _MetricText({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return RichText(
      text: TextSpan(
        style: DebugCalibrationHud._monoStyle,
        children: [
          TextSpan(
            text: '$label: ',
            style: const TextStyle(color: Color(0xFF9CA3AF)),
          ),
          TextSpan(
            text: value,
            style: const TextStyle(fontWeight: FontWeight.w600),
          ),
        ],
      ),
    );
  }
}

class _RuleChip extends StatelessWidget {
  const _RuleChip({required this.result});

  final RuleResult result;

  @override
  Widget build(BuildContext context) {
    final color =
        result.passed ? const Color(0xFF22C55E) : const Color(0xFFEF4444);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.16),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.65)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 6,
            height: 6,
            decoration: BoxDecoration(color: color, shape: BoxShape.circle),
          ),
          const SizedBox(width: 4),
          Text(
            '${result.displayName} ${result.formattedMetric}',
            style: const TextStyle(
              color: Colors.white,
              fontSize: 10.5,
              fontWeight: FontWeight.w500,
            ),
          ),
        ],
      ),
    );
  }
}

class _ThresholdSlider extends StatelessWidget {
  const _ThresholdSlider({
    required this.label,
    required this.valueText,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.onChanged,
  });

  final String label;
  final String valueText;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 30,
      child: Row(
        children: [
          SizedBox(
            width: 68,
            child: Text(
              label,
              style: const TextStyle(color: Color(0xFFD1D5DB), fontSize: 11),
            ),
          ),
          Expanded(
            child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                trackHeight: 2.5,
                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
                overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
                activeTrackColor: const Color(0xFF60A5FA),
                inactiveTrackColor: Colors.white24,
                thumbColor: Colors.white,
              ),
              child: Slider(
                value: value,
                min: min,
                max: max,
                divisions: divisions,
                onChanged: onChanged,
              ),
            ),
          ),
          SizedBox(
            width: 38,
            child: Text(
              valueText,
              textAlign: TextAlign.end,
              style: DebugCalibrationHud._monoStyle,
            ),
          ),
        ],
      ),
    );
  }
}
