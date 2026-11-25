import 'package:flutter/material.dart';

import '../../../core/quality/quality.dart';

/// Single top guidance pill showing either the highest-priority failing rule,
/// stabilizing debounce progress, sensor fallback status, or ready state.
class GuidanceBanner extends StatelessWidget {
  const GuidanceBanner({
    super.key,
    required this.evaluation,
    required this.sensorUnavailable,
    required this.isCapturing,
  });

  final QualityEvaluation? evaluation;
  final bool sensorUnavailable;
  final bool isCapturing;

  @override
  Widget build(BuildContext context) {
    final _BannerStyle style = _resolveStyle();

    return AnimatedContainer(
      duration: const Duration(milliseconds: 160),
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
      decoration: BoxDecoration(
        color: style.background,
        borderRadius: BorderRadius.circular(24),
        border: Border.all(color: style.border, width: 1.2),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(style.icon, size: 17, color: style.foreground),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              style.message,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: style.foreground,
                fontSize: 13.5,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }

  _BannerStyle _resolveStyle() {
    if (isCapturing) {
      return const _BannerStyle(
        message: 'Capturing photo...',
        icon: Icons.camera_alt,
        background: Color(0xCC1E293B),
        border: Color(0xFF60A5FA),
        foreground: Colors.white,
      );
    }

    if (sensorUnavailable) {
      return const _BannerStyle(
        message: 'Level sensor unavailable',
        icon: Icons.sensors_off,
        background: Color(0xCC7F1D1D),
        border: Color(0xFFEF4444),
        foreground: Colors.white,
      );
    }

    final eval = evaluation;
    if (eval == null) {
      return const _BannerStyle(
        message: 'Analyzing frame...',
        icon: Icons.hourglass_top_rounded,
        background: Color(0xBB111827),
        border: Color(0xFF4B5563),
        foreground: Color(0xFFE5E7EB),
      );
    }

    final failure = eval.primaryFailure;
    if (failure != null) {
      return _BannerStyle(
        message: failure.guidance,
        icon: _iconForRule(failure.ruleId),
        background: const Color(0xCC7C2D12),
        border: const Color(0xFFF97316),
        foreground: Colors.white,
      );
    }

    if (!eval.canCapture) {
      return _BannerStyle(
        message:
            'Hold steady (${eval.consecutivePassFrames}/${eval.requiredPassFrames})',
        icon: Icons.center_focus_strong,
        background: const Color(0xCC78350F),
        border: const Color(0xFFF59E0B),
        foreground: Colors.white,
      );
    }

    return const _BannerStyle(
      message: 'Ready to capture',
      icon: Icons.check_circle,
      background: Color(0xCC14532D),
      border: Color(0xFF22C55E),
      foreground: Colors.white,
    );
  }

  IconData _iconForRule(String ruleId) {
    switch (ruleId) {
      case GlareRule.ruleId:
        return Icons.wb_sunny_outlined;
      case TooDarkRule.ruleId:
        return Icons.brightness_3;
      case TiltRule.ruleId:
        return Icons.screen_rotation_alt;
      case BlurryRule.ruleId:
        return Icons.blur_on;
      default:
        return Icons.warning_amber_rounded;
    }
  }
}

class _BannerStyle {
  const _BannerStyle({
    required this.message,
    required this.icon,
    required this.background,
    required this.border,
    required this.foreground,
  });

  final String message;
  final IconData icon;
  final Color background;
  final Color border;
  final Color foreground;
}
