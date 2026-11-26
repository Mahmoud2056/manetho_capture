import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:manetho_capture/core/camera/native_camera_client.dart';
import 'package:manetho_capture/core/camera/native_camera_models.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const methodChannel = MethodChannel(NativeCameraClient.methodChannelName);
  const eventChannelName = NativeCameraClient.frameEventChannelName;
  const codec = StandardMethodCodec();

  late TestDefaultBinaryMessenger messenger;
  late List<MethodCall> recordedCalls;

  setUp(() {
    messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    recordedCalls = <MethodCall>[];
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(methodChannel, null);
    messenger.setMockMessageHandler(eventChannelName, null);
  });

  group('NativeCameraClient - MethodChannel contract', () {
    test('initialize sends expected arguments and parses session metadata', () async {
      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        recordedCalls.add(call);
        return <String, Object>{
          'textureId': 7,
          'previewWidth': 480,
          'previewHeight': 640,
          'previewQuarterTurns': 5, // Normalizes mod 4 -> 1
          'photoMaxWidth': 3024,
          'photoMaxHeight': 4032,
        };
      });

      final client = NativeCameraClient();
      final info = await client.initialize(
        analysisIntervalMs: 160,
        targetAnalysisMaxDim: 640,
      );

      expect(recordedCalls, hasLength(1));
      expect(recordedCalls.single.method, 'initialize');
      expect(recordedCalls.single.arguments, <String, Object>{
        'analysisIntervalMs': 160,
        'targetAnalysisMaxDim': 640,
      });

      expect(info.textureId, 7);
      expect(info.previewWidth, 480);
      expect(info.previewHeight, 640);
      expect(info.previewQuarterTurns, 1);
      expect(info.previewAspectRatio, closeTo(0.75, 1e-6));
      expect(info.photoMaxWidth, 3024);
      expect(info.photoMaxHeight, 4032);
    });

    test('capturePhoto parses EXIF-oriented dimensions, size, and megapixels', () async {
      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        recordedCalls.add(call);
        return <String, Object>{
          'path': '/tmp/manetho_001.jpg',
          'width': 3024,
          'height': 4032,
          'fileSizeBytes': 2841920,
          'captureTimeMs': 195,
        };
      });

      final client = NativeCameraClient();
      final photo = await client.capturePhoto();

      expect(recordedCalls.single.method, 'capturePhoto');
      expect(photo.path, '/tmp/manetho_001.jpg');
      expect(photo.width, 3024);
      expect(photo.height, 4032);
      expect(photo.fileSizeBytes, 2841920);
      expect(photo.captureTimeMs, 195);
      expect(photo.megapixels, closeTo(12.192768, 1e-5));
    });

    test('focusAt clamps coordinates and setAnalysisPaused/dispose invoke expected methods', () async {
      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        recordedCalls.add(call);
        return null;
      });

      final client = NativeCameraClient();
      await client.focusAt(const Offset(-0.25, 1.4));
      await client.setAnalysisPaused(true);
      await client.setAnalysisPaused(false);
      await client.dispose();

      expect(recordedCalls.map((c) => c.method).toList(), <String>[
        'focusAt',
        'setAnalysisPaused',
        'setAnalysisPaused',
        'dispose',
      ]);
      expect(recordedCalls[0].arguments, <String, Object>{'x': 0.0, 'y': 1.0});
      expect(recordedCalls[1].arguments, <String, Object>{'paused': true});
      expect(recordedCalls[2].arguments, <String, Object>{'paused': false});
    });

    test('maps every standardized PlatformException code and MissingPluginException', () async {
      final client = NativeCameraClient();

      for (final expected in NativeCameraErrorCode.values) {
        if (expected == NativeCameraErrorCode.unknown) continue;
        messenger.setMockMethodCallHandler(methodChannel, (call) async {
          throw PlatformException(
            code: expected.wireCode,
            message: 'Simulated ${expected.wireCode}',
          );
        });

        await expectLater(
          client.initialize(),
          throwsA(
            isA<NativeCameraException>()
                .having((e) => e.code, 'code', expected)
                .having((e) => e.rawCode, 'rawCode', expected.wireCode)
                .having((e) => e.userMessage, 'userMessage', isNotEmpty),
          ),
        );
      }

      // Unknown error code
      messenger.setMockMethodCallHandler(methodChannel, (call) async {
        throw PlatformException(code: 'OEM_WEIRD_CODE', message: 'Unexpected');
      });
      await expectLater(
        client.capturePhoto(),
        throwsA(
          isA<NativeCameraException>()
              .having((e) => e.code, 'code', NativeCameraErrorCode.unknown)
              .having((e) => e.rawCode, 'rawCode', 'OEM_WEIRD_CODE'),
        ),
      );

      // MissingPluginException when handler is cleared
      messenger.setMockMethodCallHandler(methodChannel, null);
      await expectLater(
        client.initialize(),
        throwsA(
          isA<NativeCameraException>()
              .having((e) => e.code, 'code', NativeCameraErrorCode.cameraInitFailed)
              .having((e) => e.rawCode, 'rawCode', 'MISSING_PLUGIN'),
        ),
      );
    });
  });

  group('NativeCameraClient - EventChannel frame stream', () {
    Future<void> emitEvent(Object? payload) async {
      await messenger.handlePlatformMessage(
        eventChannelName,
        codec.encodeSuccessEnvelope(payload),
        (_) {},
      );
    }

    Future<void> emitError(String code, String message) async {
      await messenger.handlePlatformMessage(
        eventChannelName,
        codec.encodeErrorEnvelope(code: code, message: message, details: null),
        (_) {},
      );
    }

    test('parses Android yuv420_y and iOS bgra8888 packets and drops malformed events safely', () async {
      messenger.setMockMessageHandler(eventChannelName, (ByteData? message) async {
        final call = codec.decodeMethodCall(message);
        if (call.method == 'listen' || call.method == 'cancel') {
          return codec.encodeSuccessEnvelope(null);
        }
        return null;
      });

      final client = NativeCameraClient();
      final packets = <NativeFramePacket>[];
      final errors = <Object>[];

      final sub = client.frameStream.listen(
        packets.add,
        onError: errors.add,
      );
      addTearDown(sub.cancel);

      // 1. Android YUV420 Plane 0 packet
      final yBytes = Uint8List.fromList(<int>[16, 128, 235, 200]);
      await emitEvent(<String, Object>{
        'format': 'yuv420_y',
        'bytes': yBytes,
        'width': 2,
        'height': 2,
        'bytesPerRow': 2,
        'bytesPerPixel': 1,
        'timestampMs': 1000,
        'previewFps': 29.4,
      });

      // 2. Malformed packet should be ignored without breaking stream
      await emitEvent(<String, Object>{
        'format': 'unknown_fmt',
        'bytes': Uint8List(4),
      });

      // 3. iOS BGRA8888 packet
      final bgraBytes = Uint8List.fromList(<int>[10, 20, 30, 255, 40, 50, 60, 255]);
      await emitEvent(<String, Object>{
        'format': 'bgra8888',
        'bytes': bgraBytes,
        'width': 2,
        'height': 1,
        'bytesPerRow': 8,
        'bytesPerPixel': 4,
        'timestampMs': 1180,
        'previewFps': 24.1,
      });

      // 4. Platform error surfaced as NativeCameraException
      await emitError('CAPTURE_FAILED', 'Frame pipeline stalled');

      await Future<void>.delayed(Duration.zero);

      expect(packets, hasLength(2));
      expect(packets[0].format, NativeFrameFormat.yuv420Y);
      expect(packets[0].bytes, yBytes);
      expect(packets[0].width, 2);
      expect(packets[0].height, 2);
      expect(packets[0].bytesPerRow, 2);
      expect(packets[0].bytesPerPixel, 1);
      expect(packets[0].previewFps, closeTo(29.4, 1e-6));

      expect(packets[1].format, NativeFrameFormat.bgra8888);
      expect(packets[1].bytes, bgraBytes);
      expect(packets[1].bytesPerPixel, 4);
      expect(packets[1].previewFps, closeTo(24.1, 1e-6));

      expect(errors, hasLength(1));
      expect(
        errors.single,
        isA<NativeCameraException>()
            .having((e) => e.code, 'code', NativeCameraErrorCode.captureFailed),
      );
    });
  });

  group('NativeCameraModels validation', () {
    test('rejects invalid session, frame, and photo payloads with FormatException', () {
      expect(
        () => NativeCameraSessionInfo.fromMap(<String, Object>{
          'textureId': -1,
          'previewWidth': 480,
          'previewHeight': 640,
          'previewQuarterTurns': 0,
          'photoMaxWidth': 3024,
          'photoMaxHeight': 4032,
        }),
        throwsFormatException,
      );

      expect(
        () => NativeCapturedPhoto.fromMap(<String, Object>{
          'path': '',
          'width': 3024,
          'height': 4032,
          'fileSizeBytes': 1000,
        }),
        throwsFormatException,
      );

      expect(
        () => NativeFramePacket.fromMap(<String, Object>{
          'format': 'yuv420_y',
          'bytes': Uint8List(0),
          'width': 640,
          'height': 480,
          'bytesPerRow': 640,
          'timestampMs': 123,
        }),
        throwsFormatException,
      );
    });
  });
}
