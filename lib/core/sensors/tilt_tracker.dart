import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:sensors_plus/sensors_plus.dart';

import '../quality/quality_models.dart';

/// Pure-Dart, gimbal-lock-free tilt computation directly from the 3D gravity
/// vector reported by the accelerometer.
///
/// Both Android and iOS via `sensors_plus` normalize gravity so that:
/// - Lying flat screen-up (back camera pointing straight down): `(0, 0, +9.81)`
/// - Held upright in portrait facing a vertical wall: `(0, +9.81, 0)`
class TiltMath {
  const TiltMath._();

  static const double _radToDeg = 180.0 / math.pi;

  /// Converts a 3D gravity vector `(gx, gy, gz)` into a [TiltSnapshot] for
  /// [mode] without Euler angle decomposition (no gimbal lock at nadir/zenith).
  static TiltSnapshot fromGravityVector({
    required double gx,
    required double gy,
    required double gz,
    required CaptureMode mode,
  }) {
    final magSq = gx * gx + gy * gy + gz * gz;
    if (!magSq.isFinite || magSq < 1e-8) {
      return TiltSnapshot.uninitialized(mode: mode);
    }

    final invMag = 1.0 / math.sqrt(magSq);
    final ux = gx * invMag;
    final uy = gy * invMag;
    final uz = gz * invMag;

    switch (mode) {
      case CaptureMode.flat:
        // Target unit gravity is (0, 0, +1). atan2(hypot(ux, uy), uz) is exact
        // near 0°, invariant to yaw rotation around the coin, and returns ~180°
        // when the phone is flipped screen-down.
        final perp = math.sqrt(ux * ux + uy * uy);
        final tiltDeg = math.atan2(perp, uz) * _radToDeg;
        return TiltSnapshot(
          mode: mode,
          tiltDegrees: tiltDeg,
          levelX: ux.clamp(-1.0, 1.0),
          levelY: (-uy).clamp(-1.0, 1.0),
          hasReading: true,
        );

      case CaptureMode.wall:
        // Target unit gravity in portrait facing a vertical wall is (0, +1, 0).
        // Captures both forward/backward pitch (uz) and sideways roll (ux) in
        // a single singularity-free angle.
        final perp = math.sqrt(ux * ux + uz * uz);
        final tiltDeg = math.atan2(perp, uy) * _radToDeg;
        return TiltSnapshot(
          mode: mode,
          tiltDegrees: tiltDeg,
          levelX: ux.clamp(-1.0, 1.0),
          levelY: (-uz).clamp(-1.0, 1.0),
          hasReading: true,
        );
    }
  }
}

typedef AccelerometerStreamFactory = Stream<AccelerometerEvent> Function();

/// Tracks smoothed device tilt from the accelerometer with EMA filtering,
/// linear-acceleration damping, and graceful fallback if the sensor is missing
/// or denied.
class TiltTracker {
  TiltTracker({
    CaptureMode initialMode = CaptureMode.flat,
    this.smoothingAlpha = 0.25,
    this.highMotionAlpha = 0.05,
    this.linearAccelGuardMs2 = 3.0,
    this.sensorTimeout = const Duration(milliseconds: 2500),
    AccelerometerStreamFactory? streamFactory,
  })  : _mode = initialMode,
        _streamFactory = streamFactory ?? _defaultAccelerometerStream,
        snapshot = ValueNotifier<TiltSnapshot>(
          TiltSnapshot.uninitialized(mode: initialMode),
        );

  static const double _standardGravity = 9.80665;

  static Stream<AccelerometerEvent> _defaultAccelerometerStream() {
    return accelerometerEventStream(samplingPeriod: SensorInterval.uiInterval);
  }

  /// Normal exponential moving average weight for stationary readings.
  final double smoothingAlpha;

  /// Reduced EMA weight when `|‖a‖ - g| > linearAccelGuardMs2` (hand jerk).
  final double highMotionAlpha;

  /// Magnitude deviation from 1g above which linear acceleration damping kicks in.
  final double linearAccelGuardMs2;

  /// Marks sensor unavailable if no sample arrives within this window.
  final Duration sensorTimeout;

