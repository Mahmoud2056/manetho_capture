import 'dart:async';

import 'package:flutter/material.dart';

import '../../core/camera/camera_session_controller.dart';
import '../../core/quality/quality.dart';
import 'captured_preview_screen.dart';
import 'widgets/alignment_reticle.dart';
import 'widgets/debug_calibration_hud.dart';
import 'widgets/guidance_banner.dart';

class CaptureScreen extends StatefulWidget {
  const CaptureScreen({super.key});

  @override
  State<CaptureScreen> createState() => _CaptureScreenState();
}

class _CaptureScreenState extends State<CaptureScreen>
    with WidgetsBindingObserver {
  late final CameraSessionController _session;

  bool _showDebugHud = false;
  Offset? _focusTapNormalized;
  Timer? _focusRingTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _session = CameraSessionController(initialMode: CaptureMode.flat);
    unawaited(_session.initialize());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    unawaited(_session.handleLifecycleState(state));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _focusRingTimer?.cancel();
    unawaited(_session.dispose());
    super.dispose();
  }

  Future<void> _onTapPreview(TapDownDetails details, BoxConstraints box) async {
    if (box.maxWidth <= 0 || box.maxHeight <= 0) return;
    final normalized = Offset(
      (details.localPosition.dx / box.maxWidth).clamp(0.0, 1.0),
      (details.localPosition.dy / box.maxHeight).clamp(0.0, 1.0),
    );

    setState(() => _focusTapNormalized = normalized);
    _focusRingTimer?.cancel();
    _focusRingTimer = Timer(const Duration(milliseconds: 900), () {
      if (mounted) {
        setState(() => _focusTapNormalized = null);
      }
    });

    await _session.focusAt(normalized);
  }

  Future<void> _onCapturePressed() async {
    final artifact = await _session.capture();
    if (!mounted) return;
    if (artifact == null) {
      final err = _session.errorMessage.value;
      if (err != null && err.isNotEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(err)),
        );
      }
      return;
    }

    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => CapturedPreviewScreen(artifact: artifact),
      ),
    );

    if (mounted) {
      await _session.resumeAfterPreview();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      body: ValueListenableBuilder<CameraSessionState>(
        valueListenable: _session.state,
        builder: (context, sessionState, _) {
          return Stack(
            fit: StackFit.expand,
            children: [
              // 1. Uncropped portrait Texture preview + pixel-aligned ROI reticle.
              _buildCameraViewport(sessionState),

              // 2. Single top guidance pill.
              Positioned(
                top: 0,
                left: 16,
                right: 16,
                child: SafeArea(
                  bottom: false,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 10),
                    child: Center(
                      child: ListenableBuilder(
                        listenable: Listenable.merge(<Listenable>[
                          _session.evaluation,
                          _session.tiltTracker.sensorUnavailable,
                        ]),
                        builder: (context, _) {
                          return GuidanceBanner(
                            evaluation: _session.evaluation.value,
                            sensorUnavailable:
                                _session.tiltTracker.sensorUnavailable.value,
                            isCapturing:
                                sessionState == CameraSessionState.capturing,
                          );
                        },
                      ),
                    ),
                  ),
                ),
              ),

              // 3. Bottom controls + optional Debug Calibration HUD.
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: SafeArea(
                  top: false,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (_showDebugHud)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 10),
                          child: ListenableBuilder(
                            listenable: Listenable.merge(<Listenable>[
                              _session.evaluation,
                              _session.previewFps,
                              _session.analysisFps,
                              _session.configNotifier,
                              _session.tiltTracker.snapshot,
                            ]),
                            builder: (context, _) {
                              return DebugCalibrationHud(
                                evaluation: _session.evaluation.value,
                                previewFps: _session.previewFps.value,
                                analysisFps: _session.analysisFps.value,
                                captureMode: _session.captureMode,
                                config: _session.configNotifier.value,
                                onConfigChanged: _session.updateConfig,
                              );
                            },
                          ),
                        ),
                      _buildBottomBar(sessionState),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildCameraViewport(CameraSessionState sessionState) {
    if (sessionState == CameraSessionState.error) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.videocam_off, color: Colors.white54, size: 48),
              const SizedBox(height: 12),
              Text(
                _session.errorMessage.value ?? 'Camera unavailable.',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white, fontSize: 15),
              ),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: _session.initialize,
                child: const Text('Retry'),
              ),
            ],
          ),
        ),
      );
    }

    if (sessionState == CameraSessionState.captured) {
      return const SizedBox.shrink();
    }

    final info = _session.sessionInfo.value;
    if (info == null ||
        sessionState == CameraSessionState.uninitialized ||
        sessionState == CameraSessionState.initializing) {
      return const Center(
        child: CircularProgressIndicator(color: Colors.white),
      );
    }

    // AspectRatio matches the native upright portrait aspect ratio so the
    // centered square ROI reticle aligns 1:1 with the analyzed sensor patch.
    return Center(
      child: AspectRatio(
        aspectRatio: info.previewAspectRatio,
        child: LayoutBuilder(
          builder: (context, constraints) {
            return Stack(
              fit: StackFit.expand,
              children: [
                RotatedBox(
                  quarterTurns: info.previewQuarterTurns,
                  child: Texture(textureId: info.textureId),
                ),
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTapDown: (d) => _onTapPreview(d, constraints),
                ),
                ListenableBuilder(
                  listenable: Listenable.merge(<Listenable>[
                    _session.roiSideFraction,
                    _session.tiltTracker.snapshot,
                    _session.evaluation,
                    _session.configNotifier,
                  ]),
                  builder: (context, _) {
                    return AlignmentReticle(
                      roiSideFraction: _session.roiSideFraction.value,
                      tilt: _session.tiltTracker.snapshot.value,
                      maxTiltDegrees:
                          _session.configNotifier.value.thresholds.maxTiltDegrees,
                      evaluation: _session.evaluation.value,
                      focusTapNormalized: _focusTapNormalized,
                    );
                  },
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  Widget _buildBottomBar(CameraSessionState sessionState) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
      color: const Color(0xB3000000),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          // Wall / Flat mode toggle.
          ValueListenableBuilder<TiltSnapshot>(
            valueListenable: _session.tiltTracker.snapshot,
            builder: (context, tiltSnap, _) {
              return _ModeToggle(
                mode: tiltSnap.mode,
                onChanged: _session.setCaptureMode,
              );
            },
          ),

          // Hard-blocked Capture button (enabled ONLY when all rules pass).
          ValueListenableBuilder<QualityEvaluation?>(
            valueListenable: _session.evaluation,
            builder: (context, eval, _) {
              final canCapture =
                  sessionState == CameraSessionState.streaming &&
                      eval != null &&
                      eval.canCapture;
              final isCapturing = sessionState == CameraSessionState.capturing;
              final progress = eval == null || !eval.allRulesPassedRaw
                  ? 0.0
                  : (eval.consecutivePassFrames / eval.requiredPassFrames)
                      .clamp(0.0, 1.0);

              return _ShutterButton(
                enabled: canCapture,
                isCapturing: isCapturing,
                stabilityProgress: progress,
                onPressed: canCapture ? _onCapturePressed : null,
              );
            },
          ),

          // Debug Calibration HUD toggle.
          IconButton(
            tooltip: 'Debug Calibration HUD',
            onPressed: () => setState(() => _showDebugHud = !_showDebugHud),
            style: IconButton.styleFrom(
              backgroundColor: _showDebugHud
                  ? const Color(0xFF2563EB)
                  : Colors.white.withValues(alpha: 0.14),
              foregroundColor: Colors.white,
              fixedSize: const Size(48, 48),
            ),
            icon: const Icon(Icons.tune),
          ),
        ],
      ),
    );
  }
}

class _ModeToggle extends StatelessWidget {
  const _ModeToggle({
    required this.mode,
    required this.onChanged,
  });

  final CaptureMode mode;
  final ValueChanged<CaptureMode> onChanged;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(22),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _ModeChip(
            label: 'Wall',
            selected: mode == CaptureMode.wall,
            onTap: () => onChanged(CaptureMode.wall),
          ),
          _ModeChip(
            label: 'Flat',
            selected: mode == CaptureMode.flat,
            onTap: () => onChanged(CaptureMode.flat),
          ),
        ],
      ),
    );
  }
}

