import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../models/layer_model.dart';
import '../models/project_model.dart';
import '../theme/peel_theme.dart';
import 'auth_http_transport.dart';
import 'auth_service.dart';

/// Supported AI generation modes matching `POST /api/v1/generate` and
/// `POST /api/v1/generate/jobs`.
enum GenerateMode {
  svgLayering('svg_layering', 'SVG Layers'),
  rasterDecompose('raster_decompose', 'PNG Layers'),
  layerEdit('layer_edit', 'Layer Edit');

  const GenerateMode(this.apiValue, this.displayLabel);
  final String apiValue;
  final String displayLabel;

  static GenerateMode? fromApiValue(String? raw) {
    switch (raw) {
      case 'svg_layering':
        return GenerateMode.svgLayering;
      case 'raster_decompose':
        return GenerateMode.rasterDecompose;
      case 'layer_edit':
        return GenerateMode.layerEdit;
      default:
        return null;
    }
  }
}

/// Lifecycle status for a background generation job.
enum GenerateJobStatus {
  queued('queued'),
  running('running'),
  succeeded('succeeded'),
  failed('failed');

  const GenerateJobStatus(this.apiValue);
  final String apiValue;

  bool get isActive =>
      this == GenerateJobStatus.queued || this == GenerateJobStatus.running;

  bool get isTerminal =>
      this == GenerateJobStatus.succeeded || this == GenerateJobStatus.failed;

  static GenerateJobStatus? fromApiValue(String? raw) {
    switch (raw) {
      case 'queued':
        return GenerateJobStatus.queued;
      case 'running':
        return GenerateJobStatus.running;
      case 'succeeded':
        return GenerateJobStatus.succeeded;
      case 'failed':
        return GenerateJobStatus.failed;
      default:
        return null;
    }
  }
}

/// Live quota snapshot returned by `POST /api/v1/generate`.
class GenerateQuota {
  const GenerateQuota({
    required this.dailyUsed,
    required this.dailyLimit,
    required this.dailyRemaining,
    required this.monthlyUsed,
    required this.monthlyLimit,
    this.monthlyRemaining,
    this.resetAt,
  });

  final int dailyUsed;
  final int dailyLimit;
  final int dailyRemaining;
  final String? resetAt;
  final int monthlyUsed;
  final int monthlyLimit;
  final int? monthlyRemaining;

  /// Effective shared monthly remaining calls, falling back to cap - used when
  /// older backend payloads omit `monthly_remaining`.
  int get effectiveMonthlyRemaining {
    final int? explicit = monthlyRemaining;
    if (explicit != null) {
      return explicit < 0 ? 0 : explicit;
    }
    return (monthlyLimit - monthlyUsed).clamp(0, monthlyLimit);
  }
}

/// Live quota & availability snapshot returned by `GET /api/v1/quota/status`.
class QuotaStatusSnapshot {
  const QuotaStatusSnapshot({
    required this.dailyLimit,
    required this.dailyUsed,
    required this.dailyRemaining,
    required this.monthlyGlobalCap,
    required this.monthlyGlobalUsed,
    required this.monthlyRemaining,
    required this.generationEnabled,
    this.resetAt,
    this.failClosedReason,
    this.unitPriceConfigured = true,
  });

  final int dailyLimit;
  final int dailyUsed;
  final int dailyRemaining;
  final int monthlyGlobalCap;
  final int monthlyGlobalUsed;
  final int monthlyRemaining;
  final bool generationEnabled;
  final String? resetAt;
  final String? failClosedReason;
  final bool unitPriceConfigured;
}

/// Outcome of a `GET /api/v1/quota/status` request. Always fails closed on error.
class QuotaStatusResult {
  const QuotaStatusResult.success(this.status)
      : isSuccess = true,
        statusCode = 200,
        message = 'Quota status synced.';

  const QuotaStatusResult.failed({
    required this.message,
    this.statusCode,
  })  : isSuccess = false,
        status = null;

  final bool isSuccess;
  final QuotaStatusSnapshot? status;
  final int? statusCode;
  final String message;
}

/// Client-side upload validation result for PNG / JPEG images.
class ImageUploadValidation {
  const ImageUploadValidation.valid({
    required this.mimeType,
    required this.byteLength,
  })  : isValid = true,
        errorMessage = null;

  const ImageUploadValidation.invalid(this.errorMessage)
      : isValid = false,
        mimeType = null,
        byteLength = 0;

  final bool isValid;
  final String? mimeType;
  final int byteLength;
  final String? errorMessage;
}

/// Outcome of a `POST /api/v1/generate` request. Always fails closed on error.
class GenerateResult {
  const GenerateResult.success({
    required this.project,
    required this.mode,
    this.quota,
    this.svgMarkup,
    this.previewPngBase64,
  })  : isSuccess = true,
        message = 'Design generated.',
        statusCode = 200,
        resetAt = null,
        isTimeout = false;

  const GenerateResult.failed({
    required this.message,
    this.statusCode,
    this.resetAt,
    this.isTimeout = false,
  })  : isSuccess = false,
        project = null,
        mode = null,
        quota = null,
        svgMarkup = null,
        previewPngBase64 = null;

  final bool isSuccess;
  final StudioProject? project;
  final GenerateMode? mode;
  final GenerateQuota? quota;
  final String? svgMarkup;
  final String? previewPngBase64;
  final String message;
  final int? statusCode;
  final String? resetAt;
  final bool isTimeout;
}

/// Sanitized generation payload returned inside `GenerateJobDetail.result`.
class GenerateResponse {
  const GenerateResponse({
    required this.mode,
    required this.aspectPreset,
    required this.canvasWidth,
    required this.canvasHeight,
    required this.layers,
    this.svgMarkup,
    this.previewPngBase64,
    this.quota,
  });

  final GenerateMode mode;
  final AspectPreset aspectPreset;
  final int canvasWidth;
  final int canvasHeight;
  final String? svgMarkup;
  final String? previewPngBase64;
  final List<CanvasLayer> layers;
  final GenerateQuota? quota;

  /// Parses a contract `GenerateResponse` JSON map (supporting `svg_layering`,
  /// `raster_decompose`, and `layer_edit`).
  factory GenerateResponse.fromJson(
    Map<String, dynamic> json, {
    GenerateMode fallbackMode = GenerateMode.svgLayering,
    AspectPreset fallbackPreset = AspectPreset.square1x1,
  }) {
    final GenerateResponse? parsed = GenerateService.parseGenerateResponseMap(
      json,
      fallbackMode: fallbackMode,
      fallbackPreset: fallbackPreset,
    );
    if (parsed == null) {
      throw const FormatException('Invalid GenerateResponse payload.');
    }
    return parsed;
  }

  StudioProject toStudioProject({
    String id = '',
    String? promptTitle,
    DateTime? updatedAt,
  }) {
    return StudioProject(
      id: id,
      title: GenerateService.titleFromPrompt(
        promptTitle ?? '',
        mode,
        aspectPreset,
      ),
      preset: aspectPreset,
      backgroundColor: const Color(0xFFFFFFFF),
      layers: List<CanvasLayer>.unmodifiable(layers),
      updatedAt: (updatedAt ?? DateTime.now()).toUtc(),
    );
  }
}

