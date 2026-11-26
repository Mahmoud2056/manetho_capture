import 'dart:async';

import 'package:flutter/services.dart';

import 'native_camera_models.dart';

/// Thin Dart client for the dual-resolution native camera plugin on Android
/// (CameraX) and iOS (AVFoundation).
class NativeCameraClient {
  NativeCameraClient({
    MethodChannel? methodChannel,
    EventChannel? frameEventChannel,
  })  : _methodChannel = methodChannel ?? const MethodChannel(methodChannelName),
        _frameEventChannel =
            frameEventChannel ?? const EventChannel(frameEventChannelName);

  static const String methodChannelName = 'com.manetho.capture/camera';
  static const String frameEventChannelName = 'com.manetho.capture/frames';

  final MethodChannel _methodChannel;
  final EventChannel _frameEventChannel;

  Stream<NativeFramePacket>? _frameStream;

  /// Initializes the native camera session, requesting runtime permission if
  /// needed, and binds preview texture + low-res analysis + full-res still capture.
  Future<NativeCameraSessionInfo> initialize({
    int analysisIntervalMs = 180,
    int targetAnalysisMaxDim = 640,
  }) async {
    final map = await _invokeMap(
      'initialize',
      <String, Object>{
        'analysisIntervalMs': analysisIntervalMs,
        'targetAnalysisMaxDim': targetAnalysisMaxDim,
      },
    );
    return NativeCameraSessionInfo.fromMap(map);
  }

  /// Captures a full-resolution JPEG without stopping or restarting the camera
  /// preview or analysis stream.
  Future<NativeCapturedPhoto> capturePhoto() async {
    final map = await _invokeMap('capturePhoto');
    return NativeCapturedPhoto.fromMap(map);
  }

  /// Triggers tap-to-focus and exposure metering at normalized `[0.0, 1.0]`
  /// portrait preview coordinates.
  Future<void> focusAt(Offset normalizedPoint) async {
    await _invokeVoid(
      'focusAt',
      <String, Object>{
        'x': normalizedPoint.dx.clamp(0.0, 1.0),
        'y': normalizedPoint.dy.clamp(0.0, 1.0),
      },
    );
  }

  /// Pauses or resumes native analysis frame dispatch without tearing down the
  /// underlying camera session (e.g., while inspecting a captured photo).
  Future<void> setAnalysisPaused(bool paused) async {
    await _invokeVoid(
      'setAnalysisPaused',
      <String, Object>{'paused': paused},
    );
  }

  /// Tears down the native camera session and releases its `FlutterTexture`.
  Future<void> dispose() async {
    await _invokeVoid('dispose');
  }

  /// Broadcast stream of throttled low-resolution analysis frames from native.
  ///
  /// Malformed packets are dropped safely without breaking the stream; native
  /// [PlatformException]s are surfaced as [NativeCameraException].
  Stream<NativeFramePacket> get frameStream {
    return _frameStream ??= _frameEventChannel.receiveBroadcastStream().transform(
          StreamTransformer<dynamic, NativeFramePacket>.fromHandlers(
            handleData: (dynamic event, EventSink<NativeFramePacket> sink) {
              if (event is! Map<Object?, Object?>) return;
              try {
                sink.add(NativeFramePacket.fromMap(event));
              } catch (_) {
                // Drop occasional malformed OEM packet instead of killing stream.
              }
            },
            handleError: (
              Object error,
              StackTrace stackTrace,
              EventSink<NativeFramePacket> sink,
            ) {
              if (error is PlatformException) {
                sink.addError(
                  NativeCameraException.fromPlatformException(error),
                  stackTrace,
                );
              } else {
                sink.addError(error, stackTrace);
              }
            },
          ),
        );
  }

  Future<Map<Object?, Object?>> _invokeMap(
    String method, [
    Map<String, Object>? arguments,
  ]) async {
    try {
      final result =
          await _methodChannel.invokeMethod<Map<Object?, Object?>>(
        method,
        arguments,
      );
      if (result == null) {
        throw NativeCameraException(
          code: NativeCameraErrorCode.unknown,
          rawCode: 'NULL_RESPONSE',
          message: 'Native "$method" returned null.',
        );
      }
      return result;
    } on PlatformException catch (e) {
      throw NativeCameraException.fromPlatformException(e);
    } on MissingPluginException catch (e) {
      throw NativeCameraException(
        code: NativeCameraErrorCode.cameraInitFailed,
        rawCode: 'MISSING_PLUGIN',
        message: e.message ?? 'Native camera plugin not registered.',
      );
    }
  }

  Future<void> _invokeVoid(
    String method, [
    Map<String, Object>? arguments,
  ]) async {
    try {
      await _methodChannel.invokeMethod<void>(method, arguments);
    } on PlatformException catch (e) {
      throw NativeCameraException.fromPlatformException(e);
    } on MissingPluginException catch (e) {
      throw NativeCameraException(
        code: NativeCameraErrorCode.cameraInitFailed,
        rawCode: 'MISSING_PLUGIN',
        message: e.message ?? 'Native camera plugin not registered.',
      );
    }
  }
}