  final AccelerometerStreamFactory _streamFactory;

  final ValueNotifier<TiltSnapshot> snapshot;
  final ValueNotifier<bool> sensorUnavailable = ValueNotifier<bool>(false);

  String? _sensorError;
  CaptureMode _mode;
  StreamSubscription<AccelerometerEvent>? _subscription;
  Timer? _timeoutTimer;

  bool _hasGravity = false;
  double _gx = 0.0;
  double _gy = 0.0;
  double _gz = 0.0;
  bool _isDisposed = false;

  CaptureMode get mode => _mode;
  String? get sensorError => _sensorError;
  TiltSnapshot get current => snapshot.value;

  /// Starts listening to accelerometer events. Safe to call repeatedly.
  void start() {
    if (_isDisposed || _subscription != null) return;

    sensorUnavailable.value = false;
    _sensorError = null;
    _startTimeoutTimer();

    try {
      _subscription = _streamFactory().listen(
        _onAccelerometerEvent,
        onError: (Object error, StackTrace stackTrace) {
          _markUnavailable('Accelerometer error: $error');
        },
        onDone: () {
          if (!_hasGravity && !_isDisposed) {
            _markUnavailable('Accelerometer stream closed without data');
          }
        },
        cancelOnError: false,
      );
    } catch (e) {
      _markUnavailable('Accelerometer unavailable: $e');
    }
  }

  /// Switches between [CaptureMode.wall] and [CaptureMode.flat], immediately
  /// recomputing tilt from the current smoothed gravity vector.
  void setMode(CaptureMode newMode) {
    if (_isDisposed || _mode == newMode) return;
    _mode = newMode;
    if (_hasGravity) {
      snapshot.value = TiltMath.fromGravityVector(
        gx: _gx,
        gy: _gy,
        gz: _gz,
        mode: _mode,
      );
    } else {
      snapshot.value = TiltSnapshot.uninitialized(mode: _mode);
    }
  }

  /// Pauses sensor subscription to conserve battery when backgrounded.
  void pause() {
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    _subscription?.cancel();
    _subscription = null;
  }

  /// Releases all resources and notifiers.
  void dispose() {
    if (_isDisposed) return;
    _isDisposed = true;
    pause();
    snapshot.dispose();
    sensorUnavailable.dispose();
  }

  void _onAccelerometerEvent(AccelerometerEvent event) {
    if (_isDisposed) return;

    final ax = event.x;
    final ay = event.y;
    final az = event.z;
    final mag = math.sqrt(ax * ax + ay * ay + az * az);
    if (!mag.isFinite || mag < 1e-3) return;

    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    if (sensorUnavailable.value) {
      sensorUnavailable.value = false;
      _sensorError = null;
    }

    if (!_hasGravity) {
      _gx = ax;
      _gy = ay;
      _gz = az;
      _hasGravity = true;
    } else {
      final isHighLinearAccel =
          (mag - _standardGravity).abs() > linearAccelGuardMs2;
      final alpha = isHighLinearAccel ? highMotionAlpha : smoothingAlpha;
      final invAlpha = 1.0 - alpha;
      _gx = alpha * ax + invAlpha * _gx;
      _gy = alpha * ay + invAlpha * _gy;
      _gz = alpha * az + invAlpha * _gz;
    }

    snapshot.value = TiltMath.fromGravityVector(
      gx: _gx,
      gy: _gy,
      gz: _gz,
      mode: _mode,
    );
  }

  void _startTimeoutTimer() {
    _timeoutTimer?.cancel();
    _timeoutTimer = Timer(sensorTimeout, () {
      if (!_isDisposed && !_hasGravity) {
        _markUnavailable('No accelerometer readings received');
      }
    });
  }

  void _markUnavailable(String reason) {
    if (_isDisposed) return;
    _timeoutTimer?.cancel();
    _timeoutTimer = null;
    _sensorError = reason;
    sensorUnavailable.value = true;
    if (!_hasGravity) {
      snapshot.value = TiltSnapshot.uninitialized(mode: _mode);
    }
  }
}
