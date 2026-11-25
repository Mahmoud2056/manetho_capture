import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'quality_gate_config.dart';
import 'quality_gate_pipeline.dart';
import 'quality_models.dart';

/// Long-lived background [Isolate] runner for [QualityGatePipeline].
///
/// Guarantees:
/// - Only one isolate is spawned for the capture session (no per-frame spawn cost).
/// - Strict single-in-flight backpressure: [analyze] immediately returns `null`
///   if the worker is still processing the previous frame.
/// - Binary luma slices are handed off via [TransferableTypedData].
class QualityAnalysisWorker {
  Isolate? _isolate;
  ReceivePort? _receivePort;
  StreamSubscription<dynamic>? _subscription;
  SendPort? _workerSendPort;

  Completer<QualityEvaluation?>? _inFlightCompleter;
  int _inFlightId = -1;
  int _nextRequestId = 0;
  bool _isDisposed = false;

  bool get isRunning => _workerSendPort != null && !_isDisposed;
  bool get isBusy => _inFlightCompleter != null;

  /// Spawns the persistent background isolate and completes the port handshake.
  Future<void> start({
    QualityGateConfig initialConfig = const QualityGateConfig(),
  }) async {
    if (_isDisposed) {
      throw StateError('QualityAnalysisWorker has been disposed.');
    }
    if (_isolate != null) return;

    final receivePort = ReceivePort();
    _receivePort = receivePort;

    final readyCompleter = Completer<SendPort>();
    _subscription = receivePort.listen((dynamic message) {
      if (message is SendPort && !readyCompleter.isCompleted) {
        readyCompleter.complete(message);
        return;
      }
      if (message is _AnalyzeResponse) {
        if (message.id == _inFlightId) {
          final completer = _inFlightCompleter;
          _inFlightCompleter = null;
          _inFlightId = -1;
          completer?.complete(message.evaluation);
        }
      }
    });

    _isolate = await Isolate.spawn<_WorkerInitMessage>(
      _workerEntryPoint,
      _WorkerInitMessage(
        replyPort: receivePort.sendPort,
        initialConfig: initialConfig,
      ),
      debugName: 'manetho_quality_worker',
    );

    _workerSendPort = await readyCompleter.future;
  }

  /// Sends [frame] and [tilt] to the worker isolate.
  ///
  /// Returns `null` immediately if the worker is not running or is still busy
  /// with a previous frame (drop-frame backpressure).
  Future<QualityEvaluation?> analyze({
    required LumaFrame frame,
    required TiltSnapshot tilt,
    int? timestampMs,
  }) {
    final sendPort = _workerSendPort;
    if (_isDisposed || sendPort == null || _inFlightCompleter != null) {
      return Future<QualityEvaluation?>.value(null);
    }

    final id = _nextRequestId++;
    final completer = Completer<QualityEvaluation?>();
    _inFlightId = id;
    _inFlightCompleter = completer;

    sendPort.send(
      _AnalyzeRequest(
        id: id,
        roiData: TransferableTypedData.fromList(<Uint8List>[frame.roiLuma]),
        roiWidth: frame.roiWidth,
        roiHeight: frame.roiHeight,
        coarseData:
            TransferableTypedData.fromList(<Uint8List>[frame.coarseLuma]),
        coarseWidth: frame.coarseWidth,
        coarseHeight: frame.coarseHeight,
        sourceWidth: frame.sourceWidth,
        sourceHeight: frame.sourceHeight,
        rawMinY: frame.rawMinY,
        rawMaxY: frame.rawMaxY,
        usedLimitedRangeLut: frame.usedLimitedRangeLut,
        tilt: tilt,
        timestampMs: timestampMs ?? DateTime.now().millisecondsSinceEpoch,
      ),
    );

    return completer.future;
  }

  /// Updates thresholds or rule ordering live inside the worker isolate.
  void updateConfig(QualityGateConfig config) {
    if (_isDisposed) return;
    _workerSendPort?.send(_UpdateConfigRequest(config));
  }

