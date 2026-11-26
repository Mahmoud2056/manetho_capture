import 'dart:io';

import 'package:flutter/material.dart';

import '../../../core/camera/captured_artifact.dart';
import '../../../core/quality/quality_models.dart';

/// Post-capture review screen with pinch-to-zoom inspection, exact saved photo
/// dimensions (EXIF-oriented W × H, MP, file size, capture ms), recorded gate
/// metrics, and an instant Retake action.
class CapturedPreviewScreen extends StatelessWidget {
  const CapturedPreviewScreen({
    super.key,
    required this.artifact,
  });

  final CapturedArtifact artifact;

  @override
  Widget build(BuildContext context) {
    final photo = artifact.photo;
    final eval = artifact.evaluation;
    final file = File(photo.path);

    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: const Text('Captured Frame'),
        centerTitle: true,
      ),
      body: SafeArea(
        child: Column(
          children: [
            Expanded(
              child: InteractiveViewer(
                minScale: 1.0,
                maxScale: 6.0,
                child: Center(
                  child: Image.file(
                    file,
                    fit: BoxFit.contain,
                    errorBuilder: (_, _, _) => const Text(
                      'Could not load captured image',
                      style: TextStyle(color: Colors.white70),
                    ),
                  ),
                ),
              ),
            ),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
              decoration: const BoxDecoration(
                color: Color(0xFF111827),
                border: Border(top: BorderSide(color: Colors.white12)),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      const Icon(
                        Icons.verified,
                        color: Color(0xFF22C55E),
                        size: 18,
                      ),
                      const SizedBox(width: 6),
                      const Text(
                        'All quality checks passed',
                        style: TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.w600,
                          fontSize: 13.5,
                        ),
                      ),
                      const Spacer(),
                      Text(
                        artifact.mode == CaptureMode.flat ? 'FLAT' : 'WALL',
                        style: const TextStyle(
                          color: Color(0xFF93C5FD),
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    children: [
                      _StatPill(
                        label: 'Photo',
                        value:
                            '${photo.width}×${photo.height} (${photo.megapixels.toStringAsFixed(1)} MP)',
                        highlight: true,
                      ),
                      _StatPill(
                        label: 'Size',
                        value: _formatFileSize(photo.fileSizeBytes),
                        highlight: true,
                      ),
                      _StatPill(
                        label: 'Capture',
                        value: '${photo.captureTimeMs}ms',
                      ),
                      _StatPill(
                        label: 'Glare',
                        value:
                            '${(eval.clippedHighlightRatio * 100).toStringAsFixed(1)}%',
                      ),
                      _StatPill(
                        label: 'Luma',
                        value: eval.roiMeanLuma.toStringAsFixed(1),
                      ),
                      _StatPill(
                        label: 'Tilt',
                        value: '${eval.tiltDegrees.toStringAsFixed(1)}°',
                      ),
                      _StatPill(
                        label: 'RawSharp',
                        value: eval.rawSharpness.toStringAsFixed(0),
                      ),
                      _StatPill(
                        label: 'NormSharp',
                        value: eval.normalizedSharpness.toStringAsFixed(0),
                      ),
                      _StatPill(
                        label: 'Range',
                        value:
                            '${eval.rawMinY}..${eval.rawMaxY} ${eval.usedLimitedRangeLut ? "(LUT)" : "(FULL)"}',
                      ),
                    ],
                  ),
                  const SizedBox(height: 12),
                  Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: () => Navigator.of(context).pop(false),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: Colors.white,
                            side: const BorderSide(color: Colors.white38),
                            padding: const EdgeInsets.symmetric(vertical: 13),
                          ),
                          icon: const Icon(Icons.refresh),
                          label: const Text('Retake'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: FilledButton.icon(
                          onPressed: () {
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text('Saved: ${photo.path}'),
                                duration: const Duration(seconds: 3),
                              ),
                            );
                          },
                          style: FilledButton.styleFrom(
                            backgroundColor: const Color(0xFF22C55E),
                            foregroundColor: Colors.black,
                            padding: const EdgeInsets.symmetric(vertical: 13),
                          ),
                          icon: const Icon(Icons.check),
                          label: const Text('Keep'),
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  static String _formatFileSize(int bytes) {
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
    }
    if (bytes >= 1024) {
      return '${(bytes / 1024).toStringAsFixed(0)} KB';
    }
    return '$bytes B';
  }
}

class _StatPill extends StatelessWidget {
  const _StatPill({
    required this.label,
    required this.value,
    this.highlight = false,
  });

  final String label;
  final String value;
  final bool highlight;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: highlight
            ? const Color(0xFF1E3A8A).withValues(alpha: 0.45)
            : Colors.white.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(8),
        border: highlight
            ? Border.all(color: const Color(0xFF60A5FA).withValues(alpha: 0.5))
            : null,
      ),
      child: Text(
        '$label: $value',
        style: const TextStyle(
          fontFamily: 'monospace',
          color: Colors.white,
          fontSize: 11.5,
        ),
      ),
    );
  }
}