/// Summary metadata for a server-managed background generation job.
class GenerateJobSummary {
  const GenerateJobSummary({
    required this.jobId,
    required this.idempotencyKey,
    required this.status,
    required this.mode,
    required this.aspectRatio,
    required this.promptPreview,
    required this.hasUpload,
    required this.createdAt,
    required this.updatedAt,
    this.stylePreset,
    this.startedAt,
    this.completedAt,
    this.expiresAt,
    this.durationMs,
    this.layerCount,
    this.errorCode,
    this.errorMessage,
    this.quota,
    this.targetProjectId,
    this.targetLayerId,
    this.targetLayerName,
  });

  final String jobId;
  final String idempotencyKey;
  final GenerateJobStatus status;
  final GenerateMode mode;
  final String aspectRatio;
  final String promptPreview;
  final String? stylePreset;
  final bool hasUpload;
  final String createdAt;
  final String updatedAt;
  final String? startedAt;
  final String? completedAt;
  final String? expiresAt;
  final int? durationMs;
  final int? layerCount;
  final String? errorCode;
  final String? errorMessage;
  final GenerateQuota? quota;
  final String? targetProjectId;
  final String? targetLayerId;
  final String? targetLayerName;

  AspectPreset get aspectPreset => GenerateService.parseAspectPreset(
        aspectRatio,
        fallback: AspectPreset.square1x1,
      );
}

/// Full detail for a background generation job including `result` when succeeded.
class GenerateJobDetail extends GenerateJobSummary {
  const GenerateJobDetail({
    required super.jobId,
    required super.idempotencyKey,
    required super.status,
    required super.mode,
    required super.aspectRatio,
    required super.promptPreview,
    required super.hasUpload,
    required super.createdAt,
    required super.updatedAt,
    super.stylePreset,
    super.startedAt,
    super.completedAt,
    super.expiresAt,
    super.durationMs,
    super.layerCount,
    super.errorCode,
    super.errorMessage,
    super.quota,
    super.targetProjectId,
    super.targetLayerId,
    super.targetLayerName,
    this.result,
  });

  final GenerateResponse? result;
}

/// Outcome of `POST /api/v1/generate/jobs` or `GET /api/v1/generate/jobs/{job_id}`.
class GenerateJobResult {
  const GenerateJobResult.success({
    required this.job,
    this.detail,
    this.statusCode = 200,
  })  : isSuccess = true,
        message = 'Job status synced.',
        resetAt = null,
        isNetworkError = false,
        isTimeout = false;

  const GenerateJobResult.failed({
    required this.message,
    this.statusCode,
    this.resetAt,
    this.isNetworkError = false,
    this.isTimeout = false,
  })  : isSuccess = false,
        job = null,
        detail = null;

  final bool isSuccess;
  final GenerateJobSummary? job;
  final GenerateJobDetail? detail;
  final int? statusCode;
  final String message;
  final String? resetAt;
  final bool isNetworkError;
  final bool isTimeout;
}

/// Outcome of `GET /api/v1/generate/jobs`.
class GenerateJobListResult {
  const GenerateJobListResult.success(this.jobs)
      : isSuccess = true,
        statusCode = 200,
        message = 'Background jobs synced.',
        isNetworkError = false,
        isTimeout = false;

  const GenerateJobListResult.failed({
    required this.message,
    this.statusCode,
    this.isNetworkError = false,
    this.isTimeout = false,
  })  : isSuccess = false,
        jobs = const <GenerateJobSummary>[];

  final bool isSuccess;
  final List<GenerateJobSummary> jobs;
  final int? statusCode;
  final String message;
  final bool isNetworkError;
  final bool isTimeout;
}

/// Client for Peel Studio's `POST /api/v1/generate` endpoint.
///
/// Guarantees:
/// - Cross-platform Web + iOS via injectable [AuthHttpTransport] (`package:http`).
/// - Enforces HTTPS for remote servers (reusing [AuthService.validateApiBaseUrl]).
/// - Default timeout of 330 seconds (>= 300s) with zero silent retries or fake fallbacks.
/// - Strictly parses contract JSON into [StudioProject] with pre-decoded PNG bytes.
class GenerateService {
  GenerateService({
    String? apiBaseUrl,
    AuthHttpTransport? transport,
    this.timeout = defaultTimeout,
  })  : apiBaseUrl = AuthService.normalizeApiBaseUrl(
          apiBaseUrl ??
              const String.fromEnvironment(
                'PEEL_API_BASE_URL',
                defaultValue: '',
              ),
        ),
        _transport = transport ?? HttpAuthTransport(timeout: timeout);

  static const Duration defaultTimeout = Duration(seconds: 330);
  static const Duration quotaStatusTimeout = Duration(seconds: 15);
  static const Duration jobSubmitTimeout = Duration(seconds: 30);
  static const Duration jobListTimeout = Duration(seconds: 15);
  static const Duration jobDetailTimeout = Duration(seconds: 30);
  static const int maxPromptLength = 1500;
  static const int maxStylePresetLength = 64;
  static const int maxTargetLayerNameLength = 120;
  static const int maxImageBytes = 5 * 1024 * 1024; // 5,242,880 bytes

  static final RegExp _base64Pattern = RegExp(r'^[A-Za-z0-9+/]*={0,2}$');
  static final RegExp _idempotencyKeyPattern =
      RegExp(r'^[A-Za-z0-9._:-]{8,128}$');
  static final RegExp _targetIdPattern = RegExp(r'^[A-Za-z0-9._:-]{1,128}$');
  static int _idempotencyCounter = 0;

  /// Generates a client-scoped idempotency key matching `^[A-Za-z0-9._:-]{8,128}$`.
  static String generateIdempotencyKey() {
    _idempotencyCounter += 1;
    return 'peel-${DateTime.now().toUtc().microsecondsSinceEpoch}-$_idempotencyCounter';
  }

  static const List<String> _monthAbbreviations = <String>[
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];

  final String apiBaseUrl;
  final AuthHttpTransport _transport;
  final Duration timeout;

  /// Whether a valid secure API base URL is configured.
  bool get isConfigured => AuthService.validateApiBaseUrl(apiBaseUrl);

  /// Formats an ISO-8601 UTC `reset_at` timestamp into a concise creator-friendly label.
  static String? formatResetTimeUtc(String? rawResetAt) {
    if (rawResetAt == null) return null;
    final String trimmed = rawResetAt.trim();
    if (trimmed.isEmpty) return null;
    final DateTime? parsed = DateTime.tryParse(trimmed)?.toUtc();
    if (parsed == null) return null;
    final String month = _monthAbbreviations[parsed.month - 1];
    final String hh = parsed.hour.toString().padLeft(2, '0');
    final String mm = parsed.minute.toString().padLeft(2, '0');
    return '$month ${parsed.day}, $hh:$mm UTC';
  }

  /// Returns `true` when [rawResetAt] is a valid timestamp at or before [now].
  static bool hasResetPassed(String? rawResetAt, {DateTime? now}) {
    if (rawResetAt == null) return false;
    final DateTime? parsed = DateTime.tryParse(rawResetAt.trim())?.toUtc();
    if (parsed == null) return false;
    final DateTime current = (now ?? DateTime.now()).toUtc();
    return !current.isBefore(parsed);
  }

