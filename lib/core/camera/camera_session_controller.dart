import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../quality/quality.dart';
import '../sensors/tilt_tracker.dart';
import 'captured_artifact.dart';
import 'native_camera_client.dart';
import 'native_camera_models.dart';

enum CameraSessionState {
  uninitialized,
  initializing,
  streaming,
  capturing,
  captured,
  error,
}

/// Owns the dual-resolution native camera session (CameraX on Android,
/// AVFoundation on iOS), routing throttled low-res frames to the pure-Dart
/// quality isolate while capturing full-res stills concurrently without
/// stopping or restarting the camera session.
class CameraSessionController {
  CameraSessionController({
    QualityGateConfig initialConfig = const QualityGateConfig(),
    CaptureMode initialMode = CaptureMode.flat,
    this.analysisIntervalMs = 180,
    this.targetAnalysisMaxDim = 640,
    NativeCameraClient? client,
    LumaExtractor? lumaExtractor,
    TiltTracker? tiltTracker,
    QualityAnalysisWorker? worker,
  })  : _config = initialConfig,
        _client = client ?? NativeCameraClient(),
        _extractor = lumaExtractor ?? LumaExtractor(),
        _tiltTracker = tiltTracker ?? TiltTracker(initialMode: initialMode),
        _worker = worker ?? QualityAnalysisWorker();

  /// Minimum interval between native analysis frame dispatches (~5.5 Hz at 180 ms).
  final int analysisIntervalMs;

  /// Target long-edge dimension for low-res analysis frames.
  final int targetAnalysisMaxDim;

  final NativeCameraClient _client;
  final LumaExtractor _extractor;
  final TiltTracker _tiltTracker;
  final QualityAnalysisWorker _worker;

  QualityGateConfig _config;
  StreamSubscription<NativeFramePacket>? _frameSubscription;

  final ValueNotifier<CameraSessionState> state =
      ValueNotifier<CameraSessionState>(CameraSessionState.uninitialized);
  final ValueNotifier<NativeCameraSessionInfo?> sessionInfo =
      ValueNotifier<NativeCameraSessionInfo?>(null);
  final ValueNotifier<QualityEvaluation?> evaluation =
      ValueNotifier<QualityEvaluation?>(null);

  /// True native camera preview frame rate (~24–30 FPS).
  final ValueNotifier<double> previewFps = ValueNotifier<double>(0.0);

  /// Completed pure-Dart isolate analysis evaluations per second (~5–6 FPS).
  final ValueNotifier<double> analysisFps = ValueNotifier<double>(0.0);

  final ValueNotifier<double> roiSideFraction = ValueNotifier<double>(0.5);
  final ValueNotifier<String?> errorMessage = ValueNotifier<String?>(null);
  final ValueNotifier<QualityGateConfig> configNotifier =
      ValueNotifier<QualityGateConfig>(const QualityGateConfig());

  bool _acceptingFrames = false;
  bool _isDisposed = false;
  bool _isShowingPreview = false;

  // Rolling 1-second completed-analysis FPS counter.
  int _analysisFpsWindowStartMs = 0;
  int _analysisFpsCount = 0;

  // Serializes init / teardown / lifecycle transitions so rapid OS events
  // (e.g., iOS screenshots, permission dialogs, app switching) cannot race.
  Future<void> _lifecycleQueue = Future<void>.value();

  TiltTracker get tiltTracker => _tiltTracker;
  QualityGateConfig get config => _config;
  CaptureMode get captureMode => _tiltTracker.mode;

  /// Upright portrait preview aspect ratio (`width / height`).
  double get portraitPreviewAspectRatio =>
      sessionInfo.value?.previewAspectRatio ?? (3.0 / 4.0);

  /// Starts worker isolate, tilt tracker, and dual-resolution native camera.
  Future<void> initialize() {
    configNotifier.value = _config;
    return _enqueueLifecycle(_initializeInternal);
  }

