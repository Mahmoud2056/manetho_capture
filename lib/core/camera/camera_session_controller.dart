import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:camera/camera.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../quality/quality.dart';
import '../sensors/tilt_tracker.dart';
import 'captured_artifact.dart';

enum CameraSessionState {
  uninitialized,
  initializing,
  streaming,
  capturing,
  captured,
  error,
}

/// Owns the Android/iOS camera lifecycle, throttled stream-to-isolate analysis,
/// tap-to-focus, and deadlock-safe `stopImageStream -> takePicture -> resume`.
class CameraSessionController {
  CameraSessionController({
    QualityGateConfig initialConfig = const QualityGateConfig(),
    CaptureMode initialMode = CaptureMode.flat,
    this.analysisIntervalMs = 180,
    LumaExtractor? lumaExtractor,
    TiltTracker? tiltTracker,
    QualityAnalysisWorker? worker,
  })  : _config = initialConfig,
        _extractor = lumaExtractor ?? LumaExtractor(),
        _tiltTracker = tiltTracker ?? TiltTracker(initialMode: initialMode),
        _worker = worker ?? QualityAnalysisWorker();

  /// Minimum interval between dispatched analysis frames (~5.5 Hz at 180 ms).
  final int analysisIntervalMs;

  final LumaExtractor _extractor;
  final TiltTracker _tiltTracker;
  final QualityAnalysisWorker _worker;

  QualityGateConfig _config;
  CameraController? _cameraController;

  final ValueNotifier<CameraSessionState> state =
      ValueNotifier<CameraSessionState>(CameraSessionState.uninitialized);
  final ValueNotifier<QualityEvaluation?> evaluation =
      ValueNotifier<QualityEvaluation?>(null);
  final ValueNotifier<double> streamFps = ValueNotifier<double>(0.0);
  final ValueNotifier<double> roiSideFraction = ValueNotifier<double>(0.5);
  final ValueNotifier<String?> errorMessage = ValueNotifier<String?>(null);
  final ValueNotifier<QualityGateConfig> configNotifier =
      ValueNotifier<QualityGateConfig>(const QualityGateConfig());

  bool _acceptingFrames = false;
  bool _isDisposed = false;
  bool _isShowingPreview = false;
  int _lastAnalysisDispatchMs = 0;

  // Rolling 1-second incoming stream FPS counter.
  int _fpsWindowStartMs = 0;
  int _fpsFrameCount = 0;

  // Serializes init / teardown / lifecycle operations so rapid OS events
  // (e.g. permission dialogs, app switch) cannot overlap.
  Future<void> _lifecycleQueue = Future<void>.value();

  CameraController? get cameraController => _cameraController;
  TiltTracker get tiltTracker => _tiltTracker;
  QualityGateConfig get config => _config;
  CaptureMode get captureMode => _tiltTracker.mode;

  /// Portrait-adjusted aspect ratio (`width / height`) for uncropped preview.
  double get portraitPreviewAspectRatio {
    final ctrl = _cameraController;
    if (ctrl == null || !ctrl.value.isInitialized) return 3.0 / 4.0;
    final raw = ctrl.value.aspectRatio;
    if (!raw.isFinite || raw <= 0) return 3.0 / 4.0;
    // CameraController reports landscape aspect ratio (> 1); invert for portrait.
    return raw > 1.0 ? 1.0 / raw : raw;
  }

  /// Initializes worker isolate, tilt tracker, camera hardware, and starts streaming.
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

      await _teardownCameraOnly();

      final cameras = await availableCameras();
      if (_isDisposed) return;
      if (cameras.isEmpty) {
        errorMessage.value = 'No camera available on this device.';
        state.value = CameraSessionState.error;
        return;
      }

      final selected = cameras.firstWhere(
        (c) => c.lensDirection == CameraLensDirection.back,
        orElse: () => cameras.first,
      );

      final imageFormatGroup = Platform.isIOS
          ? ImageFormatGroup.bgra8888
          : ImageFormatGroup.yuv420;

      final controller = CameraController(
        selected,
        ResolutionPreset.medium,
        enableAudio: false,
        imageFormatGroup: imageFormatGroup,
      );

      _cameraController = controller;
      await controller.initialize();
      if (_isDisposed) {
        await controller.dispose();
        return;
      }