  /// Fetches live quota & availability truth from `GET /api/v1/quota/status`.
  Future<QuotaStatusResult> fetchQuotaStatus({
    required String accessToken,
    Duration? requestTimeout,
  }) async {
    if (!isConfigured) {
      return const QuotaStatusResult.failed(
        message: 'Cloud AI status is not connected in this preview build.',
      );
    }

    final String trimmedToken = accessToken.trim();
    if (trimmedToken.isEmpty) {
      return const QuotaStatusResult.failed(
        statusCode: 401,
        message:
            'Your studio session has expired. Please sign in again with your Google account.',
      );
    }

    final Duration effectiveTimeout = requestTimeout ?? quotaStatusTimeout;
    try {
      final Uri uri = Uri.parse('$apiBaseUrl/api/v1/quota/status');
      final AuthHttpResponse response = await _transport
          .send(
            method: 'GET',
            uri: uri,
            headers: <String, String>{
              'Authorization': 'Bearer $trimmedToken',
              'Accept': 'application/json',
            },
          )
          .timeout(effectiveTimeout);

      return _parseQuotaStatusResponse(response);
    } on TimeoutException {
      return const QuotaStatusResult.failed(
        message:
            'Checking AI status timed out. Check your connection and try again.',
      );
    } catch (_) {
      return const QuotaStatusResult.failed(
        message:
            'We couldn\u2019t check AI status right now. Check your connection and try again.',
      );
    }
  }

  QuotaStatusResult _parseQuotaStatusResponse(AuthHttpResponse response) {
    if (response.statusCode >= 200 && response.statusCode < 300) {
      try {
        final Object? decoded = jsonDecode(response.body);
        if (decoded is! Map<String, dynamic>) {
          return const QuotaStatusResult.failed(
            statusCode: 502,
            message: 'Received an unexpected AI status response. Please retry.',
          );
        }
        final Object? rawEnabled = decoded['generation_enabled'];
        final Object? rawDailyRemaining = decoded['daily_remaining'];
        if (rawEnabled is! bool && rawDailyRemaining is! num) {
          return const QuotaStatusResult.failed(
            statusCode: 502,
            message: 'AI status response was incomplete. Please retry.',
          );
        }

        final bool generationEnabled = rawEnabled is bool ? rawEnabled : false;
        final int dailyLimit =
            _toInt(decoded['daily_limit'], fallback: 15).clamp(0, 10000);
        final int dailyUsed =
            _toInt(decoded['daily_used'], fallback: 0).clamp(0, 10000);
        final int dailyRemaining = _toInt(
          decoded['daily_remaining'],
          fallback: (dailyLimit - dailyUsed).clamp(0, dailyLimit),
        ).clamp(0, dailyLimit);
        final int monthlyGlobalCap =
            _toInt(decoded['monthly_global_cap'], fallback: 100)
                .clamp(0, 100000);
        final int monthlyGlobalUsed =
            _toInt(decoded['monthly_global_used'], fallback: 0)
                .clamp(0, 100000);

        final int monthlyRemaining;
        final Object? rawMonthlyRemaining = decoded['monthly_remaining'];
        if (rawMonthlyRemaining is num && rawMonthlyRemaining.isFinite) {
          final int parsed = rawMonthlyRemaining.toInt();
          monthlyRemaining = parsed < 0 ? 0 : parsed;
        } else if (!generationEnabled) {
          monthlyRemaining = 0;
        } else {
          monthlyRemaining =
              (monthlyGlobalCap - monthlyGlobalUsed).clamp(0, monthlyGlobalCap);
        }

        final String? resetAt = _nonEmptyString(decoded['reset_at']);
        final String? failClosedReason =
            _nonEmptyString(decoded['fail_closed_reason']);
        final bool unitPriceConfigured = decoded['unit_price_configured'] is bool
            ? decoded['unit_price_configured'] as bool
            : true;

        return QuotaStatusResult.success(
          QuotaStatusSnapshot(
            dailyLimit: dailyLimit,
            dailyUsed: dailyUsed,
            dailyRemaining: dailyRemaining,
            monthlyGlobalCap: monthlyGlobalCap,
            monthlyGlobalUsed: monthlyGlobalUsed,
            monthlyRemaining: monthlyRemaining,
            generationEnabled: generationEnabled,
            resetAt: resetAt,
            failClosedReason: failClosedReason,
            unitPriceConfigured: unitPriceConfigured,
          ),
        );
      } catch (_) {
        return const QuotaStatusResult.failed(
          statusCode: 502,
          message: 'We couldn\u2019t read AI status right now. Please retry.',
        );
      }
    }

    if (response.statusCode == 401) {
      return const QuotaStatusResult.failed(
        statusCode: 401,
        message:
            'Your studio session has expired. Please sign in again with your Google account.',
      );
    }
    if (response.statusCode == 403) {
      return const QuotaStatusResult.failed(
        statusCode: 403,
        message: 'AI generation is available only for invited Google accounts.',
      );
    }
    return QuotaStatusResult.failed(
      statusCode: response.statusCode,
      message:
          'AI status is temporarily unavailable. Check your connection and try again.',
    );
  }

  /// Detects `'image/png'` or `'image/jpeg'` from raw file magic bytes.
  static String? detectImageMimeType(Uint8List bytes) {
    if (bytes.length >= 8 &&
        bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0D &&
        bytes[5] == 0x0A &&
        bytes[6] == 0x1A &&
        bytes[7] == 0x0A) {
      return 'image/png';
    }
    if (bytes.length >= 3 &&
        bytes[0] == 0xFF &&
        bytes[1] == 0xD8 &&
        bytes[2] == 0xFF) {
      return 'image/jpeg';
    }
    return null;
  }

  /// Validates an uploaded image before encoding and sending to the server.
  static ImageUploadValidation validateUploadBytes(Uint8List bytes) {
    if (bytes.isEmpty) {
      return const ImageUploadValidation.invalid(
        'The selected image appears to be empty. Please choose another PNG or JPEG file.',
      );
    }
    if (bytes.length > maxImageBytes) {
      return const ImageUploadValidation.invalid(
        'That image is larger than the 5 MB limit. Please choose a smaller PNG or JPEG image.',
      );
    }
    final String? detectedMime = detectImageMimeType(bytes);
    if (detectedMime == null) {
      return const ImageUploadValidation.invalid(
        'Only PNG and JPEG images are supported right now. Please choose a .png or .jpg file.',
      );
    }
    return ImageUploadValidation.valid(
      mimeType: detectedMime,
      byteLength: bytes.length,
    );
  }

  /// Validates and decodes a base64-encoded PNG string, returning `null` if invalid.
  static Uint8List? tryDecodeBase64Png(String? rawBase64) {
    final String? cleaned = sanitizeBase64(rawBase64);
    if (cleaned == null) return null;
    try {
      final Uint8List decoded = base64Decode(cleaned);
      if (decoded.isEmpty) return null;
      return decoded;
    } catch (_) {
      return null;
    }
  }