  /// Clears hysteresis and consecutive-pass counters inside the worker isolate.
  void reset() {
    if (_isDisposed) return;
    _workerSendPort?.send(const _ResetRequest());
  }

  /// Cleanly shuts down the background isolate and releases ports.
  Future<void> dispose() async {
    if (_isDisposed) return;
    _isDisposed = true;

    final pending = _inFlightCompleter;
    _inFlightCompleter = null;
    _inFlightId = -1;
    if (pending != null && !pending.isCompleted) {
      pending.complete(null);
    }

    _workerSendPort?.send(const _ShutdownRequest());
    _workerSendPort = null;

    await _subscription?.cancel();
    _subscription = null;
    _receivePort?.close();
    _receivePort = null;

    _isolate?.kill(priority: Isolate.immediate);
    _isolate = null;
  }
}

void _workerEntryPoint(_WorkerInitMessage init) {
  final commandPort = ReceivePort();
  final pipeline = QualityGatePipeline.fromConfig(init.initialConfig);
  init.replyPort.send(commandPort.sendPort);

  commandPort.listen((dynamic message) {
    if (message is _AnalyzeRequest) {
      final roiBytes = message.roiData.materialize().asUint8List();
      final coarseBytes = message.coarseData.materialize().asUint8List();
      final frame = LumaFrame(
        roiLuma: roiBytes,
        roiWidth: message.roiWidth,
        roiHeight: message.roiHeight,
        coarseLuma: coarseBytes,
        coarseWidth: message.coarseWidth,
        coarseHeight: message.coarseHeight,
        sourceWidth: message.sourceWidth,
        sourceHeight: message.sourceHeight,
        rawMinY: message.rawMinY,
        rawMaxY: message.rawMaxY,
        usedLimitedRangeLut: message.usedLimitedRangeLut,
      );
      final evaluation = pipeline.evaluate(
        frame: frame,
        tilt: message.tilt,
        timestampMs: message.timestampMs,
      );
      init.replyPort.send(_AnalyzeResponse(id: message.id, evaluation: evaluation));
    } else if (message is _UpdateConfigRequest) {
      pipeline.updateConfig(message.config);
    } else if (message is _ResetRequest) {
      pipeline.reset();
    } else if (message is _ShutdownRequest) {
      commandPort.close();
    }
  });
}

class _WorkerInitMessage {
  const _WorkerInitMessage({
    required this.replyPort,
    required this.initialConfig,
  });

  final SendPort replyPort;
  final QualityGateConfig initialConfig;
}

class _AnalyzeRequest {
  const _AnalyzeRequest({
    required this.id,
    required this.roiData,
    required this.roiWidth,
    required this.roiHeight,
    required this.coarseData,
    required this.coarseWidth,
    required this.coarseHeight,
    required this.sourceWidth,
    required this.sourceHeight,
    required this.rawMinY,
    required this.rawMaxY,
    required this.usedLimitedRangeLut,
    required this.tilt,
    required this.timestampMs,
  });

  final int id;
  final TransferableTypedData roiData;
  final int roiWidth;
  final int roiHeight;
  final TransferableTypedData coarseData;
  final int coarseWidth;
  final int coarseHeight;
  final int sourceWidth;
  final int sourceHeight;
  final int rawMinY;
  final int rawMaxY;
  final bool usedLimitedRangeLut;
  final TiltSnapshot tilt;
  final int timestampMs;
}

class _AnalyzeResponse {
  const _AnalyzeResponse({
    required this.id,
    required this.evaluation,
  });

  final int id;
  final QualityEvaluation evaluation;
}

class _UpdateConfigRequest {
  const _UpdateConfigRequest(this.config);

  final QualityGateConfig config;
}

class _ResetRequest {
  const _ResetRequest();
}

class _ShutdownRequest {
  const _ShutdownRequest();
}