  Future<void> _initializeInternal() async {
    if (_isDisposed) return;

    state.value = CameraSessionState.initializing;
    errorMessage.value = null;
    _acceptingFrames = false;

    try {
      await _worker.start(initialConfig: _config);
      _tiltTracker.start();

      await _teardownNativeOnly();
      if (_isDisposed) return;

      _frameSubscription = _client.frameStream.listen(
        _onNativeFrame,
        onError: (Object error) {
          if (_isDisposed) return;
          if (error is NativeCameraException) {
            errorMessage.value = error.userMessage;
          }
        },
      );

      final info = await _client.initialize(
        analysisIntervalMs: analysisIntervalMs,
        targetAnalysisMaxDim: targetAnalysisMaxDim,
      );
      if (_isDisposed) {
        await _teardownNativeOnly();
        return;
      }

      _extractor.resetRangeDetection();
      _worker.reset();
      evaluation.value = null;
      _resetAnalysisFps();

      sessionInfo.value = info;
      _acceptingFrames = true;
      state.value = CameraSessionState.streaming;
    } on NativeCameraException catch (e) {
      if (_isDisposed) return;
      await _teardownNativeOnly();
      errorMessage.value = e.userMessage;
      state.value = CameraSessionState.error;
    } catch (e) {
      if (_isDisposed) return;
      await _teardownNativeOnly();
      errorMessage.value = 'Failed to initialize camera: $e';
      state.value = CameraSessionState.error;
    }
  }

  /// Switches Wall vs Flat capture mode and resets gate debounce immediately.
  void setCaptureMode(CaptureMode mode) {
    if (_isDisposed || _tiltTracker.mode == mode) return;
    _tiltTracker.setMode(mode);
    _worker.reset();
    evaluation.value = null;
  }

  /// Pushes updated Debug Calibration HUD thresholds or rule order live.
  void updateConfig(QualityGateConfig newConfig) {
    if (_isDisposed) return;
    _config = newConfig;
    configNotifier.value = newConfig;
    _worker.updateConfig(newConfig);
  }

  /// Tap-to-focus & meter exposure at normalized `[0.0, 1.0]` portrait coords.
  Future<void> focusAt(Offset normalizedPoint) async {
    if (_isDisposed ||
        sessionInfo.value == null ||
        state.value != CameraSessionState.streaming) {
      return;
    }
    try {
      await _client.focusAt(normalizedPoint);
    } catch (_) {
      // Best-effort metering.
    }
  }

  /// Hard-gated concurrent full-resolution capture (no stream stop/restart).
  Future<CapturedArtifact?> capture() async {
    final currentEval = evaluation.value;

    if (_isDisposed ||
        sessionInfo.value == null ||
        state.value != CameraSessionState.streaming ||
        currentEval == null ||
        !currentEval.canCapture) {
      return null;
    }

    _acceptingFrames = false;
    state.value = CameraSessionState.capturing;
    errorMessage.value = null;
    final capturedMode = _tiltTracker.mode;

    try {
      final photo = await _client.capturePhoto();
      if (_isDisposed) return null;

      // Pause native analysis extraction while reviewing the photo, keeping
      // the underlying camera session warm for instant Retake.
      try {
        await _client.setAnalysisPaused(true);
      } catch (_) {
        // Non-fatal if native session paused concurrently.
      }

      _isShowingPreview = true;
      _tiltTracker.pause();
      analysisFps.value = 0.0;
      state.value = CameraSessionState.captured;

      return CapturedArtifact(
        photo: photo,
        evaluation: currentEval,
        mode: capturedMode,
        capturedAt: DateTime.now(),
      );
    } on NativeCameraException catch (e) {
      if (_isDisposed) return null;
      errorMessage.value = e.userMessage;
      _resumeStreamingInPlace();
      return null;
    } catch (e) {
      if (_isDisposed) return null;
      errorMessage.value = 'Capture failed: $e';
      _resumeStreamingInPlace();
      return null;
    }
  }

  /// Resumes analysis immediately after returning from [CapturedPreviewScreen].
  Future<void> resumeAfterPreview() {
    _isShowingPreview = false;
    return _enqueueLifecycle(() async {
      if (_isDisposed) return;

      if (sessionInfo.value == null) {
        await _initializeInternal();
        return;
      }

      _tiltTracker.start();
      _worker.reset();
      evaluation.value = null;
      _resetAnalysisFps();

      try {
        await _client.setAnalysisPaused(false);
        if (_isDisposed) return;
        _acceptingFrames = true;
        state.value = CameraSessionState.streaming;
      } catch (_) {
        await _initializeInternal();
      }
    });
  }