  /// Submits a background generation job via `POST /api/v1/generate/jobs`.
  ///
  /// Fast `202 Accepted` dispatch (30s timeout), single attempt, zero auto-retries.
  Future<GenerateJobResult> submitGenerateJob({
    required String accessToken,
    required GenerateMode mode,
    required String prompt,
    required AspectPreset aspectPreset,
    String? stylePreset,
    Uint8List? imageBytes,
    String? imageMimeType,
    String? idempotencyKey,
    String? targetProjectId,
    String? targetLayerId,
    String? targetLayerName,
    Duration? requestTimeout,
  }) async {
    if (!isConfigured) {
      return const GenerateJobResult.failed(
        message:
            'Cloud AI generation is not connected in this preview build yet. You can still edit starter templates and export locally.',
      );
    }

    final String trimmedToken = accessToken.trim();
    if (trimmedToken.isEmpty) {
      return const GenerateJobResult.failed(
        statusCode: 401,
        message:
            'Your studio session has expired. Please sign in again with your invited Google account.',
      );
    }

    final String trimmedPrompt = prompt.trim();
    if (trimmedPrompt.isEmpty) {
      return const GenerateJobResult.failed(
        message: 'Describe your design or peeling goal before generating.',
      );
    }
    if (trimmedPrompt.length > maxPromptLength) {
      return const GenerateJobResult.failed(
        message:
            'Please keep your description under 1,500 characters and try again.',
      );
    }

    final String resolvedKey =
        (idempotencyKey != null && idempotencyKey.trim().isNotEmpty)
            ? idempotencyKey.trim()
            : generateIdempotencyKey();
    if (!_idempotencyKeyPattern.hasMatch(resolvedKey)) {
      return const GenerateJobResult.failed(
        statusCode: 422,
        message: 'Unable to prepare your generation request. Please try again.',
      );
    }

    String? normalizedStyle;
    if (stylePreset != null) {
      final String s = stylePreset.trim();
      if (s.isNotEmpty) {
        normalizedStyle = s.length > maxStylePresetLength
            ? s.substring(0, maxStylePresetLength)
            : s;
      }
    }

    String? normalizedTargetProjectId;
    if (targetProjectId != null) {
      final String trimmed = targetProjectId.trim();
      if (trimmed.isNotEmpty) {
        if (!_targetIdPattern.hasMatch(trimmed)) {
          return const GenerateJobResult.failed(
            statusCode: 422,
            message: 'Invalid target project identifier for layer edit.',
          );
        }
        normalizedTargetProjectId = trimmed;
      }
    }

    String? normalizedTargetLayerId;
    if (targetLayerId != null) {
      final String trimmed = targetLayerId.trim();
      if (trimmed.isNotEmpty) {
        if (!_targetIdPattern.hasMatch(trimmed)) {
          return const GenerateJobResult.failed(
            statusCode: 422,
            message: 'Invalid target layer identifier for layer edit.',
          );
        }
        normalizedTargetLayerId = trimmed;
      }
    }

    String? normalizedTargetLayerName;
    if (targetLayerName != null) {
      final String trimmed = targetLayerName.trim();
      if (trimmed.isNotEmpty) {
        normalizedTargetLayerName = trimmed.length > maxTargetLayerNameLength
            ? trimmed.substring(0, maxTargetLayerNameLength)
            : trimmed;
      }
    }

    String? encodedImage;
    String? resolvedMime;
    if (imageBytes != null) {
      final ImageUploadValidation validation = validateUploadBytes(imageBytes);
      if (!validation.isValid) {
        return GenerateJobResult.failed(
          message: validation.errorMessage ??
              'Please choose a valid PNG or JPEG image under 5 MB.',
        );
      }
      resolvedMime = validation.mimeType;
      if (mode == GenerateMode.layerEdit && resolvedMime != 'image/png') {
        return const GenerateJobResult.failed(
          message:
              'Single-layer AI Re-Prompt requires a PNG image layer.',
        );
      }
      if (imageMimeType != null &&
          imageMimeType.trim().isNotEmpty &&
          imageMimeType.trim() != resolvedMime) {
        return const GenerateJobResult.failed(
          message:
              'The selected image format did not match its file contents. Please choose a valid PNG or JPEG.',
        );
      }
      encodedImage = base64Encode(imageBytes);
    } else if (mode == GenerateMode.rasterDecompose) {
      return const GenerateJobResult.failed(
        message: 'Choose a PNG or JPEG image to peel into transparent layers.',
      );
    } else if (mode == GenerateMode.layerEdit) {
      return const GenerateJobResult.failed(
        message:
            'Select an image layer with valid PNG data to use AI Re-Prompt.',
      );
    }

    final Map<String, Object?> payload = <String, Object?>{
      'idempotency_key': resolvedKey,
      'mode': mode.apiValue,
      'prompt': trimmedPrompt,
      'aspect_ratio': aspectPreset.ratioLabel,
      'style_preset': normalizedStyle,
      'image_base64': encodedImage,
      'image_mime_type': resolvedMime,
      if (normalizedTargetProjectId != null)
        'target_project_id': normalizedTargetProjectId,
      if (normalizedTargetLayerId != null)
        'target_layer_id': normalizedTargetLayerId,
      if (normalizedTargetLayerName != null)
        'target_layer_name': normalizedTargetLayerName,
    };

    final Duration effectiveTimeout = requestTimeout ?? jobSubmitTimeout;
    try {
      final Uri uri = Uri.parse('$apiBaseUrl/api/v1/generate/jobs');
      final AuthHttpResponse response = await _transport
          .send(
            method: 'POST',
            uri: uri,
            headers: <String, String>{
              'Authorization': 'Bearer $trimmedToken',
              'Content-Type': 'application/json',
              'Accept': 'application/json',
              'Idempotency-Key': resolvedKey,
            },
            body: jsonEncode(payload),
          )
          .timeout(effectiveTimeout);

      if (response.statusCode >= 200 && response.statusCode < 300) {
        try {
          final Object? decoded = jsonDecode(response.body);
          if (decoded is! Map<String, dynamic>) {
            return const GenerateJobResult.failed(
              statusCode: 502,
              message:
                  'We received an unexpected job response. Check Projects to see if your generation started.',
            );
          }
          final GenerateJobSummary? summary = _parseJobSummary(decoded);
          if (summary == null) {
            return const GenerateJobResult.failed(
              statusCode: 502,
              message:
                  'We couldn\u2019t read the background job status. Check Projects in a moment.',
            );
          }
          return GenerateJobResult.success(
            job: summary,
            statusCode: response.statusCode,
          );
        } catch (_) {
          return const GenerateJobResult.failed(
            statusCode: 502,
            message:
                'We couldn\u2019t read the background job status. Check Projects in a moment.',
          );
        }
      }

      return _mapJobErrorStatus(response);
    } on TimeoutException {
      return const GenerateJobResult.failed(
        isTimeout: true,
        isNetworkError: true,
        message:
            'Starting your background design timed out. Check Projects before trying again so you don\u2019t start a duplicate.',
      );
    } catch (_) {
      return const GenerateJobResult.failed(
        isNetworkError: true,
        message:
            'We couldn\u2019t reach Peel Studio AI right now. Check your connection and try again.',
      );
    }
  }