class _ModeChip extends StatelessWidget {
  const _ModeChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 7),
        decoration: BoxDecoration(
          color: selected ? Colors.white : Colors.transparent,
          borderRadius: BorderRadius.circular(18),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: selected ? Colors.black : Colors.white70,
            fontSize: 12.5,
            fontWeight: FontWeight.w700,
          ),
        ),
      ),
    );
  }
}

class _ShutterButton extends StatelessWidget {
  const _ShutterButton({
    required this.enabled,
    required this.isCapturing,
    required this.stabilityProgress,
    required this.onPressed,
  });

  final bool enabled;
  final bool isCapturing;
  final double stabilityProgress;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final ringColor = enabled
        ? const Color(0xFF22C55E)
        : (stabilityProgress > 0
            ? const Color(0xFFF59E0B)
            : Colors.white38);

    return Semantics(
      button: true,
      enabled: enabled,
      label: enabled ? 'Capture photo' : 'Capture locked until quality checks pass',
      child: GestureDetector(
        onTap: onPressed,
        child: SizedBox(
          width: 74,
          height: 74,
          child: Stack(
            alignment: Alignment.center,
            children: [
              SizedBox(
                width: 74,
                height: 74,
                child: CircularProgressIndicator(
                  value: isCapturing ? null : (enabled ? 1.0 : stabilityProgress),
                  strokeWidth: 4,
                  backgroundColor: Colors.white24,
                  valueColor: AlwaysStoppedAnimation<Color>(ringColor),
                ),
              ),
              AnimatedContainer(
                duration: const Duration(milliseconds: 140),
                width: 58,
                height: 58,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: enabled ? Colors.white : Colors.white24,
                ),
                child: Icon(
                  enabled ? Icons.camera_alt : Icons.lock_outline,
                  color: enabled ? Colors.black : Colors.white54,
                  size: 26,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
