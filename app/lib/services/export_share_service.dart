import 'dart:typed_data';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart' show PlatformException;
import 'package:flutter/widgets.dart'
    show BuildContext, Offset, Rect, RenderBox, RenderObject;
import 'package:share_plus/share_plus.dart';

/// Outcome of a user-initiated local export save/share action.
enum ExportShareOutcome {
  shared,
  dismissed,
  unavailable,
  failed,
}

/// Structured result returned by [ExportShareHandler] and [ExportShareService].
class ExportShareResult {
  const ExportShareResult({
    required this.outcome,
    required this.message,
    this.byteLength = 0,
  });

  final ExportShareOutcome outcome;
  final String message;
  final int byteLength;

  bool get isShared => outcome == ExportShareOutcome.shared;
  bool get isDismissed => outcome == ExportShareOutcome.dismissed;
}

/// Injectable handler signature for sharing/saving local export bytes.
///
/// Allows widget tests to verify exact PNG/SVG bytes, MIME type, sanitized
/// filename, and iPad popover origin without invoking platform channels.
typedef ExportShareHandler = Future<ExportShareResult> Function({
  required Uint8List bytes,
  required String fileName,
  required String mimeType,
  String? subject,
  Rect? sharePositionOrigin,
});

/// Sanitizes an arbitrary project title and extension into a safe export
/// filename free of path separators and non-alphanumeric characters.
///
/// Defaults to `peel-design.<ext>` if [title] contains no usable characters.
String sanitizeExportFileName(String title, String ext) {
  final String cleanExt = ext
      .trim()
      .replaceFirst(RegExp(r'^\.+'), '')
      .replaceAll(RegExp(r'[^A-Za-z0-9]'), '')
      .toLowerCase();
  final String safeExt = cleanExt.isEmpty ? 'bin' : cleanExt;

  final String normalized = title
      .trim()
      .replaceAll(RegExp(r'[/\\]+'), '-')
      .replaceAll(RegExp(r'[^A-Za-z0-9_-]+'), '-')
      .replaceAll(RegExp(r'-+'), '-')
      .replaceAll(RegExp(r'^[-_]+|[-_]+$'), '')
      .toLowerCase();

  String baseName = normalized.isEmpty ? 'peel-design' : normalized;
  if (baseName.length > 64) {
    baseName = baseName.substring(0, 64).replaceAll(RegExp(r'[-_]+$'), '');
    if (baseName.isEmpty) {
      baseName = 'peel-design';
    }
  }

  return '$baseName.$safeExt';
}

/// Cross-platform save/share service for locally rendered PNG and SVG exports.
abstract final class ExportShareService {
  /// Computes a safe screen-space [Rect] from [context] for iPad
  /// `UIActivityViewController` popover anchoring.
  static Rect? sharePositionOriginFromContext(BuildContext? context) {
    if (context == null) return null;
    final RenderObject? renderObject = context.findRenderObject();
    if (renderObject is RenderBox &&
        renderObject.hasSize &&
        renderObject.size.width > 0 &&
        renderObject.size.height > 0) {
      final Offset origin = renderObject.localToGlobal(Offset.zero);
      return origin & renderObject.size;
    }
    return null;
  }

  /// Shares or saves [bytes] via `share_plus` with explicit MIME type,
  /// filename, and optional iPad popover [sharePositionOrigin].
  static Future<ExportShareResult> shareBytes({
    required Uint8List bytes,
    required String fileName,
    required String mimeType,
    String? subject,
    Rect? sharePositionOrigin,
  }) async {
    if (bytes.isEmpty) {
      return const ExportShareResult(
        outcome: ExportShareOutcome.failed,
        message: 'No export bytes were generated.',
      );
    }

    try {
      final XFile file = XFile.fromData(
        bytes,
        mimeType: mimeType,
        name: fileName,
      );
      final ShareResult result = await Share.shareXFiles(
        <XFile>[file],
        subject: subject,
        sharePositionOrigin: sharePositionOrigin,
      );

      switch (result.status) {
        case ShareResultStatus.success:
          return ExportShareResult(
            outcome: ExportShareOutcome.shared,
            message: 'Shared $fileName (${bytes.length} bytes).',
            byteLength: bytes.length,
          );
        case ShareResultStatus.dismissed:
          return ExportShareResult(
            outcome: ExportShareOutcome.dismissed,
            message: 'Export cancelled.',
            byteLength: bytes.length,
          );
        case ShareResultStatus.unavailable:
          return ExportShareResult(
            outcome: ExportShareOutcome.unavailable,
            message: kIsWeb
                ? 'Direct file sharing is unavailable in this browser. Use Preview SVG or Copy SVG as a fallback.'
                : 'System share sheet is unavailable on this device.',
            byteLength: bytes.length,
          );
      }
    } on PlatformException catch (error) {
      return ExportShareResult(
        outcome: ExportShareOutcome.failed,
        message: error.message ?? 'Export share failed (${error.code}).',
        byteLength: bytes.length,
      );
    } catch (error) {
      return ExportShareResult(
        outcome: ExportShareOutcome.failed,
        message: 'Export share failed: $error',
        byteLength: bytes.length,
      );
    }
  }
}