  /// Lists the authenticated user's recent background jobs via `GET /api/v1/generate/jobs`.
  Future<GenerateJobListResult> listGenerateJobs({
    required String accessToken,
    Duration? requestTimeout,
  }) async {
    if (!isConfigured) {
      return const GenerateJobListResult.failed(
        message: 'Cloud AI generation is not connected in this preview build.',
      );
    }

    final String trimmedToken = accessToken.trim();
    if (trimmedToken.isEmpty) {
      return const GenerateJobListResult.failed(
        statusCode: 401,
        message:
            'Your studio session has expired. Please sign in again with your Google account.',
      );
    }

    final Duration effectiveTimeout = requestTimeout ?? jobListTimeout;
    try {
      final Uri uri = Uri.parse('$apiBaseUrl/api/v1/generate/jobs');
      final AuthHttpResponse response = await _transport
          .send(
            method: 'GET',
            uri: uri,
            headers: <String, String>{
              'Authorization': 'Bearer $trimmedToken',
              'Accept': 'application/json',
            },
          )
          .timeout(effectiveTimeout);

      if (response.statusCode >= 200 && response.statusCode < 300) {
        try {
          final Object? decoded = jsonDecode(response.body);
          if (decoded is! Map<String, dynamic>) {
            return const GenerateJobListResult.failed(
              statusCode: 502,
              message:
                  'We couldn\u2019t read your background generations. Tap Refresh to try again.',
            );
          }
          final Object? rawJobs = decoded['jobs'];
          if (rawJobs is! List<dynamic>) {
            return const GenerateJobListResult.failed(
              statusCode: 502,
              message:
                  'We couldn\u2019t read your background generations. Tap Refresh to try again.',
            );
          }
          final List<GenerateJobSummary> jobs = <GenerateJobSummary>[];
          for (final Object? item in rawJobs) {
            if (item is! Map<String, dynamic>) continue;
            final GenerateJobSummary? summary = _parseJobSummary(item);
            if (summary != null) {
              jobs.add(summary);
            }
          }
          return GenerateJobListResult.success(
            List<GenerateJobSummary>.unmodifiable(jobs),
          );
        } catch (_) {
          return const GenerateJobListResult.failed(
            statusCode: 502,
            message:
                'We couldn\u2019t read your background generations. Tap Refresh to try again.',
          );
        }
      }

      final GenerateJobResult mapped = _mapJobErrorStatus(response);
      return GenerateJobListResult.failed(
        statusCode: mapped.statusCode,
        message: mapped.message,
      );
    } on TimeoutException {
      return const GenerateJobListResult.failed(
        isTimeout: true,
        isNetworkError: true,
        message: 'Connection paused \u2014 tap Refresh to check progress.',
      );
    } catch (_) {
      return const GenerateJobListResult.failed(
        isNetworkError: true,
        message: 'Connection paused \u2014 tap Refresh to check progress.',
      );
    }
  }

  /// Fetches full detail (including `result` when succeeded) via `GET /api/v1/generate/jobs/{job_id}`.
  Future<GenerateJobResult> fetchGenerateJob({
    required String accessToken,
    required String jobId,
    Duration? requestTimeout,
  }) async {
    if (!isConfigured) {
      return const GenerateJobResult.failed(
        message: 'Cloud AI generation is not connected in this preview build.',
      );
    }

    final String trimmedToken = accessToken.trim();
    if (trimmedToken.isEmpty) {
      return const GenerateJobResult.failed(
        statusCode: 401,
        message:
            'Your studio session has expired. Please sign in again with your Google account.',
      );
    }

    final String trimmedJobId = jobId.trim();
    if (trimmedJobId.isEmpty) {
      return const GenerateJobResult.failed(
        statusCode: 400,
        message: 'Missing background job identifier.',
      );
    }

    final Duration effectiveTimeout = requestTimeout ?? jobDetailTimeout;
    try {
      final Uri uri = Uri.parse(
        '$apiBaseUrl/api/v1/generate/jobs/${Uri.encodeComponent(trimmedJobId)}',
      );
      final AuthHttpResponse response = await _transport
          .send(
            method: 'GET',
            uri: uri,
            headers: <String, String>{
              'Authorization': 'Bearer $trimmedToken',
              'Accept': 'application/json',
            },
          )
          .timeout(effectiveTimeout);

      if (response.statusCode >= 200 && response.statusCode < 300) {
        try {
          final Object? decoded = jsonDecode(response.body);
          if (decoded is! Map<String, dynamic>) {
            return const GenerateJobResult.failed(
              statusCode: 502,
              message:
                  'We received an unexpected design response. Tap Refresh to try again.',
            );
          }
          final GenerateJobSummary? summary = _parseJobSummary(decoded);
          if (summary == null) {
            return const GenerateJobResult.failed(
              statusCode: 502,
              message:
                  'We couldn\u2019t read the background job status. Tap Refresh to try again.',
            );
          }

          GenerateResponse? parsedResult;
          if (summary.status == GenerateJobStatus.succeeded) {
            final Object? rawResult = decoded['result'];
            if (rawResult is Map<String, dynamic>) {
              parsedResult = parseGenerateResponseMap(
                rawResult,
                fallbackMode: summary.mode,
                fallbackPreset: summary.aspectPreset,
              );
            }
            if (parsedResult == null) {
              return const GenerateJobResult.failed(
                statusCode: 502,
                message:
                    'The generated layers could not be opened safely. Please try again.',
              );
            }
          }

          final GenerateJobDetail detail = GenerateJobDetail(
            jobId: summary.jobId,
            idempotencyKey: summary.idempotencyKey,
            status: summary.status,
            mode: summary.mode,
            aspectRatio: summary.aspectRatio,
            promptPreview: summary.promptPreview,
            stylePreset: summary.stylePreset,
            hasUpload: summary.hasUpload,
            createdAt: summary.createdAt,
            updatedAt: summary.updatedAt,
            startedAt: summary.startedAt,
            completedAt: summary.completedAt,
            expiresAt: summary.expiresAt,
            durationMs: summary.durationMs,
            layerCount: summary.layerCount ?? parsedResult?.layers.length,
            errorCode: summary.errorCode,
            errorMessage: summary.errorMessage,
            quota: summary.quota ?? parsedResult?.quota,
            targetProjectId: summary.targetProjectId,
            targetLayerId: summary.targetLayerId,
            targetLayerName: summary.targetLayerName,
            result: parsedResult,
          );
          return GenerateJobResult.success(
            job: detail,
            detail: detail,
            statusCode: response.statusCode,
          );
        } catch (_) {
          return const GenerateJobResult.failed(
            statusCode: 502,
            message:
                'We couldn\u2019t read the generated design. Tap Refresh to try again.',
          );
        }
      }

      return _mapJobErrorStatus(response);
    } on TimeoutException {
      return const GenerateJobResult.failed(
        isTimeout: true,
        isNetworkError: true,
        message: 'Connection paused \u2014 tap Refresh to check progress.',
      );
    } catch (_) {
      return const GenerateJobResult.failed(
        isNetworkError: true,
        message: 'Connection paused \u2014 tap Refresh to check progress.',
      );
    }
  }

