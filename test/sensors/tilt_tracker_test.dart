import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:manetho_capture/core/quality/quality_models.dart';
import 'package:manetho_capture/core/sensors/tilt_tracker.dart';
import 'package:sensors_plus/sensors_plus.dart';

void main() {
  group('TiltMath - Flat (top-down coin) mode', () {
    test('returns 0 degrees when pointing straight down and is invariant to yaw', () {
      final flat = TiltMath.fromGravityVector(
        gx: 0.0,
        gy: 0.0,
        gz: 9.81,
        mode: CaptureMode.flat,
      );
      expect(flat.hasReading, isTrue);
      expect(flat.tiltDegrees, closeTo(0.0, 1e-6));
      expect(flat.levelX, closeTo(0.0, 1e-6));
      expect(flat.levelY, closeTo(0.0, 1e-6));

      // Rotate a 5° tilted phone through 360° of compass yaw around gravity:
      // tilt must remain identically 5.0° with zero gimbal-lock jumps.
      const targetDeg = 5.0;
      const rad = targetDeg * math.pi / 180.0;
      final gz = 9.81 * math.cos(rad);
      final horiz = 9.81 * math.sin(rad);

      for (var yawDeg = 0; yawDeg < 360; yawDeg += 15) {
        final yaw = yawDeg * math.pi / 180.0;
        final snap = TiltMath.fromGravityVector(
          gx: horiz * math.cos(yaw),
          gy: horiz * math.sin(yaw),
          gz: gz,
          mode: CaptureMode.flat,
        );
        expect(snap.tiltDegrees, closeTo(targetDeg, 1e-5));
      }
    });

    test('returns 180 degrees when phone is flipped screen-down (ceiling shot)', () {
      final inverted = TiltMath.fromGravityVector(
        gx: 0.0,
        gy: 0.0,
        gz: -9.81,
        mode: CaptureMode.flat,
      );
      expect(inverted.tiltDegrees, closeTo(180.0, 1e-5));
    });

    test('handles exact micro-angles near 0 degrees without acos precision loss', () {
      const tinyDeg = 0.05;
      const rad = tinyDeg * math.pi / 180.0;
      final snap = TiltMath.fromGravityVector(
        gx: 9.81 * math.sin(rad),
        gy: 0.0,
        gz: 9.81 * math.cos(rad),
        mode: CaptureMode.flat,
      );
      expect(snap.tiltDegrees, closeTo(tinyDeg, 1e-6));
    });
  });

  group('TiltMath - Wall (vertical inscription) mode', () {
    test('returns 0 degrees when upright in portrait and detects pitch and roll', () {
      final upright = TiltMath.fromGravityVector(
        gx: 0.0,
        gy: 9.81,
        gz: 0.0,
        mode: CaptureMode.wall,
      );
      expect(upright.tiltDegrees, closeTo(0.0, 1e-6));
      expect(upright.levelX, closeTo(0.0, 1e-6));
      expect(upright.levelY, closeTo(0.0, 1e-6));

      // Pitched forward 10° (gz != 0)
      const rad = 10.0 * math.pi / 180.0;
      final pitched = TiltMath.fromGravityVector(
        gx: 0.0,
        gy: 9.81 * math.cos(rad),
        gz: 9.81 * math.sin(rad),
        mode: CaptureMode.wall,
      );
      expect(pitched.tiltDegrees, closeTo(10.0, 1e-5));

      // Rolled sideways 10° (gx != 0)
      final rolled = TiltMath.fromGravityVector(
        gx: 9.81 * math.sin(rad),
        gy: 9.81 * math.cos(rad),
        gz: 0.0,
        mode: CaptureMode.wall,
      );
      expect(rolled.tiltDegrees, closeTo(10.0, 1e-5));

      // Flat on table reads 90° in wall mode.
      final flatInWallMode = TiltMath.fromGravityVector(
        gx: 0.0,
        gy: 0.0,
        gz: 9.81,
        mode: CaptureMode.wall,
      );
      expect(flatInWallMode.tiltDegrees, closeTo(90.0, 1e-5));
    });

    test('returns uninitialized on zero vector', () {
      final snap = TiltMath.fromGravityVector(
        gx: 0.0,
        gy: 0.0,
        gz: 0.0,
        mode: CaptureMode.flat,
      );
      expect(snap.hasReading, isFalse);
    });
  });

  group('TiltTracker - EMA smoothing, mode switch & fallback', () {
    test('smooths abrupt noise, damps high linear acceleration, and recomputes on setMode', () async {
      final controller = StreamController<AccelerometerEvent>();
      final tracker = TiltTracker(
        initialMode: CaptureMode.flat,
        smoothingAlpha: 0.25,
        highMotionAlpha: 0.05,
        streamFactory: () => controller.stream,
      );
      addTearDown(() async {
        tracker.dispose();
        await controller.close();
      });

      tracker.start();
      expect(tracker.current.hasReading, isFalse);

      // First sample initializes immediately to flat (0°).
      controller.add(AccelerometerEvent(0.0, 0.0, 9.81, DateTime.now()));
      await Future<void>.delayed(Duration.zero);
      expect(tracker.current.hasReading, isTrue);
      expect(tracker.current.tiltDegrees, closeTo(0.0, 0.01));

      // Hard lateral jerk (total mag = 22 m/s² >> 9.81) should be damped strongly.
      controller.add(AccelerometerEvent(20.0, 0.0, 9.81, DateTime.now()));
      await Future<void>.delayed(Duration.zero);
      expect(tracker.current.tiltDegrees, lessThan(8.0));

      // Switching to Wall mode recomputes immediately from smoothed gravity (~90°).
      tracker.setMode(CaptureMode.wall);
      expect(tracker.current.mode, CaptureMode.wall);
      expect(tracker.current.tiltDegrees, greaterThan(80.0));
    });

    test('gracefully flags sensorUnavailable when stream throws or times out', () async {
      final throwingTracker = TiltTracker(
        streamFactory: () => throw StateError('No accelerometer hardware'),
      );
      addTearDown(throwingTracker.dispose);

      throwingTracker.start();
      expect(throwingTracker.sensorUnavailable.value, isTrue);
      expect(throwingTracker.current.hasReading, isFalse);
      expect(throwingTracker.sensorError, isNotNull);

      final silentController = StreamController<AccelerometerEvent>();
      final timeoutTracker = TiltTracker(
        sensorTimeout: const Duration(milliseconds: 40),
        streamFactory: () => silentController.stream,
      );
      addTearDown(() async {
        timeoutTracker.dispose();
        await silentController.close();
      });

      timeoutTracker.start();
      await Future<void>.delayed(const Duration(milliseconds: 70));
      expect(timeoutTracker.sensorUnavailable.value, isTrue);
      expect(timeoutTracker.current.hasReading, isFalse);
    });
  });
}