      // Apply museum-safe defaults individually so device quirks on one setting
      // never abort initialization.
      await _safeCameraCall(() => controller.setFlashMode(FlashMode.off));
      await _safeCameraCall(
        () => controller.lockCaptureOrientation(DeviceOrientation.portraitUp),
      );
      await _safeCameraCall(() => controller.setFocusMode(FocusMode.auto));

      _extractor.resetRangeDetection();
      _worker.reset();
      evaluation.value = null;

      await _startStreamInternal(controller);
    } on CameraException catch (e) {
      if (_isDisposed) return;
      errorMessage.value = _friendlyCameraError(e);
      state.value = CameraSessionState.error;
    } catch (e) {
      if (_isDisposed) return;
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

  /// Tap-to-focus & meter exposure at normalized preview coordinates `(0..1, 0..1)`.
  Future<void> focusAt(Offset normalizedPoint) async {
    final ctrl = _cameraController;
    if (_isDisposed ||
        ctrl == null ||
        !ctrl.value.isInitialized ||
        state.value != CameraSessionState.streaming) {
      return;
    }

    final clamped = Offset(
      normalizedPoint.dx.clamp(0.0, 1.0),
      normalizedPoint.dy.clamp(0.0, 1.0),
    );

    await _safeCameraCall(() => ctrl.setFocusMode(FocusMode.auto));
    await _safeCameraCall(() => ctrl.setFocusPoint(clamped));
    await _safeCameraCall(() => ctrl.setExposurePoint(clamped));
  }

  /// Hard-gated capture: stops image stream safely, waits for native pipeline
  /// teardown, takes the photo, and pauses streaming during preview inspection.
  Future<CapturedArtifact?> capture() async {
    final ctrl = _cameraController;
    final currentEval = evaluation.value;

    if (_isDisposed ||
        ctrl == null ||
        !ctrl.value.isInitialized ||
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
      if (ctrl.value.isStreamingImages) {
        await ctrl.stopImageStream();
        // Give Android CameraX time to release ImageAnalysis buffers before
        // ImageCapture executes, avoiding session deadlocks.
        await Future<void>.delayed(
          Duration(milliseconds: Platform.isAndroid ? 100 : 30),
        );
      }

      if (_isDisposed || !ctrl.value.isInitialized) return null;

      final file = await ctrl.takePicture();
      if (_isDisposed) return null;

      _isShowingPreview = true;
      _tiltTracker.pause();
      streamFps.value = 0.0;
      state.value = CameraSessionState.captured;

      return CapturedArtifact(
        file: file,
        evaluation: currentEval,
        mode: capturedMode,
        capturedAt: DateTime.now(),
      );
    } on CameraException catch (e) {
      if (_isDisposed) return null;
      errorMessage.value = 'Capture failed (${e.code}): ${e.description ?? ''}';
      await _recoverStreamAfterFailedCapture();
      return null;
    } catch (e) {
      if (_isDisposed) return null;
      errorMessage.value = 'Capture failed: $e';
      await _recoverStreamAfterFailedCapture();
      return null;
    }
  }

  /// Resumes live streaming after returning from the post-capture preview screen.
  Future<void> resumeAfterPreview() {
    _isShowingPreview = false;
    return _enqueueLifecycle(() async {
      if (_isDisposed) return;
      _tiltTracker.start();
      _worker.reset();
      evaluation.value = null;

      final ctrl = _cameraController;
      if (ctrl == null || !ctrl.value.isInitialized) {
        await _initializeInternal();
        return;
      }

      try {
        await _startStreamInternal(ctrl);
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
          streamFps.value = 0.0;
          // Transition UI off CameraPreview BEFORE disposing the native
          // controller so a rebuild during iOS screenshot/app-switch cannot
          // call buildPreview() on a disposed CameraController.
          if (!_isDisposed && !_isShowingPreview) {
            state.value = CameraSessionState.uninitialized;
          }
          await _teardownCameraOnly();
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
    await _teardownCameraOnly();
    _tiltTracker.dispose();
    await _worker.dispose();

    state.dispose();
    evaluation.dispose();
    streamFps.dispose();
    roiSideFraction.dispose();
    errorMessage.dispose();
    configNotifier.dispose();
  }

  Future<void> _startStreamInternal(CameraController controller) async {
    _fpsWindowStartMs = DateTime.now().millisecondsSinceEpoch;
    _fpsFrameCount = 0;
    _lastAnalysisDispatchMs = 0;
    _acceptingFrames = true;

    if (!controller.value.isStreamingImages) {
      await controller.startImageStream(_onCameraImage);
    }
    if (!_isDisposed) {
      state.value = CameraSessionState.streaming;
    }
  }

  void _onCameraImage(CameraImage image) {
    if (_isDisposed || !_acceptingFrames) return;

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _recordStreamFpsTick(nowMs);

    // Non-blocking throttle + single-in-flight backpressure keeps preview smooth.
    if (_worker.isBusy || (nowMs - _lastAnalysisDispatchMs) < analysisIntervalMs) {
      return;
    }
    if (image.planes.isEmpty) return;

    LumaFrame? lumaFrame;
    try {
      final plane0 = image.planes.first;
      if (image.format.group == ImageFormatGroup.bgra8888) {
        lumaFrame = _extractor.extractFromBgra8888(
          bgraBytes: plane0.bytes,
          width: image.width,
          height: image.height,
          bytesPerRow: plane0.bytesPerRow,
        );
      } else {
        // Android YUV420 / NV21: Plane 0 is always luminance (Y).
        lumaFrame = _extractor.extractFromYuv420(
          yBytes: plane0.bytes,
          width: image.width,
          height: image.height,
          bytesPerRow: plane0.bytesPerRow,
          bytesPerPixel: plane0.bytesPerPixel ?? 1,
        );
      }
    } catch (_) {
      // Ignore rare malformed/partial OEM frames rather than crashing stream.
      return;
    }

    final minDim = math.min(image.width, image.height);
    if (minDim > 0) {
      final fraction = lumaFrame.roiWidth / minDim;
      if ((fraction - roiSideFraction.value).abs() > 0.002) {
        roiSideFraction.value = fraction;
      }
    }

    _lastAnalysisDispatchMs = nowMs;
    final tiltSnapshot = _tiltTracker.current;

    unawaited(
      _worker
          .analyze(
            frame: lumaFrame,
            tilt: tiltSnapshot,
            timestampMs: nowMs,
          )
          .then((result) {
        if (result != null && _acceptingFrames && !_isDisposed) {
          evaluation.value = result;
        }
      }),
    );
  }

  void _recordStreamFpsTick(int nowMs) {
    _fpsFrameCount++;
    final elapsedMs = nowMs - _fpsWindowStartMs;
    if (elapsedMs >= 1000) {
      streamFps.value = (_fpsFrameCount * 1000.0) / elapsedMs;
      _fpsFrameCount = 0;
      _fpsWindowStartMs = nowMs;
    }
  }

  Future<void> _recoverStreamAfterFailedCapture() async {
    final ctrl = _cameraController;
    if (_isDisposed || ctrl == null || !ctrl.value.isInitialized) {
      await _initializeInternal();
      return;
    }
    try {
      _worker.reset();
      await _startStreamInternal(ctrl);
    } catch (_) {
      await _initializeInternal();
    }
  }

  Future<void> _teardownCameraOnly() async {
    final ctrl = _cameraController;
    _cameraController = null;
    if (ctrl == null) return;

    try {
      if (ctrl.value.isInitialized && ctrl.value.isStreamingImages) {
        await ctrl.stopImageStream();
      }
    } catch (_) {
      // Best-effort cleanup during backgrounding/dispose.
    }
    try {
      await ctrl.dispose();
    } catch (_) {
      // Ignore already-disposed native controller.
    }
  }

  Future<void> _enqueueLifecycle(Future<void> Function() task) {
    _lifecycleQueue = _lifecycleQueue.then((_) => task()).catchError((_) {});
    return _lifecycleQueue;
  }

  Future<void> _safeCameraCall(Future<void> Function() action) async {
    try {
      await action();
    } catch (_) {
      // Some devices report unsupported flash/focus/exposure/orientation calls.
    }
  }

  String _friendlyCameraError(CameraException e) {
    switch (e.code) {
      case 'CameraAccessDenied':
      case 'CameraAccessDeniedWithoutPrompt':
      case 'CameraAccessRestricted':
        return 'Camera permission denied. Enable camera access in Settings.';
      default:
        return 'Camera error (${e.code}): ${e.description ?? 'Please retry.'}';
    }
  }
}