  /// Strips whitespace and verifies that [rawBase64] contains only valid base64 characters.
  static String? sanitizeBase64(String? rawBase64) {
    if (rawBase64 == null) return null;
    final String cleaned = rawBase64.replaceAll(RegExp(r'\s+'), '');
    if (cleaned.isEmpty || cleaned.length % 4 != 0) return null;
    if (!_base64Pattern.hasMatch(cleaned)) return null;
    return cleaned;
  }

  /// Calls `POST /api/v1/generate` with exact contract fields and fail-closed parsing.
  Future<GenerateResult> generate({
    required String accessToken,
    required GenerateMode mode,
    required String prompt,
    required AspectPreset aspectPreset,
    String? stylePreset,
    Uint8List? imageBytes,
    String? imageMimeType,
  }) async {
    if (!isConfigured) {
      return const GenerateResult.failed(
        message:
            'Cloud AI generation is not connected in this preview build yet. You can still edit starter templates and export locally.',
      );
    }

    final String trimmedToken = accessToken.trim();
    if (trimmedToken.isEmpty) {
      return const GenerateResult.failed(
        statusCode: 401,
        message:
            'Your studio session has expired. Please sign in again with your invited Google account.',
      );
    }

    final String trimmedPrompt = prompt.trim();
    if (trimmedPrompt.isEmpty) {
      return const GenerateResult.failed(
        message: 'Describe your design or peeling goal before generating.',
      );
    }
    if (trimmedPrompt.length > maxPromptLength) {
      return const GenerateResult.failed(
        message:
            'Please keep your description under 1,500 characters and try again.',
      );
    }

    String? normalizedStyle;
    if (stylePreset != null) {
      final String s = stylePreset.trim();
      if (s.isNotEmpty) {
        normalizedStyle = s.length > maxStylePresetLength
            ? s.substring(0, maxStylePresetLength)
            : s;
      }
    }

    String? encodedImage;
    String? resolvedMime;
    if (imageBytes != null) {
      final ImageUploadValidation validation = validateUploadBytes(imageBytes);
      if (!validation.isValid) {
        return GenerateResult.failed(
          message: validation.errorMessage ??
              'Please choose a valid PNG or JPEG image under 5 MB.',
        );
      }
      resolvedMime = validation.mimeType;
      if (imageMimeType != null &&
          imageMimeType.trim().isNotEmpty &&
          imageMimeType.trim() != resolvedMime) {
        return const GenerateResult.failed(
          message:
              'The selected image format did not match its file contents. Please choose a valid PNG or JPEG.',
        );
      }
      encodedImage = base64Encode(imageBytes);
    } else if (mode == GenerateMode.rasterDecompose) {
      return const GenerateResult.failed(
        message: 'Choose a PNG or JPEG image to peel into transparent layers.',
      );
    }

    final Map<String, Object?> payload = <String, Object?>{
      'mode': mode.apiValue,
      'prompt': trimmedPrompt,
      'aspect_ratio': aspectPreset.ratioLabel,
      'style_preset': normalizedStyle,
      'image_base64': encodedImage,
      'image_mime_type': resolvedMime,
    };

    try {
      final Uri uri = Uri.parse('$apiBaseUrl/api/v1/generate');
      final AuthHttpResponse response = await _transport
          .send(
            method: 'POST',
            uri: uri,
            headers: <String, String>{
              'Authorization': 'Bearer $trimmedToken',
              'Content-Type': 'application/json',
              'Accept': 'application/json',
            },
            body: jsonEncode(payload),
          )
          .timeout(timeout);

      return _parseResponse(
        response,
        requestedMode: mode,
        requestedPreset: aspectPreset,
        prompt: trimmedPrompt,
      );
    } on TimeoutException {
      return const GenerateResult.failed(
        isTimeout: true,
        message:
            'Generation took longer than expected and timed out. Your workspace is safe — please try again in a moment.',
      );
    } catch (_) {
      return const GenerateResult.failed(
        message:
            'We couldn\u2019t reach Peel Studio AI right now. Check your connection and try again.',
      );
    }
  }

  GenerateResult _parseResponse(
    AuthHttpResponse response, {
    required GenerateMode requestedMode,
    required AspectPreset requestedPreset,
    required String prompt,
  }) {
    if (response.statusCode >= 200 && response.statusCode < 300) {
      try {
        final Object? decoded = jsonDecode(response.body);
        if (decoded is! Map<String, dynamic>) {
          return const GenerateResult.failed(
            statusCode: 502,
            message:
                'We received an unexpected design response. Please try again.',
          );
        }

        final GenerateResponse? parsed = parseGenerateResponseMap(
          decoded,
          fallbackMode: requestedMode,
          fallbackPreset: requestedPreset,
        );
        if (parsed == null) {
          final Object? rawLayers = decoded['layers'];
          if (rawLayers is! List<dynamic> || rawLayers.isEmpty) {
            return const GenerateResult.failed(
              statusCode: 502,
              message:
                  'No editable layers were returned for that request. Please try again with a clearer prompt.',
            );
          }
          return const GenerateResult.failed(
            statusCode: 502,
            message:
                'The returned layers could not be opened safely. Please try again.',
          );
        }

        final StudioProject project = parsed.toStudioProject(
          promptTitle: prompt,
        );

        return GenerateResult.success(
          project: project,
          mode: parsed.mode,
          quota: parsed.quota,
          svgMarkup: parsed.svgMarkup,
          previewPngBase64: parsed.previewPngBase64,
        );
      } catch (_) {
        return const GenerateResult.failed(
          statusCode: 502,
          message:
              'We couldn\u2019t read the generated layers. Please try again.',
        );
      }
    }

    return _mapErrorStatus(response);
  }

  GenerateResult _mapErrorStatus(AuthHttpResponse response) {
    final int code = response.statusCode;
    final String? resetAt = _extractResetAt(response.body);

    if (code == 401) {
      return const GenerateResult.failed(
        statusCode: 401,
        message:
            'Your studio session has expired. Please sign in again with your Google account to continue.',
      );
    }
    if (code == 403) {
      return const GenerateResult.failed(
        statusCode: 403,
        message:
            'Live AI generation is available only for invited Google studio accounts. You can still edit starter templates and export locally.',
      );
    }
    if (code == 413) {
      return const GenerateResult.failed(
        statusCode: 413,
        message:
            'The uploaded image is larger than the 5 MB limit. Please choose a smaller PNG or JPEG image.',
      );
    }
    if (code == 429) {
      final String msg = resetAt != null
          ? 'You\u2019ve reached your daily limit of 15 AI generations. Your quota resets at $resetAt.'
          : 'You\u2019ve reached the current generation rate limit. Please wait a moment and try again.';
      return GenerateResult.failed(
        statusCode: 429,
        resetAt: resetAt,
        message: msg,
      );
    }
    if (code == 502 || code == 504) {
      return GenerateResult.failed(
        statusCode: code,
        message:
            'The AI design service hit a temporary hiccup. Please try again in a moment.',
      );
    }
    if (code == 503) {
      return const GenerateResult.failed(
        statusCode: 503,
        message:
            'AI generation is temporarily paused while the monthly beta budget or studio service is unavailable. Local editing and exports remain available anytime.',
      );
    }
    if (code >= 400 && code < 500) {
      return GenerateResult.failed(
        statusCode: code,
        message:
            'Please check your prompt and image selection, then try again.',
      );
    }
    return GenerateResult.failed(
      statusCode: code,
      message:
          'We couldn\u2019t complete your design right now. Please try again shortly.',
    );
  }

