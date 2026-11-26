import '../quality/quality_models.dart';
import 'native_camera_models.dart';

/// Full-resolution photo captured after passing the quality gate, paired with
/// the exact low-res quality metrics evaluated immediately prior to capture.
class CapturedArtifact {
  const CapturedArtifact({
    required this.photo,
    required this.evaluation,
    required this.mode,
    required this.capturedAt,
  });

  final NativeCapturedPhoto photo;
  final QualityEvaluation evaluation;
  final CaptureMode mode;
  final DateTime capturedAt;
}
