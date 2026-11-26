import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:manetho_capture/core/camera/captured_artifact.dart';
import 'package:manetho_capture/core/camera/native_camera_models.dart';
import 'package:manetho_capture/core/quality/quality.dart';
import 'package:manetho_capture/features/capture/captured_preview_screen.dart';
import 'package:manetho_capture/features/capture/widgets/alignment_reticle.dart';
import 'package:manetho_capture/features/capture/widgets/debug_calibration_hud.dart';
import 'package:manetho_capture/features/capture/widgets/guidance_banner.dart';

QualityEvaluation _sampleEvaluation({
  bool canCapture = false,
  bool allPassedRaw = false,
  RuleResult? primaryFailure,
}) {
  return QualityEvaluation(
    canCapture: canCapture,
    allRulesPassedRaw: allPassedRaw,
    consecutivePassFrames: canCapture ? 3 : (allPassedRaw ? 1 : 0),
    requiredPassFrames: 3,
    results: const <RuleResult>[
      RuleResult(
        ruleId: GlareRule.ruleId,
        displayName: 'Glare',
        passed: true,
        metricValue: 0.03,
        threshold: 0.08,
        formattedMetric: '3.0%',
        guidance: '',
      ),
      RuleResult(
        ruleId: TooDarkRule.ruleId,
        displayName: 'Brightness',
        passed: true,
        metricValue: 112.0,
        threshold: 55.0,
        formattedMetric: '112 / 255',
        guidance: '',
      ),
      RuleResult(
        ruleId: TiltRule.ruleId,
        displayName: 'Tilt',
        passed: true,
        metricValue: 2.4,
        threshold: 8.0,
        formattedMetric: '2.4°',
        guidance: '',
      ),
      RuleResult(
        ruleId: BlurryRule.ruleId,
        displayName: 'Sharpness',
        passed: true,
        metricValue: 145.0,
        threshold: 80.0,
        formattedMetric: '145',
        guidance: '',
      ),
    ],
    primaryFailure: primaryFailure,
    analysisTimeUs: 1450,
    rawMinY: 16,
    rawMaxY: 235,
    usedLimitedRangeLut: true,
    roiMeanLuma: 112.0,
    clippedHighlightRatio: 0.03,
    rawSharpness: 111.0,
    normalizedSharpness: 145.0,
    tiltDegrees: 2.4,
  );
}

void main() {
  testWidgets('GuidanceBanner renders primary failure, stabilizing, ready, and sensor fallback', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              GuidanceBanner(
                evaluation: _sampleEvaluation(
                  primaryFailure: const RuleResult(
                    ruleId: GlareRule.ruleId,
                    displayName: 'Glare',
                    passed: false,
                    metricValue: 0.14,
                    threshold: 0.08,
                    formattedMetric: '14.0%',
                    guidance: 'Too much glare — angle away from light',
                  ),
                ),
                sensorUnavailable: false,
                isCapturing: false,
              ),
              GuidanceBanner(
                evaluation: _sampleEvaluation(canCapture: false, allPassedRaw: true),
                sensorUnavailable: false,
                isCapturing: false,
              ),
              GuidanceBanner(
                evaluation: _sampleEvaluation(canCapture: true, allPassedRaw: true),
                sensorUnavailable: false,
                isCapturing: false,
              ),
              const GuidanceBanner(
                evaluation: null,
                sensorUnavailable: true,
                isCapturing: false,
              ),
            ],
          ),
        ),
      ),
    );

    expect(find.text('Too much glare — angle away from light'), findsOneWidget);
    expect(find.text('Hold steady (1/3)'), findsOneWidget);
    expect(find.text('Ready to capture'), findsOneWidget);
    expect(find.text('Level sensor unavailable'), findsOneWidget);
  });

  testWidgets('DebugCalibrationHud displays Preview FPS, Analysis FPS, Luma + Sharpness, and live sliders', (tester) async {
    var config = const QualityGateConfig();

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              return DebugCalibrationHud(
                evaluation: _sampleEvaluation(canCapture: true, allPassedRaw: true),
                previewFps: 29.8,
                analysisFps: 5.5,
                captureMode: CaptureMode.flat,
                config: config,
                onConfigChanged: (next) => setState(() => config = next),
              );
            },
          ),
        ),
      ),
    );

    expect(find.text('LUT 16-235'), findsOneWidget);
    expect(find.textContaining('Preview FPS: 29.8', findRichText: true), findsOneWidget);
    expect(find.textContaining('Analysis FPS: 5.5', findRichText: true), findsOneWidget);
    expect(find.textContaining('Luma: 112.0', findRichText: true), findsOneWidget);
    expect(find.textContaining('RawSharp: 111.0', findRichText: true), findsOneWidget);
    expect(find.textContaining('NormSharp: 145.0', findRichText: true), findsOneWidget);
    expect(find.text('8%'), findsOneWidget); // Default Max Glare slider = 8%

    final sliders = find.byType(Slider);
    expect(sliders, findsNWidgets(4));
    await tester.drag(sliders.first, const Offset(80, 0));
    await tester.pumpAndSettle();
    expect(config.thresholds.maxGlareRatio, greaterThan(0.08));

    await tester.tap(find.text('Reset'));
    await tester.pumpAndSettle();
    expect(config.thresholds.maxGlareRatio, 0.08);
  });

  testWidgets('CapturedPreviewScreen displays exact saved WxH, MP, file size, and capture time', (tester) async {
    final artifact = CapturedArtifact(
      photo: const NativeCapturedPhoto(
        path: '/tmp/nonexistent_test_photo.jpg',
        width: 3024,
        height: 4032,
        fileSizeBytes: 2841920,
        captureTimeMs: 215,
      ),
      evaluation: _sampleEvaluation(canCapture: true, allPassedRaw: true),
      mode: CaptureMode.flat,
      capturedAt: DateTime(2026, 11, 26),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: CapturedPreviewScreen(artifact: artifact),
      ),
    );

    expect(find.text('Photo: 3024×4032 (12.2 MP)'), findsOneWidget);
    expect(find.text('Size: 2.71 MB'), findsOneWidget);
    expect(find.text('Capture: 215ms'), findsOneWidget);
    expect(find.text('Retake'), findsOneWidget);
  });

  testWidgets('AlignmentReticle paints without layout errors across preview sizes', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(
            child: AspectRatio(
              aspectRatio: 3 / 4,
              child: AlignmentReticle(
                roiSideFraction: 0.5,
                tilt: const TiltSnapshot(
                  mode: CaptureMode.flat,
                  tiltDegrees: 3.0,
                  levelX: 0.05,
                  levelY: -0.02,
                ),
                maxTiltDegrees: 8.0,
                evaluation: _sampleEvaluation(canCapture: true, allPassedRaw: true),
                focusTapNormalized: const Offset(0.5, 0.5),
              ),
            ),
          ),
        ),
      ),
    );

    expect(find.byType(AlignmentReticle), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