  static CanvasLayer? _parseLayer(
    Map<String, dynamic> map, {
    required int fallbackIndex,
  }) {
    final String? rawType = _nonEmptyString(map['type']);
    final LayerType? type = switch (rawType) {
      'text' => LayerType.text,
      'shape' => LayerType.shape,
      'image' => LayerType.image,
      _ => null,
    };
    if (type == null) return null;

    final String id =
        _nonEmptyString(map['id']) ?? 'layer-${fallbackIndex + 1}';
    final String name =
        _nonEmptyString(map['name']) ?? 'Layer ${fallbackIndex + 1}';
    final double x = _toDouble(map['x'], fallback: 0.0);
    final double y = _toDouble(map['y'], fallback: 0.0);
    final double width =
        _toDouble(map['width'], fallback: 320.0).clamp(1.0, 4096.0);
    final double height =
        _toDouble(map['height'], fallback: 120.0).clamp(1.0, 4096.0);
    final double rotation = _toDouble(map['rotation'], fallback: 0.0);
    final bool visible = map['visible'] is bool ? map['visible'] as bool : true;
    final bool locked = map['locked'] is bool ? map['locked'] as bool : false;

    if (type == LayerType.image) {
      final String? cleanBase64 =
          sanitizeBase64(map['image_png_base64']?.toString());
      final Uint8List? bytes = tryDecodeBase64Png(cleanBase64);
      if (cleanBase64 == null || bytes == null) {
        return null;
      }
      return CanvasLayer(
        id: id,
        name: name,
        type: LayerType.image,
        x: x,
        y: y,
        width: width,
        height: height,
        rotation: rotation,
        visible: visible,
        locked: locked,
        imagePngBase64: cleanBase64,
        imageBytes: bytes,
      );
    }

    if (type == LayerType.text) {
      final String textColorHex = _nonEmptyString(map['text_color_hex']) ??
          _nonEmptyString(map['fill_hex']) ??
          '#111827';
      final double fontSize =
          _toDouble(map['font_size'], fallback: 48.0).clamp(12.0, 240.0);
      final LayerTextAlign textAlign = switch (map['text_align']?.toString()) {
        'center' => LayerTextAlign.center,
        'right' => LayerTextAlign.right,
        _ => LayerTextAlign.left,
      };
      return CanvasLayer(
        id: id,
        name: name,
        type: LayerType.text,
        x: x,
        y: y,
        width: width,
        height: height,
        rotation: rotation,
        visible: visible,
        locked: locked,
        fillColor: hexToColor(textColorHex, fallback: PeelColors.primaryInk),
        text: map['text']?.toString() ?? '',
        fontSize: fontSize,
        textAlign: textAlign,
      );
    }

    // LayerType.shape
    final String fillHex = _nonEmptyString(map['fill_hex']) ?? '#F5B800';
    final String strokeHex = _nonEmptyString(map['stroke_hex']) ?? '#111827';
    final double strokeWidth =
        _toDouble(map['stroke_width'], fallback: 0.0).clamp(0.0, 48.0);
    final ShapeKind shapeKind = switch (map['shape_kind']?.toString()) {
      'rectangle' => ShapeKind.rectangle,
      'circle' => ShapeKind.circle,
      'pill' || 'pillBadge' || 'pill_badge' => ShapeKind.pillBadge,
      _ => ShapeKind.roundedCard,
    };

    return CanvasLayer(
      id: id,
      name: name,
      type: LayerType.shape,
      x: x,
      y: y,
      width: width,
      height: height,
      rotation: rotation,
      visible: visible,
      locked: locked,
      fillColor: hexToColor(fillHex, fallback: PeelColors.peelGold),
      strokeColor: hexToColor(strokeHex, fallback: PeelColors.primaryInk),
      strokeWidth: strokeWidth,
      shapeKind: shapeKind,
    );
  }

  static GenerateQuota? _parseQuota(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final int dailyUsed = _toInt(raw['daily_used'], fallback: 0);
    final int dailyLimit = _toInt(raw['daily_limit'], fallback: 15);
    final int dailyRemaining = _toInt(
      raw['daily_remaining'],
      fallback: (dailyLimit - dailyUsed).clamp(0, dailyLimit),
    );
    final int monthlyUsed = _toInt(raw['monthly_used'], fallback: 0);
    final int monthlyLimit = _toInt(raw['monthly_limit'], fallback: 100);
    final Object? rawMonthlyRemaining = raw['monthly_remaining'];
    final int? monthlyRemaining =
        (rawMonthlyRemaining is num && rawMonthlyRemaining.isFinite)
            ? (rawMonthlyRemaining.toInt() < 0 ? 0 : rawMonthlyRemaining.toInt())
            : null;
    final String? resetAt = _nonEmptyString(raw['reset_at']);

    return GenerateQuota(
      dailyUsed: dailyUsed,
      dailyLimit: dailyLimit,
      dailyRemaining: dailyRemaining,
      monthlyUsed: monthlyUsed,
      monthlyLimit: monthlyLimit,
      monthlyRemaining: monthlyRemaining,
      resetAt: resetAt,
    );
  }

  static GenerateResponse? parseGenerateResponseMap(
    Map<String, dynamic> decoded, {
    required GenerateMode fallbackMode,
    required AspectPreset fallbackPreset,
  }) {
    final GenerateMode resolvedMode =
        GenerateMode.fromApiValue(decoded['mode']?.toString()) ?? fallbackMode;
    final AspectPreset resolvedPreset = parseAspectPreset(
      decoded['aspect_ratio']?.toString(),
      fallback: fallbackPreset,
    );

    final Object? rawLayers = decoded['layers'];
    if (rawLayers is! List<dynamic> || rawLayers.isEmpty) {
      return null;
    }

    final List<_IndexedLayer> indexedLayers = <_IndexedLayer>[];
    for (int i = 0; i < rawLayers.length; i++) {
      final Object? item = rawLayers[i];
      if (item is! Map<String, dynamic>) continue;
      final CanvasLayer? parsed = _parseLayer(item, fallbackIndex: i);
      if (parsed != null) {
        final int zIndex = _toInt(item['z_index'], fallback: i);
        indexedLayers.add(_IndexedLayer(zIndex: zIndex, order: i, layer: parsed));
      }
    }

    if (indexedLayers.isEmpty) {
      return null;
    }

    indexedLayers.sort((_IndexedLayer a, _IndexedLayer b) {
      final int zCmp = a.zIndex.compareTo(b.zIndex);
      return zCmp != 0 ? zCmp : a.order.compareTo(b.order);
    });

    final List<CanvasLayer> layers = indexedLayers
        .map((_IndexedLayer entry) => entry.layer)
        .toList(growable: false);

    final int canvasWidth =
        _toInt(decoded['canvas_width'], fallback: resolvedPreset.width.round())
            .clamp(64, 4096);
    final int canvasHeight = _toInt(
      decoded['canvas_height'],
      fallback: resolvedPreset.height.round(),
    ).clamp(64, 4096);

    return GenerateResponse(
      mode: resolvedMode,
      aspectPreset: resolvedPreset,
      canvasWidth: canvasWidth,
      canvasHeight: canvasHeight,
      layers: layers,
      svgMarkup: _nonEmptyString(decoded['svg_markup']),
      previewPngBase64:
          sanitizeBase64(decoded['preview_png_base64']?.toString()),
      quota: _parseQuota(decoded['quota']),
    );
  }

