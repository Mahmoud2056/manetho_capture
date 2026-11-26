import 'package:flutter/services.dart';

/// Standardized native camera error codes shared by Android (CameraX) and
/// iOS (AVFoundation) implementations.
enum NativeCameraErrorCode {
  permissionDenied('PERMISSION_DENIED'),
  permissionDeniedPermanently('PERMISSION_DENIED_PERMANENTLY'),
  noCamera('NO_CAMERA'),
  cameraInitFailed('CAMERA_INIT_FAILED'),
  notInitialized('NOT_INITIALIZED'),
  captureInProgress('CAPTURE_IN_PROGRESS'),
  captureFailed('CAPTURE_FAILED'),
  unknown('UNKNOWN');

  const NativeCameraErrorCode(this.wireCode);

  final String wireCode;

  static NativeCameraErrorCode fromWireCode(String? code) {
    if (code == null) return NativeCameraErrorCode.unknown;
    for (final value in NativeCameraErrorCode.values) {
      if (value.wireCode == code) return value;
    }
    return NativeCameraErrorCode.unknown;
  }
}

/// Typed exception surfaced by [NativeCameraClient].
class NativeCameraException implements Exception {
  const NativeCameraException({
    required this.code,
    required this.rawCode,
    required this.message,
    this.details,
  });

  factory NativeCameraException.fromPlatformException(PlatformException e) {
    return NativeCameraException(
      code: NativeCameraErrorCode.fromWireCode(e.code),
      rawCode: e.code,
      message: e.message ?? 'Native camera error (${e.code})',
      details: e.details,
    );
  }

  final NativeCameraErrorCode code;
  final String rawCode;
  final String message;
  final Object? details;

  /// Friendly user-facing description for UI error banners.
  String get userMessage {
    switch (code) {
      case NativeCameraErrorCode.permissionDenied:
        return 'Camera permission denied. Tap Retry to grant access.';
      case NativeCameraErrorCode.permissionDeniedPermanently:
        return 'Camera permission denied. Enable camera access in Settings.';
      case NativeCameraErrorCode.noCamera:
        return 'No usable camera found on this device.';
      case NativeCameraErrorCode.notInitialized:
        return 'Camera is not initialized yet.';
      case NativeCameraErrorCode.captureInProgress:
        return 'Capture already in progress.';
      case NativeCameraErrorCode.cameraInitFailed:
      case NativeCameraErrorCode.captureFailed:
      case NativeCameraErrorCode.unknown:
        return message;
    }
  }

  @override
  String toString() => 'NativeCameraException($rawCode: $message)';
}

/// Pixel format tag carried in EventChannel analysis packets.
enum NativeFrameFormat {
  /// Android CameraX ImageAnalysis Plane 0 (luminance Y bytes only).
  yuv420Y('yuv420_y'),

  /// iOS AVFoundation vImage-downscaled BGRA8888 buffer.
  bgra8888('bgra8888');

  const NativeFrameFormat(this.wireValue);

  final String wireValue;

  static NativeFrameFormat? fromWireValue(String? raw) {
    if (raw == null) return null;
    for (final value in NativeFrameFormat.values) {
      if (value.wireValue == raw) return value;
    }
    return null;
  }
}

/// Session metadata returned by `initialize`.
class NativeCameraSessionInfo {
  const NativeCameraSessionInfo({
    required this.textureId,
    required this.previewWidth,
    required this.previewHeight,
    required this.previewQuarterTurns,
    required this.photoMaxWidth,
    required this.photoMaxHeight,
  });

  factory NativeCameraSessionInfo.fromMap(Map<Object?, Object?> map) {
    final textureId = _readRequiredInt(map, 'textureId');
    final previewWidth = _readRequiredInt(map, 'previewWidth');
    final previewHeight = _readRequiredInt(map, 'previewHeight');
    final rawTurns = _readRequiredInt(map, 'previewQuarterTurns');
    final photoMaxWidth = _readRequiredInt(map, 'photoMaxWidth');
    final photoMaxHeight = _readRequiredInt(map, 'photoMaxHeight');

    if (textureId < 0 || previewWidth <= 0 || previewHeight <= 0) {
      throw FormatException(
        'Invalid preview metadata: textureId=$textureId, '
        'size=${previewWidth}x$previewHeight',
      );
    }

    return NativeCameraSessionInfo(
      textureId: textureId,
      previewWidth: previewWidth,
      previewHeight: previewHeight,
      previewQuarterTurns: ((rawTurns % 4) + 4) % 4,
      photoMaxWidth: photoMaxWidth,
      photoMaxHeight: photoMaxHeight,
    );
  }

  final int textureId;

  /// Upright portrait preview width in pixels.
  final int previewWidth;

  /// Upright portrait preview height in pixels.
  final int previewHeight;

