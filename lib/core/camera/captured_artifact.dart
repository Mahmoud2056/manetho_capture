import 'package:camera/camera.dart';

import '../quality/quality_models.dart';

/// Photo captured after passing the quality gate, paired with the exact metrics
/// evaluated immediately prior to capture.
class CapturedArtifact {
  const CapturedArtifact({
    required this.file,
    required this.evaluation,
    required this.mode,
    required this.capturedAt,
  });

  final XFile file;
  final QualityEvaluation evaluation;
  final CaptureMode mode;
  final DateTime capturedAt;
}