  /// Handles foreground/background app transitions safely.
  Future<void> handleLifecycleState(AppLifecycleState appState) {
    if (_isDisposed) return Future<void>.value();

    switch (appState) {
      case AppLifecycleState.inactive:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
      case AppLifecycleState.hidden:
        return _enqueueLifecycle(() async {
          _acceptingFrames = false;
          _tiltTracker.pause();
          previewFps.value = 0.0;
          analysisFps.value = 0.0;

          // Unmount Texture cleanly BEFORE disposing the native texture/session.
          sessionInfo.value = null;
          if (!_isDisposed && !_isShowingPreview) {
            state.value = CameraSessionState.uninitialized;
          }
          await _teardownNativeOnly();
        });
      case AppLifecycleState.resumed:
        if (_isShowingPreview) return Future<void>.value();
        return _enqueueLifecycle(_initializeInternal);
    }
  }

  Future<void> dispose() async {
    if (_isDisposed) return;
    _isDisposed = true;
    _acceptingFrames = false;

    await _lifecycleQueue.catchError((_) {});
    await _teardownNativeOnly();
    _tiltTracker.dispose();
    await _worker.dispose();

    state.dispose();
    sessionInfo.dispose();
    evaluation.dispose();
    previewFps.dispose();
    analysisFps.dispose();
    roiSideFraction.dispose();
    errorMessage.dispose();
    configNotifier.dispose();
  }

  void _onNativeFrame(NativeFramePacket packet) {
    if (_isDisposed) return;

    if (packet.previewFps > 0) {
      previewFps.value = packet.previewFps;
    }

    if (!_acceptingFrames || _worker.isBusy) return;

    LumaFrame lumaFrame;
    try {
      switch (packet.format) {
        case NativeFrameFormat.bgra8888:
          lumaFrame = _extractor.extractFromBgra8888(
            bgraBytes: packet.bytes,
            width: packet.width,
            height: packet.height,
            bytesPerRow: packet.bytesPerRow,
          );
        case NativeFrameFormat.yuv420Y:
          lumaFrame = _extractor.extractFromYuv420(
            yBytes: packet.bytes,
            width: packet.width,
            height: packet.height,
            bytesPerRow: packet.bytesPerRow,
            bytesPerPixel: packet.bytesPerPixel,
          );
      }
    } catch (_) {
      return;
    }

    final minDim = math.min(packet.width, packet.height);
    if (minDim > 0) {
      final fraction = lumaFrame.roiWidth / minDim;
      if ((fraction - roiSideFraction.value).abs() > 0.002) {
        roiSideFraction.value = fraction;
      }
    }

    final tiltSnapshot = _tiltTracker.current;
    unawaited(
      _worker
          .analyze(
            frame: lumaFrame,
            tilt: tiltSnapshot,
            timestampMs: packet.timestampMs,
          )
          .then((result) {
        if (result != null && _acceptingFrames && !_isDisposed) {
          evaluation.value = result;
          _recordAnalysisFpsTick(DateTime.now().millisecondsSinceEpoch);
        }
      }),
    );
  }

  void _recordAnalysisFpsTick(int nowMs) {
    if (_analysisFpsWindowStartMs == 0) {
      _analysisFpsWindowStartMs = nowMs;
      _analysisFpsCount = 1;
      return;
    }
    _analysisFpsCount++;
    final elapsedMs = nowMs - _analysisFpsWindowStartMs;
    if (elapsedMs >= 1000) {
      analysisFps.value = (_analysisFpsCount * 1000.0) / elapsedMs;
      _analysisFpsCount = 0;
      _analysisFpsWindowStartMs = nowMs;
    }
  }

  void _resetAnalysisFps() {
    _analysisFpsWindowStartMs = 0;
    _analysisFpsCount = 0;
    analysisFps.value = 0.0;
  }

  void _resumeStreamingInPlace() {
    if (_isDisposed || sessionInfo.value == null) return;
    _worker.reset();
    _acceptingFrames = true;
    state.value = CameraSessionState.streaming;
  }

  Future<void> _teardownNativeOnly() async {
    final sub = _frameSubscription;
    _frameSubscription = null;
    if (sub != null) {
      try {
        await sub.cancel();
      } catch (_) {}
    }
    sessionInfo.value = null;
    try {
      await _client.dispose();
    } catch (_) {
      // Best-effort cleanup during backgrounding/dispose.
    }
  }

  Future<void> _enqueueLifecycle(Future<void> Function() task) {
    _lifecycleQueue = _lifecycleQueue.then((_) => task()).catchError((_) {});
    return _lifecycleQueue;
  }
}