  /// Quarter turns (0..3) Dart should apply via `RotatedBox` around `Texture`.
  final int previewQuarterTurns;

  /// Configured maximum still capture width (upright portrait).
  final int photoMaxWidth;

  /// Configured maximum still capture height (upright portrait).
  final int photoMaxHeight;

  /// Upright preview aspect ratio (`width / height`), defaulting to 3:4.
  double get previewAspectRatio {
    if (previewWidth <= 0 || previewHeight <= 0) return 3.0 / 4.0;
    final ratio = previewWidth / previewHeight;
    return ratio.isFinite && ratio > 0 ? ratio : 3.0 / 4.0;
  }
}

/// Single throttled low-resolution analysis frame delivered over EventChannel.
class NativeFramePacket {
  const NativeFramePacket({
    required this.format,
    required this.bytes,
    required this.width,
    required this.height,
    required this.bytesPerRow,
    required this.bytesPerPixel,
    required this.timestampMs,
    required this.previewFps,
  });

  factory NativeFramePacket.fromMap(Map<Object?, Object?> map) {
    final format = NativeFrameFormat.fromWireValue(map['format'] as String?);
    if (format == null) {
      throw FormatException('Unsupported native frame format: ${map['format']}');
    }

    final bytes = map['bytes'];
    if (bytes is! Uint8List || bytes.isEmpty) {
      throw const FormatException('Frame packet missing non-empty Uint8List bytes');
    }

    final width = _readRequiredInt(map, 'width');
    final height = _readRequiredInt(map, 'height');
    final bytesPerRow = _readRequiredInt(map, 'bytesPerRow');
    final bytesPerPixel = _readOptionalInt(map, 'bytesPerPixel') ??
        (format == NativeFrameFormat.bgra8888 ? 4 : 1);
    final timestampMs = _readRequiredInt(map, 'timestampMs');
    final previewFps = _readOptionalDouble(map, 'previewFps') ?? 0.0;

    if (width <= 0 || height <= 0 || bytesPerRow <= 0 || bytesPerPixel <= 0) {
      throw FormatException(
        'Invalid frame geometry: ${width}x$height, '
        'rowStride=$bytesPerRow, bpp=$bytesPerPixel',
      );
    }

    return NativeFramePacket(
      format: format,
      bytes: bytes,
      width: width,
      height: height,
      bytesPerRow: bytesPerRow,
      bytesPerPixel: bytesPerPixel,
      timestampMs: timestampMs,
      previewFps: previewFps.isFinite && previewFps >= 0 ? previewFps : 0.0,
    );
  }

  final NativeFrameFormat format;
  final Uint8List bytes;
  final int width;
  final int height;
  final int bytesPerRow;
  final int bytesPerPixel;
  final int timestampMs;

  /// True native camera preview FPS measured prior to analysis throttling.
  final double previewFps;
}

/// Full-resolution still photo metadata returned by `capturePhoto`.
class NativeCapturedPhoto {
  const NativeCapturedPhoto({
    required this.path,
    required this.width,
    required this.height,
    required this.fileSizeBytes,
    required this.captureTimeMs,
  });

  factory NativeCapturedPhoto.fromMap(Map<Object?, Object?> map) {
    final path = map['path'];
    if (path is! String || path.isEmpty) {
      throw const FormatException('capturePhoto response missing valid path');
    }
    final width = _readRequiredInt(map, 'width');
    final height = _readRequiredInt(map, 'height');
    final fileSizeBytes = _readRequiredInt(map, 'fileSizeBytes');
    final captureTimeMs = _readOptionalInt(map, 'captureTimeMs') ?? 0;

    if (width <= 0 || height <= 0 || fileSizeBytes < 0) {
      throw FormatException(
        'Invalid captured photo metadata: ${width}x$height, bytes=$fileSizeBytes',
      );
    }

    return NativeCapturedPhoto(
      path: path,
      width: width,
      height: height,
      fileSizeBytes: fileSizeBytes,
      captureTimeMs: captureTimeMs,
    );
  }

  final String path;

  /// EXIF-oriented upright photo width in pixels.
  final int width;

  /// EXIF-oriented upright photo height in pixels.
  final int height;

  final int fileSizeBytes;
  final int captureTimeMs;

  double get megapixels => (width * height) / 1000000.0;
}

int _readRequiredInt(Map<Object?, Object?> map, String key) {
  final value = map[key];
  if (value is int) return value;
  if (value is num) return value.toInt();
  throw FormatException('Missing or invalid integer field "$key": $value');
}

int? _readOptionalInt(Map<Object?, Object?> map, String key) {
  final value = map[key];
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  throw FormatException('Invalid integer field "$key": $value');
}

double? _readOptionalDouble(Map<Object?, Object?> map, String key) {
  final value = map[key];
  if (value == null) return null;
  if (value is num) return value.toDouble();
  throw FormatException('Invalid numeric field "$key": $value');
}