  GenerateJobSummary? _parseJobSummary(Map<String, dynamic> decoded) {
    final String? jobId = _nonEmptyString(decoded['job_id']);
    final GenerateJobStatus? status =
        GenerateJobStatus.fromApiValue(decoded['status']?.toString());
    if (jobId == null || status == null) {
      return null;
    }
    final GenerateMode mode =
        GenerateMode.fromApiValue(decoded['mode']?.toString()) ??
            GenerateMode.svgLayering;
    final String aspectRatio =
        _nonEmptyString(decoded['aspect_ratio']) ?? AspectPreset.square1x1.ratioLabel;
    final String idempotencyKey =
        _nonEmptyString(decoded['idempotency_key']) ?? '';
    final String promptPreview =
        _nonEmptyString(decoded['prompt_preview']) ?? 'Untitled design';
    final String createdAt = _nonEmptyString(decoded['created_at']) ?? '';
    final String updatedAt = _nonEmptyString(decoded['updated_at']) ?? createdAt;

    return GenerateJobSummary(
      jobId: jobId,
      idempotencyKey: idempotencyKey,
      status: status,
      mode: mode,
      aspectRatio: aspectRatio,
      promptPreview: promptPreview,
      stylePreset: _nonEmptyString(decoded['style_preset']),
      hasUpload: decoded['has_upload'] is bool
          ? decoded['has_upload'] as bool
          : false,
      createdAt: createdAt,
      updatedAt: updatedAt,
      startedAt: _nonEmptyString(decoded['started_at']),
      completedAt: _nonEmptyString(decoded['completed_at']),
      expiresAt: _nonEmptyString(decoded['expires_at']),
      durationMs: _toNullableInt(decoded['duration_ms']),
      layerCount: _toNullableInt(decoded['layer_count']),
      errorCode: _nonEmptyString(decoded['error_code']),
      errorMessage: _nonEmptyString(decoded['error_message']),
      quota: _parseQuota(decoded['quota']),
      targetProjectId: _nonEmptyString(decoded['target_project_id']),
      targetLayerId: _nonEmptyString(decoded['target_layer_id']),
      targetLayerName: _nonEmptyString(decoded['target_layer_name']),
    );
  }

  GenerateJobResult _mapJobErrorStatus(AuthHttpResponse response) {
    final int code = response.statusCode;
    final String? resetAt = _extractResetAt(response.body);

    if (code == 401) {
      return const GenerateJobResult.failed(
        statusCode: 401,
        message:
            'Your studio session has expired. Please sign in again with your Google account to continue.',
      );
    }
    if (code == 403) {
      return const GenerateJobResult.failed(
        statusCode: 403,
        message:
            'Live AI generation is available only for invited Google studio accounts. You can still edit starter templates and export locally.',
      );
    }
    if (code == 404) {
      return const GenerateJobResult.failed(
        statusCode: 404,
        message: 'That background generation has expired or is no longer available.',
      );
    }
    if (code == 413) {
      return const GenerateJobResult.failed(
        statusCode: 413,
        message:
            'The uploaded image is larger than the 5 MB limit. Please choose a smaller PNG or JPEG image.',
      );
    }
    if (code == 429) {
      final String msg = resetAt != null
          ? 'You\u2019ve reached your daily limit of 15 AI generations. Your quota resets at $resetAt.'
          : 'You already have background generations running or hit a temporary rate limit. Wait a moment for them to finish, then try again.';
      return GenerateJobResult.failed(
        statusCode: 429,
        resetAt: resetAt,
        message: msg,
      );
    }
    if (code == 502 || code == 504) {
      return GenerateJobResult.failed(
        statusCode: code,
        message:
            'The AI design service hit a temporary hiccup. Please try again in a moment.',
      );
    }
    if (code == 503) {
      return const GenerateJobResult.failed(
        statusCode: 503,
        message:
            'AI generation is temporarily paused while the monthly beta budget or studio service is unavailable. Local editing and exports remain available anytime.',
      );
    }
    if (code >= 400 && code < 500) {
      return GenerateJobResult.failed(
        statusCode: code,
        message:
            'Please check your prompt and image selection, then try again.',
      );
    }
    return GenerateJobResult.failed(
      statusCode: code,
      message:
          'We couldn\u2019t complete your request right now. Please try again shortly.',
    );
  }

  static AspectPreset parseAspectPreset(
    String? raw, {
    required AspectPreset fallback,
  }) {
    switch (raw) {
      case '1:1':
        return AspectPreset.square1x1;
      case '4:5':
        return AspectPreset.portrait4x5;
      case '9:16':
        return AspectPreset.story9x16;
      case '16:9':
        return AspectPreset.thumbnail16x9;
      default:
        return fallback;
    }
  }

  static String titleFromPrompt(
    String prompt,
    GenerateMode mode,
    AspectPreset preset,
  ) {
    final String singleLine =
        prompt.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (singleLine.isEmpty) {
      final String prefix = switch (mode) {
        GenerateMode.rasterDecompose => 'Peeled Design',
        GenerateMode.layerEdit => 'Edited Layer',
        GenerateMode.svgLayering => 'AI Design',
      };
      return '$prefix — ${preset.ratioLabel}';
    }
    if (singleLine.length <= 40) return singleLine;
    return '${singleLine.substring(0, 39)}\u2026';
  }

  static String? _extractResetAt(String body) {
    try {
      final Object? decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        final String? direct = _nonEmptyString(decoded['reset_at']);
        if (direct != null) return direct;
        final Object? detail = decoded['detail'];
        if (detail is Map<String, dynamic>) {
          return _nonEmptyString(detail['reset_at']);
        }
      }
    } catch (_) {
      // Ignore non-JSON error bodies.
    }
    return null;
  }

  static String? _nonEmptyString(Object? raw) {
    if (raw is! String) return null;
    final String trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }

  static double _toDouble(Object? raw, {required double fallback}) {
    if (raw is num && raw.isFinite) {
      return raw.toDouble();
    }
    return fallback;
  }

  static int _toInt(Object? raw, {required int fallback}) {
    if (raw is int) return raw;
    if (raw is num && raw.isFinite) return raw.toInt();
    return fallback;
  }

  static int? _toNullableInt(Object? raw) {
    if (raw is int) return raw;
    if (raw is num && raw.isFinite) return raw.toInt();
    return null;
  }
}

class _IndexedLayer {
  const _IndexedLayer({
    required this.zIndex,
    required this.order,
    required this.layer,
  });

  final int zIndex;
  final int order;
  final CanvasLayer layer;
}
