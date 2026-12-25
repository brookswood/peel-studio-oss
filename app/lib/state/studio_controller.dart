import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../models/layer_effects.dart';
import '../models/layer_model.dart';
import '../models/project_model.dart';
import '../services/auth_service.dart';
import '../services/generate_service.dart';
import '../services/quota_guard.dart';
import '../services/raster_layer_splitter.dart';
import '../services/svg_exporter.dart';

enum StudioSessionMode {
  signedOut,
  authenticated,
}

/// Verified UI state for cloud AI quota & availability.
/// Never falsely reports `ready` before `/api/v1/quota/status` succeeds.
enum QuotaUiState {
  offline,
  reviewer,
  standardEditor,
  loading,
  error,
  disabled,
  exhausted,
  ready,
}

/// Central local-first studio state with full Undo/Redo history stack.
class StudioController extends ChangeNotifier {
  StudioController({
    List<StudioProject>? initialProjects,
    QuotaGuard? quotaGuard,
    SvgExporter? svgExporter,
    List<Duration>? jobPollDelays,
  })  : _projects = List<StudioProject>.from(
          initialProjects ?? StarterProjects.initialProjects(),
        ),
        quotaGuard = quotaGuard ?? const QuotaGuard(),
        svgExporter = svgExporter ?? const SvgExporter(),
        _jobPollDelays = (jobPollDelays != null && jobPollDelays.isNotEmpty)
            ? List<Duration>.unmodifiable(jobPollDelays)
            : defaultJobPollDelays;

  static const List<Duration> defaultJobPollDelays = <Duration>[
    Duration(seconds: 2),
    Duration(seconds: 3),
    Duration(seconds: 5),
    Duration(seconds: 8),
    Duration(seconds: 10),
  ];

  final QuotaGuard quotaGuard;
  final SvgExporter svgExporter;
  final List<Duration> _jobPollDelays;

  StudioSessionMode _sessionMode = StudioSessionMode.signedOut;
  AuthSession? _authSession;
  String? _lastAuthenticatedUserId;
  QuotaStatusSnapshot? _quotaSnapshot;
  bool _isLoadingQuota = false;
  String? _quotaStatusError;
  int _quotaRequestEpoch = 0;

  // Background generation jobs state & bounded backoff polling
  List<GenerateJobSummary> _backgroundJobs = <GenerateJobSummary>[];
  bool _isLoadingJobs = false;
  String? _jobsError;
  final Map<String, GenerateResponse> _cachedJobResults =
      <String, GenerateResponse>{};
  final Map<String, String> _openedJobProjectIds = <String, String>{};
  final Set<String> _dismissedJobIds = <String>{};
  final Set<String> _appliedLayerEditJobIds = <String>{};
  final Set<String> _inFlightLayerEditKeys = <String>{};
  int _jobsSessionEpoch = 0;
  Timer? _jobPollTimer;
  int _pollBackoffIndex = 0;
  bool _isPollingTickActive = false;
  bool _isDisposed = false;

  final List<StudioProject> _projects;
  String? _activeProjectId;
  String? _selectedLayerId;
  final Set<String> _selectedLayerIds = <String>{};
  List<CanvasLayer> _clipboardLayers = <CanvasLayer>[];
  LayerStyleClipboard? _styleClipboard;
  StudioProject? _activeGestureSnapshot;
  bool _showEmptyStatePreview = false;
  DateTime? _lastSavedAt;
  int _idCounter = 1;

  // Per-active-project Undo/Redo stacks
  final List<StudioProject> _undoStack = <StudioProject>[];
  final List<StudioProject> _redoStack = <StudioProject>[];

  static const int _maxHistory = 50;
  static const int _maxLocalPngBytes = 5 * 1024 * 1024;
  static const int _maxAutoSplitLayersPerImport = 3;
  static const int _maxAutoSplitTotalPartsPerImport = 12;

  // Live quota telemetry synced from GET /api/v1/quota/status & POST /api/v1/generate
  QuotaStatusSnapshot? get quotaSnapshot => _quotaSnapshot;
  bool get isLoadingQuota => _isLoadingQuota;
  String? get quotaStatusError => _quotaStatusError;

  // Background generation jobs getters
  List<GenerateJobSummary> get backgroundJobs =>
      List<GenerateJobSummary>.unmodifiable(
        _backgroundJobs.where(
          (GenerateJobSummary job) =>
              !_dismissedJobIds.contains(job.jobId) &&
              !_appliedLayerEditJobIds.contains(job.jobId),
        ),
      );
  bool get isLoadingJobs => _isLoadingJobs;
  String? get jobsError => _jobsError;
  Map<String, GenerateResponse> get cachedJobResults =>
      Map<String, GenerateResponse>.unmodifiable(_cachedJobResults);
  Map<String, String> get openedJobProjectIds =>
      Map<String, String>.unmodifiable(_openedJobProjectIds);
  Set<String> get dismissedJobIds =>
      Set<String>.unmodifiable(_dismissedJobIds);
  Set<String> get appliedLayerEditJobIds =>
      Set<String>.unmodifiable(_appliedLayerEditJobIds);
  bool isLayerEditJobApplied(String jobId) =>
      _appliedLayerEditJobIds.contains(jobId);
  bool get hasActiveBackgroundJobs => _backgroundJobs.any(
        (GenerateJobSummary job) => job.status.isActive,
      );

  /// Ready (succeeded, not yet applied or dismissed) `layer_edit` jobs targeting
  /// [projectId].
  List<GenerateJobSummary> pendingLayerEditJobsForProject(String projectId) {
    return _backgroundJobs.where((GenerateJobSummary job) {
      return job.mode == GenerateMode.layerEdit &&
          job.status == GenerateJobStatus.succeeded &&
          job.targetProjectId == projectId &&
          !_appliedLayerEditJobIds.contains(job.jobId) &&
          !_dismissedJobIds.contains(job.jobId);
    }).toList(growable: false);
  }

  /// Most recent active or ready `layer_edit` job targeting `(projectId, layerId)`.
  GenerateJobSummary? activeOrReadyLayerEditJobForLayer({
    required String projectId,
    required String layerId,
  }) {
    for (final GenerateJobSummary job in _backgroundJobs) {
      if (job.mode != GenerateMode.layerEdit) continue;
      if (job.targetProjectId != projectId || job.targetLayerId != layerId) {
        continue;
      }
      if (_appliedLayerEditJobIds.contains(job.jobId) ||
          _dismissedJobIds.contains(job.jobId)) {
        continue;
      }
      if (job.status.isActive || job.status == GenerateJobStatus.succeeded) {
        return job;
      }
    }
    return null;
  }

  /// Looks up a target image layer in [_projects] by `(projectId, layerId)`.
  CanvasLayer? findTargetImageLayer({
    required String? projectId,
    required String? layerId,
  }) {
    if (projectId == null || layerId == null) return null;
    for (final StudioProject project in _projects) {
      if (project.id != projectId) continue;
      for (final CanvasLayer layer in project.layers) {
        if (layer.id == layerId && layer.type == LayerType.image) {
          return layer;
        }
      }
    }
    return null;
  }

  GenerateJobSummary? jobById(String jobId) {
    for (final GenerateJobSummary job in _backgroundJobs) {
      if (job.jobId == jobId) return job;
    }
    return null;
  }

  /// Verified UI state for AI quota. Never falsely claims `ready` while loading,
  /// errored, offline, signed in as `reviewer_demo`, or signed in via Apple Beta.
  QuotaUiState get quotaUiState {
    if (_sessionMode == StudioSessionMode.signedOut) {
      return QuotaUiState.offline;
    }
    if (isReviewerDemoSession) {
      return QuotaUiState.reviewer;
    }
    if (isAppleBetaSession) {
      return QuotaUiState.standardEditor;
    }
    if (!isGoogleBetaSession) {
      return QuotaUiState.offline;
    }
    if (_isLoadingQuota) {
      return QuotaUiState.loading;
    }
    if (_quotaStatusError != null) {
      return QuotaUiState.error;
    }
    final QuotaStatusSnapshot? snapshot = _quotaSnapshot;
    if (snapshot == null) {
      return QuotaUiState.loading;
    }
    if (snapshot.dailyRemaining <= 0 || snapshot.monthlyRemaining <= 0) {
      return QuotaUiState.exhausted;
    }
    if (!snapshot.generationEnabled) {
      return QuotaUiState.disabled;
    }
    return QuotaUiState.ready;
  }

  bool get isAiGenerationReady => quotaUiState == QuotaUiState.ready;
  bool get isAiBackendConnected => isAiGenerationReady;
  int get dailyAiCallsUsed => _quotaSnapshot?.dailyUsed ?? 0;
  int get dailyAiLimit =>
      _quotaSnapshot?.dailyLimit ?? quotaGuard.maxDailyPerUser;
  int get dailyAiRemaining => _quotaSnapshot?.dailyRemaining ?? 0;
  int get monthlyGlobalAiCallsUsed => _quotaSnapshot?.monthlyGlobalUsed ?? 0;
  int get monthlyGlobalAiLimit =>
      _quotaSnapshot?.monthlyGlobalCap ?? quotaGuard.maxMonthlyGlobal;
  int get monthlyAiRemaining => _quotaSnapshot?.monthlyRemaining ?? 0;
  String? get quotaResetAt => _quotaSnapshot?.resetAt;
  String? get quotaFailClosedReason => _quotaSnapshot?.failClosedReason;
  double get currentMonthlySpendUsd => 0.0;

  StudioSessionMode get sessionMode => _sessionMode;
  AuthSession? get authSession => _authSession;
  bool get isAuthenticated =>
      _sessionMode == StudioSessionMode.authenticated && _authSession != null;

  /// True only for allowlisted Google sessions eligible for live AI generation.
  bool get isGoogleBetaSession {
    final AuthSession? session = _authSession;
    return _sessionMode == StudioSessionMode.authenticated &&
        session != null &&
        session.authProvider == 'google' &&
        session.role != 'reviewer_demo' &&
        session.email != null &&
        session.email!.trim().isNotEmpty &&
        session.accessToken != null &&
        session.accessToken!.trim().isNotEmpty;
  }

  /// True when signed in with the private App Review demo account.
  bool get isReviewerDemoSession {
    final AuthSession? session = _authSession;
    return _sessionMode == StudioSessionMode.authenticated &&
        session != null &&
        (session.role == 'reviewer_demo' ||
            session.authProvider == 'review_password');
  }

  /// True when signed in with Sign in with Apple on the standalone beta auth service.
  bool get isAppleBetaSession =>
      _sessionMode == StudioSessionMode.authenticated &&
      _authSession != null &&
      _authSession!.authProvider == 'apple' &&
      _authSession!.role == 'editor';

  bool get showEmptyStatePreview => _showEmptyStatePreview;
  DateTime? get lastSavedAt => _lastSavedAt;

  List<StudioProject> get projects => List<StudioProject>.unmodifiable(_projects);

  StudioProject? get activeProject {
    if (_activeProjectId == null) return null;
    for (final StudioProject p in _projects) {
      if (p.id == _activeProjectId) return p;
    }
    return null;
  }

  String? get selectedLayerId => _selectedLayerId;

  Set<String> get selectedLayerIds =>
      Set<String>.unmodifiable(_selectedLayerIds);

  CanvasLayer? get selectedLayer {
    final StudioProject? project = activeProject;
    if (project == null || _selectedLayerId == null) return null;
    for (final CanvasLayer layer in project.layers) {
      if (layer.id == _selectedLayerId) return layer;
    }
    return null;
  }

  List<CanvasLayer> get selectedLayers {
    final StudioProject? project = activeProject;
    if (project == null || _selectedLayerIds.isEmpty) {
      return const <CanvasLayer>[];
    }
    return List<CanvasLayer>.unmodifiable(
      project.layers.where(
        (CanvasLayer l) => _selectedLayerIds.contains(l.id),
      ),
    );
  }

  bool isLayerSelected(String layerId) => _selectedLayerIds.contains(layerId);

  bool get hasMultiSelection => _selectedLayerIds.length > 1;

  bool get canGroupSelection {
    final List<CanvasLayer> unlocked = selectedLayers
        .where((CanvasLayer l) => !l.locked)
        .toList(growable: false);
    if (unlocked.length < 2) return false;
    final Set<String?> groupIds =
        unlocked.map((CanvasLayer l) => l.groupId).toSet();
    if (groupIds.length == 1 &&
        groupIds.first != null &&
        groupIds.first!.isNotEmpty) {
      return false;
    }
    return true;
  }

  bool get canUngroupSelection {
    return selectedLayers.any(
      (CanvasLayer l) =>
          !l.locked && l.groupId != null && l.groupId!.isNotEmpty,
    );
  }

  bool get canAiRePromptSelectedLayer {
    if (_selectedLayerIds.length != 1) return false;
    final CanvasLayer? layer = selectedLayer;
    if (layer == null) return false;
    if (layer.type != LayerType.image) return false;
    if (layer.locked) return false;
    if (layer.groupId != null && layer.groupId!.isNotEmpty) return false;
    final String? b64 = layer.imagePngBase64;
    if (b64 == null || b64.trim().isEmpty) return false;
    return true;
  }

  /// True when an AI `layer_edit` request is currently being submitted or has
  /// an active queued/running background job targeting `(projectId, layerId)`.
  bool isLayerEditInFlightForLayer(String projectId, String layerId) {
    if (_inFlightLayerEditKeys.contains('$projectId::$layerId')) {
      return true;
    }
    for (final GenerateJobSummary job in _backgroundJobs) {
      if (job.mode != GenerateMode.layerEdit) continue;
      if (!job.status.isActive) continue;
      if (job.targetProjectId != projectId || job.targetLayerId != layerId) {
        continue;
      }
      if (_appliedLayerEditJobIds.contains(job.jobId) ||
          _dismissedJobIds.contains(job.jobId)) {
        continue;
      }
      return true;
    }
    return false;
  }

  /// True iff exactly one unlocked PNG image layer is selected and has no
  /// active/in-flight AI `layer_edit` job targeting it.
  bool get canSplitSelectedLayer {
    final StudioProject? project = activeProject;
    if (project == null) return false;
    if (_selectedLayerIds.length != 1) return false;
    final CanvasLayer? layer = selectedLayer;
    if (layer == null) return false;
    if (layer.locked || layer.type != LayerType.image) return false;
    if (isLayerEditInFlightForLayer(project.id, layer.id)) return false;
    return _resolveImageLayerPngBytes(layer) != null;
  }

  /// True iff exactly one unlocked multiline text layer with >= 2 non-empty
  /// lines is selected.
  bool get canSplitSelectedTextLines {
    if (_selectedLayerIds.length != 1) return false;
    final CanvasLayer? layer = selectedLayer;
    if (layer == null) return false;
    if (layer.locked || layer.type != LayerType.text) return false;
    if (!layer.text.trim().contains('\n')) return false;
    return _extractNonEmptyTextLines(layer.text).length >= 2;
  }

  bool get hasClipboard => _clipboardLayers.isNotEmpty;

  LayerStyleClipboard? get styleClipboard => _styleClipboard;
  bool get hasStyleClipboard => _styleClipboard != null;

  bool get canUndo => _undoStack.isNotEmpty;
  bool get canRedo => _redoStack.isNotEmpty;

  QuotaDecision evaluateAiCall({
    String resolution = '1K',
    double? estimatedCallUnitPriceUsd,
  }) {
    return quotaGuard.evaluate(
      backendConnected: isAiBackendConnected,
      resolution: resolution,
      userDailyCallsUsed: dailyAiCallsUsed,
      monthlyGlobalCallsUsed: monthlyGlobalAiCallsUsed,
      currentMonthlySpendUsd: currentMonthlySpendUsd,
      estimatedCallUnitPriceUsd: estimatedCallUnitPriceUsd,
    );
  }

  void _resetProjectsToStarterTemplates() {
    _projects
      ..clear()
      ..addAll(StarterProjects.initialProjects());
    _activeProjectId = null;
    _selectedLayerId = null;
    _selectedLayerIds.clear();
    _activeGestureSnapshot = null;
    _showEmptyStatePreview = false;
    _lastSavedAt = null;
    _undoStack.clear();
    _redoStack.clear();
  }

  void setAuthenticatedSession(AuthSession session) {
    final bool isAccountSwitch = _lastAuthenticatedUserId != null &&
        _lastAuthenticatedUserId != session.userId;
    _quotaRequestEpoch++;
    _resetBackgroundJobsState();
    if (isAccountSwitch) {
      _clipboardLayers = <CanvasLayer>[];
      _styleClipboard = null;
      _selectedLayerIds.clear();
      _selectedLayerId = null;
      _activeGestureSnapshot = null;
      _resetProjectsToStarterTemplates();
    }
    _sessionMode = StudioSessionMode.authenticated;
    _authSession = session;
    _lastAuthenticatedUserId = session.userId;
    _quotaSnapshot = null;
    _isLoadingQuota = false;
    _quotaStatusError = null;
    notifyListeners();
  }

  /// Rotates the active bearer session for the SAME verified Google user/tenant
  /// WITHOUT resetting current project, editor state, undo/redo, drafts, running
  /// background jobs, or quota snapshot. Returns true if updated.
  bool updateSameUserRefreshedSession(AuthSession refreshed) {
    final AuthSession? current = _authSession;
    final String? refreshedToken = refreshed.accessToken?.trim();
    final String? refreshedEmail = refreshed.email?.trim();
    if (_isDisposed ||
        !isGoogleBetaSession ||
        isReviewerDemoSession ||
        current == null ||
        refreshed.authProvider != 'google' ||
        refreshed.role == 'reviewer_demo' ||
        refreshedEmail == null ||
        refreshedEmail.isEmpty ||
        refreshedToken == null ||
        refreshedToken.isEmpty ||
        current.userId != refreshed.userId ||
        current.tenantId != refreshed.tenantId) {
      return false;
    }
    _authSession = refreshed;
    _safeNotifyListeners();
    return true;
  }

  /// Syncs live quota truth from `GET /api/v1/quota/status` with async race protection.
  /// Never calls the endpoint when offline, unauthenticated, or signed in as `reviewer_demo`.
  Future<void> syncQuotaStatus(GenerateService generateService) async {
    if (_isDisposed ||
        !isGoogleBetaSession ||
        isReviewerDemoSession ||
        !generateService.isConfigured) {
      return;
    }

    final AuthSession? session = _authSession;
    final String? token = session?.accessToken?.trim();
    if (session == null || token == null || token.isEmpty) {
      return;
    }

    final int requestEpoch = ++_quotaRequestEpoch;
    final String expectedUserId = session.userId;
    final String expectedToken = token;

    _isLoadingQuota = true;
    _quotaStatusError = null;
    _safeNotifyListeners();

    final QuotaStatusResult result = await generateService.fetchQuotaStatus(
      accessToken: token,
    );

    // Strictly discard stale responses arriving after dispose, sign-out,
    // identity switch, or a newer quota sync request.
    if (_isDisposed ||
        requestEpoch != _quotaRequestEpoch ||
        !isGoogleBetaSession ||
        _authSession?.userId != expectedUserId ||
        _authSession?.accessToken?.trim() != expectedToken) {
      return;
    }

    _isLoadingQuota = false;
    if (result.isSuccess && result.status != null) {
      _quotaSnapshot = result.status;
      _quotaStatusError = null;
    } else {
      _quotaSnapshot = null;
      _quotaStatusError = result.message;
    }
    _safeNotifyListeners();
  }

  /// Triggers a quota refresh when `reset_at` has passed for an active Google session.
  Future<void> syncQuotaIfResetPassed(
    GenerateService generateService, {
    DateTime? now,
  }) async {
    if (_isDisposed ||
        !isGoogleBetaSession ||
        isReviewerDemoSession ||
        !generateService.isConfigured ||
        _isLoadingQuota) {
      return;
    }
    if (GenerateService.hasResetPassed(quotaResetAt, now: now)) {
      await syncQuotaStatus(generateService);
    }
  }

  /// Applies verified quota telemetry returned by `POST /api/v1/generate`.
  void updateLiveQuota(GenerateQuota quota) {
    if (_isDisposed || !isGoogleBetaSession) return;
    _quotaRequestEpoch++;
    final int monthlyRem = quota.effectiveMonthlyRemaining;
    final bool enabled = quota.dailyRemaining > 0 && monthlyRem > 0;
    String? reason;
    if (quota.dailyRemaining <= 0) {
      reason = 'Daily generation limit reached. Resets at next UTC midnight.';
    } else if (monthlyRem <= 0) {
      reason = 'Monthly beta generation capacity has been reached.';
    }
    _quotaSnapshot = QuotaStatusSnapshot(
      dailyLimit: quota.dailyLimit,
      dailyUsed: quota.dailyUsed,
      dailyRemaining: quota.dailyRemaining,
      monthlyGlobalCap: quota.monthlyLimit,
      monthlyGlobalUsed: quota.monthlyUsed,
      monthlyRemaining: monthlyRem,
      generationEnabled: enabled,
      resetAt: quota.resetAt ?? _quotaSnapshot?.resetAt,
      failClosedReason: reason,
      unitPriceConfigured: _quotaSnapshot?.unitPriceConfigured ?? true,
    );
    _isLoadingQuota = false;
    _quotaStatusError = null;
    _safeNotifyListeners();
  }

  void signOut() {
    if (_isDisposed) return;
    _quotaRequestEpoch++;
    _resetBackgroundJobsState();
    _clipboardLayers = <CanvasLayer>[];
    _styleClipboard = null;
    _selectedLayerIds.clear();
    _selectedLayerId = null;
    _activeGestureSnapshot = null;
    _resetProjectsToStarterTemplates();
    _sessionMode = StudioSessionMode.signedOut;
    _authSession = null;
    _lastAuthenticatedUserId = null;
    _quotaSnapshot = null;
    _isLoadingQuota = false;
    _quotaStatusError = null;
    _safeNotifyListeners();
  }

  @override
  void dispose() {
    _isDisposed = true;
    _quotaRequestEpoch++;
    _jobsSessionEpoch++;
    _cancelJobPolling();
    super.dispose();
  }

  void _safeNotifyListeners() {
    if (_isDisposed) return;
    notifyListeners();
  }

  bool _isJobsSessionValid(
    int expectedEpoch,
    String expectedUserId,
    String expectedToken,
  ) {
    return !_isDisposed &&
        expectedEpoch == _jobsSessionEpoch &&
        isGoogleBetaSession &&
        !isReviewerDemoSession &&
        _authSession?.userId == expectedUserId;
  }

  void _resetBackgroundJobsState() {
    _jobsSessionEpoch++;
    _cancelJobPolling();
    _backgroundJobs = <GenerateJobSummary>[];
    _isLoadingJobs = false;
    _jobsError = null;
    _cachedJobResults.clear();
    _openedJobProjectIds.clear();
    _dismissedJobIds.clear();
    _appliedLayerEditJobIds.clear();
    _inFlightLayerEditKeys.clear();
    _pollBackoffIndex = 0;
    _isPollingTickActive = false;
  }

  void _cancelJobPolling() {
    _jobPollTimer?.cancel();
    _jobPollTimer = null;
  }

  void _upsertJob(GenerateJobSummary job) {
    final int idx = _backgroundJobs.indexWhere(
      (GenerateJobSummary existing) => existing.jobId == job.jobId,
    );
    if (idx == -1) {
      _backgroundJobs = <GenerateJobSummary>[job, ..._backgroundJobs];
    } else {
      final List<GenerateJobSummary> next =
          List<GenerateJobSummary>.from(_backgroundJobs);
      next[idx] = job;
      _backgroundJobs = next;
    }
  }

  void _scheduleNextJobPoll(GenerateService generateService) {
    _cancelJobPolling();
    if (_isDisposed ||
        !isGoogleBetaSession ||
        isReviewerDemoSession ||
        !generateService.isConfigured ||
        !hasActiveBackgroundJobs) {
      return;
    }
    final int idx = _pollBackoffIndex.clamp(0, _jobPollDelays.length - 1);
    final Duration delay = _jobPollDelays[idx];
    if (_pollBackoffIndex < _jobPollDelays.length - 1) {
      _pollBackoffIndex += 1;
    }
    final int scheduledEpoch = _jobsSessionEpoch;
    _jobPollTimer = Timer(delay, () {
      if (_isDisposed || scheduledEpoch != _jobsSessionEpoch) return;
      unawaited(_runJobPollTick(generateService));
    });
  }

  Future<void> _runJobPollTick(GenerateService generateService) async {
    if (_isDisposed || _isPollingTickActive) return;
    if (!isGoogleBetaSession ||
        isReviewerDemoSession ||
        !generateService.isConfigured) {
      _cancelJobPolling();
      return;
    }
    final List<GenerateJobSummary> activeJobs = _backgroundJobs
        .where((GenerateJobSummary job) => job.status.isActive)
        .toList(growable: false);
    if (activeJobs.isEmpty) {
      _cancelJobPolling();
      return;
    }
    _isPollingTickActive = true;
    final int tickEpoch = _jobsSessionEpoch;
    try {
      for (final GenerateJobSummary job in activeJobs) {
        if (_isDisposed || tickEpoch != _jobsSessionEpoch) {
          return;
        }
        await pollBackgroundJob(generateService, job.jobId);
      }
    } finally {
      _isPollingTickActive = false;
      if (!_isDisposed &&
          tickEpoch == _jobsSessionEpoch &&
          hasActiveBackgroundJobs) {
        _scheduleNextJobPoll(generateService);
      }
    }
  }

  /// Submits a background generation job once via `POST /api/v1/generate/jobs`.
  /// Never calls the endpoint when offline, unauthenticated, unconfigured, or
  /// signed in as `reviewer_demo`. Never auto-retries.
  Future<GenerateJobResult> submitBackgroundJob(
    GenerateService generateService, {
    required GenerateMode mode,
    required String prompt,
    required AspectPreset aspectPreset,
    String? stylePreset,
    Uint8List? imageBytes,
    String? imageMimeType,
    String? idempotencyKey,
  }) async {
    if (_isDisposed ||
        !isGoogleBetaSession ||
        isReviewerDemoSession ||
        !generateService.isConfigured) {
      return const GenerateJobResult.failed(
        message:
            'Live AI generation is available only for invited Google studio accounts.',
      );
    }

    final AuthSession? session = _authSession;
    final String? token = session?.accessToken?.trim();
    if (session == null || token == null || token.isEmpty) {
      return const GenerateJobResult.failed(
        statusCode: 401,
        message:
            'Your studio session has expired. Please sign in again with your Google account.',
      );
    }

    final int requestEpoch = _jobsSessionEpoch;
    final String expectedUserId = session.userId;
    final String expectedToken = token;

    final GenerateJobResult result = await generateService.submitGenerateJob(
      accessToken: expectedToken,
      mode: mode,
      prompt: prompt,
      aspectPreset: aspectPreset,
      stylePreset: stylePreset,
      imageBytes: imageBytes,
      imageMimeType: imageMimeType,
      idempotencyKey: idempotencyKey,
    );

    if (!_isJobsSessionValid(requestEpoch, expectedUserId, expectedToken)) {
      return const GenerateJobResult.failed(
        message: 'Studio session changed before the request completed.',
      );
    }

    if (result.isSuccess && result.job != null) {
      final GenerateJobSummary job = result.job!;
      _dismissedJobIds.remove(job.jobId);
      _upsertJob(job);
      _jobsError = null;
      _pollBackoffIndex = 0;
      if (job.quota != null) {
        updateLiveQuota(job.quota!);
      }
      if (job.status.isActive) {
        _scheduleNextJobPoll(generateService);
      } else if (job.status == GenerateJobStatus.succeeded) {
        unawaited(pollBackgroundJob(generateService, job.jobId));
      }
      _safeNotifyListeners();
      return result;
    }

    final int? code = result.statusCode;
    if (!_isDisposed &&
        (result.isTimeout ||
            code == null ||
            code == 429 ||
            code == 500 ||
            code == 502 ||
            code == 503 ||
            code == 504)) {
      unawaited(syncQuotaStatus(generateService));
    }
    return result;
  }

  /// Syncs the authenticated user's background jobs from `GET /api/v1/generate/jobs`.
  /// Never calls the endpoint when offline, unauthenticated, unconfigured, or
  /// signed in as `reviewer_demo`.
  Future<void> syncBackgroundJobs(
    GenerateService generateService, {
    bool silent = false,
  }) async {
    if (_isDisposed ||
        !isGoogleBetaSession ||
        isReviewerDemoSession ||
        !generateService.isConfigured) {
      return;
    }

    final AuthSession? session = _authSession;
    final String? token = session?.accessToken?.trim();
    if (session == null || token == null || token.isEmpty) {
      return;
    }

    final int requestEpoch = _jobsSessionEpoch;
    final String expectedUserId = session.userId;
    final String expectedToken = token;

    if (!silent) {
      _isLoadingJobs = true;
      _safeNotifyListeners();
    }

    final GenerateJobListResult result =
        await generateService.listGenerateJobs(accessToken: expectedToken);

    if (!_isJobsSessionValid(requestEpoch, expectedUserId, expectedToken)) {
      return;
    }

    _isLoadingJobs = false;
    if (result.isSuccess) {
      final Set<String> previouslyActiveIds = _backgroundJobs
          .where((GenerateJobSummary j) => j.status.isActive)
          .map((GenerateJobSummary j) => j.jobId)
          .toSet();
      bool transitionedToTerminal = false;
      for (final GenerateJobSummary job in result.jobs) {
        if (previouslyActiveIds.contains(job.jobId) && job.status.isTerminal) {
          transitionedToTerminal = true;
        }
      }
      _backgroundJobs = List<GenerateJobSummary>.from(result.jobs);
      _jobsError = null;
      if (transitionedToTerminal) {
        unawaited(syncQuotaStatus(generateService));
      }
      if (hasActiveBackgroundJobs) {
        _pollBackoffIndex = 0;
        _scheduleNextJobPoll(generateService);
      } else {
        _cancelJobPolling();
      }
    } else {
      // Keep last known active jobs intact on transient network/server errors.
      _jobsError = (result.isNetworkError || result.isTimeout)
          ? 'Connection paused \u2014 tap Refresh to check progress.'
          : result.message;
    }
    _safeNotifyListeners();
  }

  /// Polls a single background job via `GET /api/v1/generate/jobs/{job_id}`.
  /// Never re-POSTs `/api/v1/generate/jobs`.
  Future<GenerateJobResult> pollBackgroundJob(
    GenerateService generateService,
    String jobId, {
    bool manual = false,
  }) async {
    if (_isDisposed ||
        !isGoogleBetaSession ||
        isReviewerDemoSession ||
        !generateService.isConfigured) {
      return const GenerateJobResult.failed(
        message: 'Cloud AI generation is not available in this session.',
      );
    }

    final AuthSession? session = _authSession;
    final String? token = session?.accessToken?.trim();
    if (session == null || token == null || token.isEmpty) {
      return const GenerateJobResult.failed(
        statusCode: 401,
        message:
            'Your studio session has expired. Please sign in again with your Google account.',
      );
    }

    final int requestEpoch = _jobsSessionEpoch;
    final String expectedUserId = session.userId;
    final String expectedToken = token;

    final GenerateJobResult result = await generateService.fetchGenerateJob(
      accessToken: expectedToken,
      jobId: jobId,
    );

    if (!_isJobsSessionValid(requestEpoch, expectedUserId, expectedToken)) {
      return const GenerateJobResult.failed(
        message: 'Studio session changed before job status returned.',
      );
    }

    if (result.isSuccess && result.detail != null) {
      final GenerateJobDetail detail = result.detail!;
      final GenerateJobSummary? previous = jobById(detail.jobId);
      final bool wasActive = previous == null || previous.status.isActive;

      _upsertJob(detail);
      _jobsError = null;

      if (detail.status == GenerateJobStatus.succeeded &&
          detail.result != null) {
        _cachedJobResults[detail.jobId] = detail.result!;
      }

      if (detail.quota != null) {
        updateLiveQuota(detail.quota!);
      }

      if (detail.status.isTerminal && wasActive) {
        unawaited(syncQuotaStatus(generateService));
      }

      if (hasActiveBackgroundJobs) {
        if (manual) {
          _pollBackoffIndex = 0;
          _scheduleNextJobPoll(generateService);
        }
      } else {
        _cancelJobPolling();
      }
      _safeNotifyListeners();
      return result;
    }

    // Transient offline/network error: keep job in its last known active state!
    _jobsError = (result.isNetworkError || result.isTimeout)
        ? 'Connection paused \u2014 tap Refresh to check progress.'
        : result.message;
    if (manual && hasActiveBackgroundJobs) {
      _pollBackoffIndex = 0;
      _scheduleNextJobPoll(generateService);
    }
    _safeNotifyListeners();
    return result;
  }

  /// Submits a single-image-layer AI Re-Prompt (`layer_edit`) job once via
  /// `POST /api/v1/generate/jobs`, sending ONLY the selected layer's PNG.
  /// Protected by session epoch, userId, token, and dispose guards.
  Future<GenerateJobResult> submitLayerEditJob(
    GenerateService generateService, {
    required String projectId,
    required String layerId,
    required String prompt,
    String? stylePreset,
    String? idempotencyKey,
  }) async {
    if (_isDisposed ||
        !isGoogleBetaSession ||
        isReviewerDemoSession ||
        !generateService.isConfigured) {
      return const GenerateJobResult.failed(
        message:
            'Live AI layer editing is available only for invited Google studio accounts.',
      );
    }

    StudioProject? targetProject;
    for (final StudioProject p in _projects) {
      if (p.id == projectId) {
        targetProject = p;
        break;
      }
    }
    if (targetProject == null) {
      return const GenerateJobResult.failed(
        message: 'Target project could not be found in your workspace.',
      );
    }

    CanvasLayer? targetLayer;
    for (final CanvasLayer l in targetProject.layers) {
      if (l.id == layerId) {
        targetLayer = l;
        break;
      }
    }
    if (targetLayer == null) {
      return const GenerateJobResult.failed(
        message: 'Selected layer could not be found in this project.',
      );
    }
    if (targetLayer.locked) {
      return const GenerateJobResult.failed(
        message:
            'This layer is locked. Unlock it in the Layers list to edit or use AI Re-Prompt.',
      );
    }
    if (targetLayer.groupId != null && targetLayer.groupId!.isNotEmpty) {
      return const GenerateJobResult.failed(
        message: 'Ungroup this image layer before running AI Re-Prompt.',
      );
    }
    if (targetLayer.type != LayerType.image) {
      return const GenerateJobResult.failed(
        message: 'AI Re-Prompt is only available for PNG image layers.',
      );
    }

    final Uint8List? layerPngBytes = targetLayer.imageBytes ??
        GenerateService.tryDecodeBase64Png(targetLayer.imagePngBase64);
    if (layerPngBytes == null ||
        GenerateService.detectImageMimeType(layerPngBytes) != 'image/png') {
      return const GenerateJobResult.failed(
        message:
            'This image layer does not contain valid PNG data for AI Re-Prompt.',
      );
    }

    final AuthSession? session = _authSession;
    final String? token = session?.accessToken?.trim();
    if (session == null || token == null || token.isEmpty) {
      return const GenerateJobResult.failed(
        statusCode: 401,
        message:
            'Your studio session has expired. Please sign in again with your Google account.',
      );
    }

    final int requestEpoch = _jobsSessionEpoch;
    final String expectedUserId = session.userId;
    final String expectedToken = token;
    final String inFlightKey = '$projectId::$layerId';
    if (_inFlightLayerEditKeys.contains(inFlightKey)) {
      return const GenerateJobResult.failed(
        message:
            'An AI Re-Prompt request is already being submitted for this layer.',
      );
    }

    _inFlightLayerEditKeys.add(inFlightKey);
    final GenerateJobResult result;
    try {
      result = await generateService.submitGenerateJob(
        accessToken: expectedToken,
        mode: GenerateMode.layerEdit,
        prompt: prompt,
        aspectPreset: targetProject.preset,
        stylePreset: stylePreset,
        imageBytes: layerPngBytes,
        imageMimeType: 'image/png',
        idempotencyKey:
            idempotencyKey ?? GenerateService.generateIdempotencyKey(),
        targetProjectId: targetProject.id,
        targetLayerId: targetLayer.id,
        targetLayerName: targetLayer.name,
      );
    } finally {
      _inFlightLayerEditKeys.remove(inFlightKey);
    }

    if (!_isJobsSessionValid(requestEpoch, expectedUserId, expectedToken)) {
      return const GenerateJobResult.failed(
        message: 'Studio session changed before the layer edit request completed.',
      );
    }

    if (result.isSuccess && result.job != null) {
      final GenerateJobSummary job = result.job!;
      _dismissedJobIds.remove(job.jobId);
      _upsertJob(job);
      _jobsError = null;
      _pollBackoffIndex = 0;
      if (job.quota != null) {
        updateLiveQuota(job.quota!);
      }
      if (job.status.isActive) {
        _scheduleNextJobPoll(generateService);
      } else if (job.status == GenerateJobStatus.succeeded) {
        unawaited(pollBackgroundJob(generateService, job.jobId));
      }
      _safeNotifyListeners();
      return result;
    }

    final int? code = result.statusCode;
    if (!_isDisposed &&
        (result.isTimeout ||
            code == null ||
            code == 429 ||
            code == 500 ||
            code == 502 ||
            code == 503 ||
            code == 504)) {
      unawaited(syncQuotaStatus(generateService));
    }
    return result;
  }

  /// Fetches (or reads from cache) the edited PNG base64 string for a completed
  /// `layer_edit` job, with session/dispose guards.
  Future<String?> fetchLayerEditResultPngBase64(
    GenerateService generateService,
    String jobId,
  ) async {
    if (_isDisposed) return null;
    final int requestEpoch = _jobsSessionEpoch;
    final String? expectedUserId = _authSession?.userId;
    final String? expectedToken = _authSession?.accessToken?.trim();

    GenerateResponse? response = _cachedJobResults[jobId];
    if (response == null) {
      if (expectedUserId == null ||
          expectedToken == null ||
          expectedToken.isEmpty) {
        return null;
      }
      final GenerateJobResult fetched = await pollBackgroundJob(
        generateService,
        jobId,
        manual: true,
      );
      if (!_isJobsSessionValid(requestEpoch, expectedUserId, expectedToken)) {
        return null;
      }
      if (!fetched.isSuccess) {
        return null;
      }
      response = _cachedJobResults[jobId] ?? fetched.detail?.result;
    }

    if (_isDisposed || response == null) {
      return null;
    }
    for (final CanvasLayer layer in response.layers) {
      if (layer.type == LayerType.image &&
          layer.imagePngBase64 != null &&
          layer.imagePngBase64!.trim().isNotEmpty) {
        return layer.imagePngBase64;
      }
    }
    return response.previewPngBase64;
  }

  /// Applies a completed `layer_edit` PNG ONLY to the exact `(projectId, layerId)`
  /// image layer — preserving geometry, rotation, visibility, opacity, lock,
  /// z-index order, and all other layers, with full Undo/Redo support.
  bool applyLayerEditToProject({
    required String projectId,
    required String layerId,
    required String editedPngBase64,
    String? jobId,
  }) {
    if (_isDisposed) return false;
    if (jobId != null && _appliedLayerEditJobIds.contains(jobId)) {
      return false;
    }

    final int projectIdx =
        _projects.indexWhere((StudioProject p) => p.id == projectId);
    if (projectIdx == -1) return false;
    final StudioProject project = _projects[projectIdx];

    final int layerIdx =
        project.layers.indexWhere((CanvasLayer l) => l.id == layerId);
    if (layerIdx == -1) return false;
    final CanvasLayer target = project.layers[layerIdx];

    if (target.type != LayerType.image || target.locked) {
      return false;
    }

    final String? cleanBase64 = GenerateService.sanitizeBase64(editedPngBase64);
    final Uint8List? decodedBytes =
        GenerateService.tryDecodeBase64Png(cleanBase64);
    if (cleanBase64 == null ||
        decodedBytes == null ||
        GenerateService.detectImageMimeType(decodedBytes) != 'image/png') {
      return false;
    }

    if (_activeProjectId == projectId) {
      _pushUndo(project);
    }

    final List<CanvasLayer> updatedLayers =
        List<CanvasLayer>.from(project.layers);
    updatedLayers[layerIdx] = target.copyWith(
      imagePngBase64: cleanBase64,
      imageBytes: decodedBytes,
    );

    final DateTime now = DateTime.now().toUtc();
    _projects[projectIdx] = project.copyWith(
      layers: List<CanvasLayer>.unmodifiable(updatedLayers),
      updatedAt: now,
    );
    _lastSavedAt = now;
    if (jobId != null) {
      _appliedLayerEditJobIds.add(jobId);
    }
    _safeNotifyListeners();
    return true;
  }

  /// Deterministic, relaunch-stable [StudioProject.id] derived from a
  /// server-generated background job's `job_id`.
  static String projectIdForJob(String jobId) => 'proj-job-${jobId.trim()}';

  /// Safe orphan recovery: opens a completed `layer_edit` job as a brand-new
  /// standalone project when the originating project/layer no longer exists.
  /// Never overwrites any existing project.
  Future<StudioProject?> openLayerEditAsStandaloneProject(
    GenerateService generateService,
    String jobId,
  ) async {
    if (_isDisposed) return null;
    final String stableProjectId = projectIdForJob(jobId);
    if (_projects.any((StudioProject p) => p.id == stableProjectId)) {
      _openedJobProjectIds[jobId] = stableProjectId;
      openProject(stableProjectId);
      return activeProject;
    }
    final String? existingProjectId = _openedJobProjectIds[jobId];
    if (existingProjectId != null) {
      final bool stillExists = _projects.any(
        (StudioProject p) => p.id == existingProjectId,
      );
      if (stillExists) {
        openProject(existingProjectId);
        return activeProject;
      }
      _openedJobProjectIds.remove(jobId);
    }

    final int requestEpoch = _jobsSessionEpoch;
    final String? expectedUserId = _authSession?.userId;
    final String? expectedToken = _authSession?.accessToken?.trim();

    GenerateResponse? response = _cachedJobResults[jobId];
    if (response == null) {
      if (expectedUserId == null ||
          expectedToken == null ||
          expectedToken.isEmpty) {
        return null;
      }
      final GenerateJobResult fetched = await pollBackgroundJob(
        generateService,
        jobId,
        manual: true,
      );
      if (!_isJobsSessionValid(requestEpoch, expectedUserId, expectedToken)) {
        return null;
      }
      if (!fetched.isSuccess) {
        return null;
      }
      response = _cachedJobResults[jobId] ?? fetched.detail?.result;
    }

    if (_isDisposed || response == null) {
      return null;
    }

    final GenerateJobSummary? summary = jobById(jobId);
    final String titleSeed = summary?.targetLayerName?.trim().isNotEmpty == true
        ? '${summary!.targetLayerName!} (AI Edit)'
        : (summary?.promptPreview ?? 'Edited Layer');
    final StudioProject project = response.toStudioProject(
      id: stableProjectId,
      promptTitle: titleSeed,
    );
    final StudioProject stored = addGeneratedProject(project);
    _openedJobProjectIds[jobId] = stored.id;
    _appliedLayerEditJobIds.add(jobId);
    _safeNotifyListeners();
    return stored;
  }

  /// Opens a completed background job directly in the editor, deriving a
  /// deterministic [StudioProject.id] (`proj-job-<jobId>`) and reusing any
  /// existing project with that ID so it is never duplicated across reopens
  /// or app relaunches.
  ///
  /// Strictly refuses `GenerateMode.layerEdit` jobs so a single-layer edit can
  /// never overwrite or spawn a whole project via the generic flow.
  Future<StudioProject?> openCompletedJobInEditor(
    GenerateService generateService,
    String jobId,
  ) async {
    if (_isDisposed) return null;
    final GenerateJobSummary? knownSummary = jobById(jobId);
    if (knownSummary?.mode == GenerateMode.layerEdit) {
      return null;
    }
    final String stableProjectId = projectIdForJob(jobId);
    if (_projects.any((StudioProject p) => p.id == stableProjectId)) {
      _openedJobProjectIds[jobId] = stableProjectId;
      openProject(stableProjectId);
      return activeProject;
    }
    final String? existingProjectId = _openedJobProjectIds[jobId];
    if (existingProjectId != null) {
      final bool stillExists = _projects.any(
        (StudioProject p) => p.id == existingProjectId,
      );
      if (stillExists) {
        openProject(existingProjectId);
        return activeProject;
      }
      _openedJobProjectIds.remove(jobId);
    }

    final int requestEpoch = _jobsSessionEpoch;
    final String? expectedUserId = _authSession?.userId;
    final String? expectedToken = _authSession?.accessToken?.trim();

    GenerateResponse? response = _cachedJobResults[jobId];
    if (response == null) {
      if (expectedUserId == null ||
          expectedToken == null ||
          expectedToken.isEmpty) {
        return null;
      }
      final GenerateJobResult fetched = await pollBackgroundJob(
        generateService,
        jobId,
        manual: true,
      );
      if (!_isJobsSessionValid(requestEpoch, expectedUserId, expectedToken)) {
        return null;
      }
      if (!fetched.isSuccess) {
        return null;
      }
      response = _cachedJobResults[jobId] ?? fetched.detail?.result;
    }

    if (_isDisposed || response == null) {
      return null;
    }
    if (response.mode == GenerateMode.layerEdit) {
      return null;
    }

    final GenerateJobSummary? summary = jobById(jobId);
    if (summary?.mode == GenerateMode.layerEdit) {
      return null;
    }
    final StudioProject project = response.toStudioProject(
      id: stableProjectId,
      promptTitle: summary?.promptPreview,
    );
    final StudioProject? separated = await _autoSeparateImportedProjectAsync(
      project,
      requestEpoch: requestEpoch,
    );
    if (separated == null ||
        _isDisposed ||
        _jobsSessionEpoch != requestEpoch) {
      return null;
    }
    if (expectedUserId != null &&
        expectedToken != null &&
        expectedToken.isNotEmpty &&
        !_isJobsSessionValid(requestEpoch, expectedUserId, expectedToken)) {
      return null;
    }
    final StudioProject stored = _insertPreparedGeneratedProject(separated);
    _openedJobProjectIds[jobId] = stored.id;
    _safeNotifyListeners();
    return stored;
  }

  /// Dismisses a failed or completed background job card locally.
  void dismissBackgroundJob(String jobId) {
    if (_isDisposed) return;
    _dismissedJobIds.add(jobId);
    _safeNotifyListeners();
  }

  void toggleEmptyStatePreview(bool value) {
    _showEmptyStatePreview = value;
    notifyListeners();
  }

  void openProject(String projectId) {
    _activeProjectId = projectId;
    _undoStack.clear();
    _redoStack.clear();
    _activeGestureSnapshot = null;
    _selectedLayerIds.clear();
    final StudioProject? project = activeProject;
    _selectedLayerId = project != null && project.layers.isNotEmpty
        ? project.layers.last.id
        : null;
    if (_selectedLayerId != null) {
      _selectedLayerIds.add(_selectedLayerId!);
    }
    _lastSavedAt = project?.updatedAt ?? DateTime.now().toUtc();
    notifyListeners();
  }

  StudioProject createBlankProject(AspectPreset preset, {String? title}) {
    final String id = _nextId('proj');
    final StudioProject project = StarterProjects.blankProject(
      id: id,
      preset: preset,
      updatedAt: DateTime.now().toUtc(),
      title: title,
    );
    _projects.insert(0, project);
    _showEmptyStatePreview = false;
    openProject(project.id);
    return project;
  }

  StudioProject createFromStarterTemplate(String templateKey) {
    final String id = _nextId('proj');
    final DateTime now = DateTime.now().toUtc();
    final StudioProject project;
    switch (templateKey) {
      case 'story':
        project = StarterProjects.weeklyDropStory(
          id: id,
          updatedAt: now,
          title: 'Peeled Story Composition — 9:16',
        );
      case 'thumbnail':
        project = StarterProjects.podcastThumbnail16x9(
          id: id,
          updatedAt: now,
          title: 'Peeled Episode Cover — 16:9',
        );
      case 'launch':
      default:
        project = StarterProjects.creatorLaunchSquare(
          id: id,
          updatedAt: now,
          title: 'Peeled Launch Card — 1:1',
        );
    }
    _projects.insert(0, project);
    _showEmptyStatePreview = false;
    openProject(project.id);
    return project;
  }

  /// Inserts a newly generated or peeled project at the top and opens it,
  /// deduplicating by exact non-empty [StudioProject.id] if already present.
  ///
  /// Automatically separates disconnected non-backdrop foreground PNG layers
  /// locally (0 credits, 0 network) while never displacing the index-0
  /// backdrop and preserving all vector SVG shapes and live text layers.
  StudioProject addGeneratedProject(StudioProject project) {
    final String trimmedId = project.id.trim();
    if (trimmedId.isNotEmpty) {
      final int existingIdx =
          _projects.indexWhere((StudioProject p) => p.id == trimmedId);
      if (existingIdx != -1) {
        _showEmptyStatePreview = false;
        openProject(trimmedId);
        return _projects[existingIdx];
      }
    }
    final String id = trimmedId.isEmpty ? _nextId('ai-proj') : trimmedId;
    final StudioProject stored = _autoSeparateImportedProject(
      project.copyWith(id: id),
    );
    return _insertPreparedGeneratedProject(stored);
  }

  StudioProject _insertPreparedGeneratedProject(StudioProject project) {
    final String trimmedId = project.id.trim();
    if (trimmedId.isNotEmpty) {
      final int existingIdx =
          _projects.indexWhere((StudioProject p) => p.id == trimmedId);
      if (existingIdx != -1) {
        _showEmptyStatePreview = false;
        openProject(trimmedId);
        return _projects[existingIdx];
      }
    }
    final String id = trimmedId.isEmpty ? _nextId('ai-proj') : trimmedId;
    final StudioProject stored =
        project.id == id ? project : project.copyWith(id: id);
    _projects.insert(0, stored);
    _showEmptyStatePreview = false;
    openProject(stored.id);
    return stored;
  }

  void deleteProject(String projectId) {
    _projects.removeWhere((StudioProject p) => p.id == projectId);
    _openedJobProjectIds.removeWhere(
      (String _, String storedId) => storedId == projectId,
    );
    if (_activeProjectId == projectId) {
      _activeProjectId = null;
      _selectedLayerId = null;
      _selectedLayerIds.clear();
      _activeGestureSnapshot = null;
      _undoStack.clear();
      _redoStack.clear();
    }
    notifyListeners();
  }

  void selectLayer(String? layerId, {bool additive = false}) {
    if (layerId == null) {
      if (!additive) {
        clearSelection();
      }
      return;
    }

    final StudioProject? project = activeProject;
    if (project == null) return;
    CanvasLayer? clicked;
    for (final CanvasLayer l in project.layers) {
      if (l.id == layerId) {
        clicked = l;
        break;
      }
    }
    if (clicked == null) {
      if (!additive) {
        clearSelection();
      }
      return;
    }

    final Set<String> targetIds = <String>{layerId};
    final String? gid = clicked.groupId;
    if (gid != null && gid.isNotEmpty) {
      for (final CanvasLayer l in project.layers) {
        if (l.groupId == gid) {
          targetIds.add(l.id);
        }
      }
    }

    if (!additive) {
      _selectedLayerIds
        ..clear()
        ..addAll(targetIds);
      _selectedLayerId = layerId;
    } else if (_selectedLayerIds.contains(layerId)) {
      _selectedLayerIds.removeAll(targetIds);
      if (_selectedLayerId == layerId ||
          (_selectedLayerId != null &&
              !_selectedLayerIds.contains(_selectedLayerId))) {
        _selectedLayerId =
            _selectedLayerIds.isNotEmpty ? _selectedLayerIds.last : null;
      }
    } else {
      _selectedLayerIds.addAll(targetIds);
      _selectedLayerId = layerId;
    }
    notifyListeners();
  }

  void selectAllLayers() {
    final StudioProject? project = activeProject;
    if (project == null) return;
    _selectedLayerIds.clear();
    if (project.layers.isEmpty) {
      _selectedLayerId = null;
      notifyListeners();
      return;
    }
    for (final CanvasLayer l in project.layers) {
      _selectedLayerIds.add(l.id);
    }
    _selectedLayerId = project.layers.last.id;
    notifyListeners();
  }

  void clearSelection() {
    if (_selectedLayerId == null && _selectedLayerIds.isEmpty) return;
    _selectedLayerIds.clear();
    _selectedLayerId = null;
    notifyListeners();
  }

  void renameLayer(String layerId, String newName) {
    final String trimmed = newName.trim();
    if (trimmed.isEmpty) return;
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked || target.name == trimmed) return;
    _updateLayer(
      layerId,
      (CanvasLayer layer) => layer.copyWith(name: trimmed),
    );
  }

  /// Reorders a layer using `project.layers` stack indices
  /// (`0` = backmost, `layers.length - 1` = frontmost).
  void reorderLayerByIndex(int oldIndex, int newIndex) {
    final StudioProject? project = activeProject;
    if (project == null || project.layers.isEmpty) return;
    if (oldIndex < 0 || oldIndex >= project.layers.length) return;
    final CanvasLayer moving = project.layers[oldIndex];
    if (moving.locked) return;
    final int targetIdx = newIndex.clamp(0, project.layers.length - 1);
    if (targetIdx == oldIndex) return;

    _mutateActiveProject((StudioProject p) {
      final List<CanvasLayer> updated = List<CanvasLayer>.from(p.layers);
      final CanvasLayer item = updated.removeAt(oldIndex);
      updated.insert(targetIdx, item);
      return p.copyWith(layers: List<CanvasLayer>.unmodifiable(updated));
    });
  }

  void bringLayerForward(String layerId) {
    final StudioProject? project = activeProject;
    if (project == null) return;
    final int idx =
        project.layers.indexWhere((CanvasLayer l) => l.id == layerId);
    if (idx == -1 || idx >= project.layers.length - 1) return;
    if (project.layers[idx].locked) return;
    reorderLayerByIndex(idx, idx + 1);
  }

  void sendLayerBackward(String layerId) {
    final StudioProject? project = activeProject;
    if (project == null) return;
    final int idx =
        project.layers.indexWhere((CanvasLayer l) => l.id == layerId);
    if (idx <= 0) return;
    if (project.layers[idx].locked) return;
    reorderLayerByIndex(idx, idx - 1);
  }

  void bringLayerToFront(String layerId) {
    final StudioProject? project = activeProject;
    if (project == null) return;
    final int idx =
        project.layers.indexWhere((CanvasLayer l) => l.id == layerId);
    if (idx == -1 || idx >= project.layers.length - 1) return;
    if (project.layers[idx].locked) return;
    reorderLayerByIndex(idx, project.layers.length - 1);
  }

  void sendLayerToBack(String layerId) {
    final StudioProject? project = activeProject;
    if (project == null) return;
    final int idx =
        project.layers.indexWhere((CanvasLayer l) => l.id == layerId);
    if (idx <= 0) return;
    if (project.layers[idx].locked) return;
    reorderLayerByIndex(idx, 0);
  }

  void duplicateSelectedLayers() {
    final StudioProject? project = activeProject;
    if (project == null) return;
    final List<CanvasLayer> source = selectedLayers;
    if (source.isEmpty) return;

    final Map<String, String> groupIdMap = <String, String>{};
    final List<CanvasLayer> copies = <CanvasLayer>[];
    for (final CanvasLayer layer in source) {
      String? nextGroupId;
      if (layer.groupId != null && layer.groupId!.isNotEmpty) {
        nextGroupId = groupIdMap.putIfAbsent(
          layer.groupId!,
          () => _nextId('grp'),
        );
      }
      copies.add(
        layer.copyWith(
          id: _nextId('layer'),
          name: '${layer.name} Copy',
          x: layer.x + 24.0,
          y: layer.y + 24.0,
          locked: false,
          groupId: nextGroupId,
          clearGroupId: nextGroupId == null,
        ),
      );
    }

    _mutateActiveProject(
      (StudioProject p) => p.copyWith(
        layers: List<CanvasLayer>.unmodifiable(
          <CanvasLayer>[...p.layers, ...copies],
        ),
      ),
    );
    _selectedLayerIds
      ..clear()
      ..addAll(copies.map((CanvasLayer l) => l.id));
    _selectedLayerId = copies.last.id;
    notifyListeners();
  }

  void copySelectedLayers() {
    final List<CanvasLayer> source = selectedLayers;
    if (source.isEmpty) return;
    _clipboardLayers = List<CanvasLayer>.from(source);
    notifyListeners();
  }

  void pasteLayers() {
    final StudioProject? project = activeProject;
    if (project == null || _clipboardLayers.isEmpty) return;

    final Map<String, String> groupIdMap = <String, String>{};
    final List<CanvasLayer> pasted = <CanvasLayer>[];
    for (final CanvasLayer layer in _clipboardLayers) {
      String? nextGroupId;
      if (layer.groupId != null && layer.groupId!.isNotEmpty) {
        nextGroupId = groupIdMap.putIfAbsent(
          layer.groupId!,
          () => _nextId('grp'),
        );
      }
      pasted.add(
        layer.copyWith(
          id: _nextId('layer'),
          name: '${layer.name} Copy',
          x: layer.x + 24.0,
          y: layer.y + 24.0,
          locked: false,
          groupId: nextGroupId,
          clearGroupId: nextGroupId == null,
        ),
      );
    }

    _mutateActiveProject(
      (StudioProject p) => p.copyWith(
        layers: List<CanvasLayer>.unmodifiable(
          <CanvasLayer>[...p.layers, ...pasted],
        ),
      ),
    );
    _selectedLayerIds
      ..clear()
      ..addAll(pasted.map((CanvasLayer l) => l.id));
    _selectedLayerId = pasted.last.id;
    notifyListeners();
  }

  void deleteSelectedLayers() {
    final StudioProject? project = activeProject;
    if (project == null || _selectedLayerIds.isEmpty) return;
    final Set<String> deletableIds = project.layers
        .where((CanvasLayer l) => _selectedLayerIds.contains(l.id) && !l.locked)
        .map((CanvasLayer l) => l.id)
        .toSet();
    if (deletableIds.isEmpty) return;

    _mutateActiveProject((StudioProject p) {
      final List<CanvasLayer> remaining = p.layers
          .where((CanvasLayer l) => !deletableIds.contains(l.id))
          .toList(growable: false);
      return p.copyWith(layers: List<CanvasLayer>.unmodifiable(remaining));
    });

    _selectedLayerIds.removeAll(deletableIds);
    if (_selectedLayerId != null && deletableIds.contains(_selectedLayerId)) {
      _selectedLayerId =
          _selectedLayerIds.isNotEmpty ? _selectedLayerIds.last : null;
    }
    notifyListeners();
  }

  void groupSelectedLayers() {
    final StudioProject? project = activeProject;
    if (project == null || !canGroupSelection) return;
    final Set<String> targetIds = selectedLayers
        .where((CanvasLayer l) => !l.locked)
        .map((CanvasLayer l) => l.id)
        .toSet();
    if (targetIds.length < 2) return;

    final String newGroupId = _nextId('grp');
    _mutateActiveProject((StudioProject p) {
      final List<CanvasLayer> updated = p.layers
          .map(
            (CanvasLayer l) => targetIds.contains(l.id)
                ? l.copyWith(groupId: newGroupId)
                : l,
          )
          .toList(growable: false);
      return p.copyWith(layers: List<CanvasLayer>.unmodifiable(updated));
    });
  }

  void ungroupSelectedLayers() {
    final StudioProject? project = activeProject;
    if (project == null || !canUngroupSelection) return;
    final Set<String> targetIds = selectedLayers
        .where(
          (CanvasLayer l) =>
              !l.locked && l.groupId != null && l.groupId!.isNotEmpty,
        )
        .map((CanvasLayer l) => l.id)
        .toSet();
    if (targetIds.isEmpty) return;

    _mutateActiveProject((StudioProject p) {
      final List<CanvasLayer> updated = p.layers
          .map(
            (CanvasLayer l) => targetIds.contains(l.id)
                ? l.copyWith(clearGroupId: true)
                : l,
          )
          .toList(growable: false);
      return p.copyWith(layers: List<CanvasLayer>.unmodifiable(updated));
    });
  }

  /// Captures a single pre-gesture snapshot for continuous multi-frame transforms.
  /// Pair with `recordUndo: false` calls (or slider edits) and finish with
  /// [endTransformGesture].
  void beginTransformGesture() {
    final StudioProject? current = activeProject;
    if (current == null) return;
    _activeGestureSnapshot ??= current;
  }

  /// Commits ONE undo entry for the gesture started by [beginTransformGesture]
  /// if the active project changed during the gesture.
  void endTransformGesture() {
    final StudioProject? snapshot = _activeGestureSnapshot;
    _activeGestureSnapshot = null;
    final StudioProject? current = activeProject;
    if (snapshot == null || current == null) return;
    if (!identical(snapshot, current) && snapshot.id == current.id) {
      _pushUndo(snapshot);
      notifyListeners();
    }
  }

  void moveSelectedLayersBy(
    double dx,
    double dy, {
    bool recordUndo = true,
  }) {
    final StudioProject? project = activeProject;
    if (project == null || _selectedLayerIds.isEmpty) return;
    if (dx == 0.0 && dy == 0.0) return;
    final bool hasUnlocked = project.layers.any(
      (CanvasLayer l) => _selectedLayerIds.contains(l.id) && !l.locked,
    );
    if (!hasUnlocked) return;

    _mutateActiveProject(
      (StudioProject p) {
        final List<CanvasLayer> updated = p.layers
            .map(
              (CanvasLayer l) => (_selectedLayerIds.contains(l.id) && !l.locked)
                  ? l.copyWith(x: l.x + dx, y: l.y + dy)
                  : l,
            )
            .toList(growable: false);
        return p.copyWith(layers: List<CanvasLayer>.unmodifiable(updated));
      },
      recordUndo: recordUndo,
    );
  }

  void resizeSelectedLayersBy({
    required double scaleX,
    required double scaleY,
    required double anchorX,
    required double anchorY,
    bool recordUndo = true,
  }) {
    final StudioProject? project = activeProject;
    if (project == null || _selectedLayerIds.isEmpty) return;
    if (scaleX <= 0.0 || scaleY <= 0.0) return;
    if (scaleX == 1.0 && scaleY == 1.0) return;
    final bool hasUnlocked = project.layers.any(
      (CanvasLayer l) => _selectedLayerIds.contains(l.id) && !l.locked,
    );
    if (!hasUnlocked) return;

    _mutateActiveProject(
      (StudioProject p) {
        final List<CanvasLayer> updated = p.layers.map((CanvasLayer l) {
          if (!_selectedLayerIds.contains(l.id) || l.locked) {
            return l;
          }
          final double effScaleX = l.aspectRatioLocked
              ? (scaleX != 1.0 && scaleY == 1.0
                  ? scaleX
                  : (scaleY != 1.0 && scaleX == 1.0
                      ? scaleY
                      : (scaleX + scaleY) / 2.0))
              : scaleX;
          final double effScaleY = l.aspectRatioLocked ? effScaleX : scaleY;
          final double nextX = anchorX + (l.x - anchorX) * effScaleX;
          final double nextY = anchorY + (l.y - anchorY) * effScaleY;
          final double nextW = (l.width * effScaleX).clamp(24.0, 4096.0);
          final double nextH = (l.height * effScaleY).clamp(24.0, 4096.0);
          final double nextFontSize = l.type == LayerType.text
              ? (l.fontSize * ((effScaleX.abs() + effScaleY.abs()) / 2.0))
                  .clamp(10.0, 240.0)
              : l.fontSize;
          return l.copyWith(
            x: nextX,
            y: nextY,
            width: nextW,
            height: nextH,
            fontSize: nextFontSize,
          );
        }).toList(growable: false);
        return p.copyWith(layers: List<CanvasLayer>.unmodifiable(updated));
      },
      recordUndo: recordUndo,
    );
  }

  void alignSelectedLayers(LayerAlignDirection direction) {
    final StudioProject? project = activeProject;
    if (project == null) return;
    final List<CanvasLayer> targets = selectedLayers
        .where((CanvasLayer l) => !l.locked)
        .toList(growable: false);
    if (targets.isEmpty) return;

    final double minX;
    final double maxX;
    final double minY;
    final double maxY;
    if (targets.length == 1) {
      minX = 0.0;
      maxX = project.width.toDouble();
      minY = 0.0;
      maxY = project.height.toDouble();
    } else {
      minX = targets.map((CanvasLayer l) => l.x).reduce(math.min);
      maxX = targets.map((CanvasLayer l) => l.x + l.width).reduce(math.max);
      minY = targets.map((CanvasLayer l) => l.y).reduce(math.min);
      maxY = targets.map((CanvasLayer l) => l.y + l.height).reduce(math.max);
    }
    final double centerX = (minX + maxX) / 2.0;
    final double centerY = (minY + maxY) / 2.0;

    final Set<String> targetIds = targets.map((CanvasLayer l) => l.id).toSet();
    bool changed = false;
    final List<CanvasLayer> updated = project.layers.map((CanvasLayer l) {
      if (!targetIds.contains(l.id)) return l;
      double nextX = l.x;
      double nextY = l.y;
      switch (direction) {
        case LayerAlignDirection.left:
          nextX = minX;
        case LayerAlignDirection.centerHorizontal:
          nextX = centerX - (l.width / 2.0);
        case LayerAlignDirection.right:
          nextX = maxX - l.width;
        case LayerAlignDirection.top:
          nextY = minY;
        case LayerAlignDirection.centerVertical:
          nextY = centerY - (l.height / 2.0);
        case LayerAlignDirection.bottom:
          nextY = maxY - l.height;
      }
      if ((nextX - l.x).abs() > 1e-9 || (nextY - l.y).abs() > 1e-9) {
        changed = true;
        return l.copyWith(x: nextX, y: nextY);
      }
      return l;
    }).toList(growable: false);

    if (!changed) return;
    _mutateActiveProject(
      (StudioProject p) => p.copyWith(
        layers: List<CanvasLayer>.unmodifiable(updated),
      ),
    );
  }

  void distributeSelectedLayers(LayerDistributeAxis axis) {
    final StudioProject? project = activeProject;
    if (project == null) return;
    final List<CanvasLayer> targets = selectedLayers
        .where((CanvasLayer l) => !l.locked)
        .toList();
    if (targets.length < 3) return;

    final Map<String, double> nextPositions = <String, double>{};
    if (axis == LayerDistributeAxis.horizontal) {
      targets.sort((CanvasLayer a, CanvasLayer b) {
        final int cmp = a.x.compareTo(b.x);
        return cmp != 0 ? cmp : a.id.compareTo(b.id);
      });
      final double start = targets.first.x;
      final double end = targets.last.x + targets.last.width;
      final double totalWidth = targets.fold<double>(
        0.0,
        (double sum, CanvasLayer l) => sum + l.width,
      );
      final double gap = (end - start - totalWidth) / (targets.length - 1);
      double cursor = targets.first.x + targets.first.width + gap;
      for (int i = 1; i < targets.length - 1; i++) {
        nextPositions[targets[i].id] = cursor;
        cursor += targets[i].width + gap;
      }
    } else {
      targets.sort((CanvasLayer a, CanvasLayer b) {
        final int cmp = a.y.compareTo(b.y);
        return cmp != 0 ? cmp : a.id.compareTo(b.id);
      });
      final double start = targets.first.y;
      final double end = targets.last.y + targets.last.height;
      final double totalHeight = targets.fold<double>(
        0.0,
        (double sum, CanvasLayer l) => sum + l.height,
      );
      final double gap = (end - start - totalHeight) / (targets.length - 1);
      double cursor = targets.first.y + targets.first.height + gap;
      for (int i = 1; i < targets.length - 1; i++) {
        nextPositions[targets[i].id] = cursor;
        cursor += targets[i].height + gap;
      }
    }

    if (nextPositions.isEmpty) return;
    _mutateActiveProject((StudioProject p) {
      final List<CanvasLayer> updated = p.layers.map((CanvasLayer l) {
        final double? pos = nextPositions[l.id];
        if (pos == null) return l;
        return axis == LayerDistributeAxis.horizontal
            ? l.copyWith(x: pos)
            : l.copyWith(y: pos);
      }).toList(growable: false);
      return p.copyWith(layers: List<CanvasLayer>.unmodifiable(updated));
    });
  }

  void setLayerGeometry(
    String layerId, {
    double? x,
    double? y,
    double? width,
    double? height,
    double? rotation,
    bool recordUndo = true,
  }) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;

    double nextW = target.width;
    double nextH = target.height;
    if (target.aspectRatioLocked && target.width > 0 && target.height > 0) {
      final double ratio = target.width / target.height;
      if (width != null && height == null) {
        nextW = width.clamp(24.0, 4096.0);
        nextH = (nextW / ratio).clamp(24.0, 4096.0);
      } else if (height != null && width == null) {
        nextH = height.clamp(24.0, 4096.0);
        nextW = (nextH * ratio).clamp(24.0, 4096.0);
      } else {
        if (width != null) nextW = width.clamp(24.0, 4096.0);
        if (height != null) nextH = height.clamp(24.0, 4096.0);
      }
    } else {
      if (width != null) nextW = width.clamp(24.0, 4096.0);
      if (height != null) nextH = height.clamp(24.0, 4096.0);
    }

    final double nextRotation = rotation != null
        ? (((rotation % 360.0) + 360.0) % 360.0)
        : target.rotation;

    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(
        x: x ?? l.x,
        y: y ?? l.y,
        width: nextW,
        height: nextH,
        rotation: nextRotation,
      ),
      recordUndo: recordUndo,
    );
  }

  void toggleLayerAspectRatioLock(String layerId) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(aspectRatioLocked: !l.aspectRatioLocked),
    );
  }

  void setLayerOpacity(
    String layerId,
    double opacity, {
    bool recordUndo = true,
  }) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;
    final double clamped = opacity.clamp(0.0, 1.0);
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(opacity: clamped),
      recordUndo: recordUndo,
    );
  }

  void flipSelectedLayersHorizontal() {
    final StudioProject? project = activeProject;
    if (project == null || _selectedLayerIds.isEmpty) return;
    final bool hasUnlocked = project.layers.any(
      (CanvasLayer l) => _selectedLayerIds.contains(l.id) && !l.locked,
    );
    if (!hasUnlocked) return;

    _mutateActiveProject((StudioProject p) {
      final List<CanvasLayer> updated = p.layers
          .map(
            (CanvasLayer l) => (_selectedLayerIds.contains(l.id) && !l.locked)
                ? l.copyWith(flipHorizontal: !l.flipHorizontal)
                : l,
          )
          .toList(growable: false);
      return p.copyWith(layers: List<CanvasLayer>.unmodifiable(updated));
    });
  }

  void flipSelectedLayersVertical() {
    final StudioProject? project = activeProject;
    if (project == null || _selectedLayerIds.isEmpty) return;
    final bool hasUnlocked = project.layers.any(
      (CanvasLayer l) => _selectedLayerIds.contains(l.id) && !l.locked,
    );
    if (!hasUnlocked) return;

    _mutateActiveProject((StudioProject p) {
      final List<CanvasLayer> updated = p.layers
          .map(
            (CanvasLayer l) => (_selectedLayerIds.contains(l.id) && !l.locked)
                ? l.copyWith(flipVertical: !l.flipVertical)
                : l,
          )
          .toList(growable: false);
      return p.copyWith(layers: List<CanvasLayer>.unmodifiable(updated));
    });
  }

  void nudgeSelectedLayers(double dx, double dy) {
    moveSelectedLayersBy(dx, dy, recordUndo: true);
  }

  void updateLayerTextStyle(
    String layerId, {
    String? fontFamily,
    double? fontSize,
    FontWeight? fontWeight,
    bool? isItalic,
    bool? isUnderline,
    LayerTextAlign? textAlign,
    double? lineHeight,
    double? letterSpacing,
    Color? color,
  }) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked || target.type != LayerType.text) {
      return;
    }
    final String? cleanFamily =
        fontFamily != null && fontFamily.trim().isNotEmpty
            ? fontFamily.trim()
            : null;
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(
        fontFamily: cleanFamily ?? l.fontFamily,
        fontSize: fontSize?.clamp(8.0, 320.0) ?? l.fontSize,
        fontWeight: fontWeight ?? l.fontWeight,
        isItalic: isItalic ?? l.isItalic,
        isUnderline: isUnderline ?? l.isUnderline,
        textAlign: textAlign ?? l.textAlign,
        lineHeight: lineHeight?.clamp(0.8, 3.0) ?? l.lineHeight,
        letterSpacing: letterSpacing?.clamp(-8.0, 40.0) ?? l.letterSpacing,
        fillColor: color ?? l.fillColor,
      ),
    );
  }

  void updateLayerShapeStyle(
    String layerId, {
    Color? fillColor,
    Color? strokeColor,
    double? strokeWidth,
    double? cornerRadius,
    ShapeKind? shapeKind,
  }) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked || target.type != LayerType.shape) {
      return;
    }
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(
        fillColor: fillColor ?? l.fillColor,
        strokeColor: strokeColor ?? l.strokeColor,
        strokeWidth: strokeWidth?.clamp(0.0, 64.0) ?? l.strokeWidth,
        cornerRadius: cornerRadius?.clamp(0.0, 512.0) ?? l.cornerRadius,
        shapeKind: shapeKind ?? l.shapeKind,
      ),
    );
  }

  void setLayerImageCrop(
    String layerId, {
    double? left,
    double? top,
    double? right,
    double? bottom,
    bool recordUndo = true,
  }) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked || target.type != LayerType.image) {
      return;
    }

    double nextLeft = (left ?? target.cropLeft).clamp(0.0, 0.9);
    double nextRight = (right ?? target.cropRight).clamp(0.0, 0.9);
    if (nextLeft + nextRight > 0.9) {
      if (left != null && right == null) {
        nextLeft = (0.9 - nextRight).clamp(0.0, 0.9);
      } else if (right != null && left == null) {
        nextRight = (0.9 - nextLeft).clamp(0.0, 0.9);
      } else {
        final double scale = 0.9 / (nextLeft + nextRight);
        nextLeft *= scale;
        nextRight *= scale;
      }
    }

    double nextTop = (top ?? target.cropTop).clamp(0.0, 0.9);
    double nextBottom = (bottom ?? target.cropBottom).clamp(0.0, 0.9);
    if (nextTop + nextBottom > 0.9) {
      if (top != null && bottom == null) {
        nextTop = (0.9 - nextBottom).clamp(0.0, 0.9);
      } else if (bottom != null && top == null) {
        nextBottom = (0.9 - nextTop).clamp(0.0, 0.9);
      } else {
        final double scale = 0.9 / (nextTop + nextBottom);
        nextTop *= scale;
        nextBottom *= scale;
      }
    }

    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(
        cropLeft: nextLeft,
        cropTop: nextTop,
        cropRight: nextRight,
        cropBottom: nextBottom,
      ),
      recordUndo: recordUndo,
    );
  }

  void resetLayerImageCrop(String layerId) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked || target.type != LayerType.image) {
      return;
    }
    if (!target.hasCrop) return;
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(
        cropLeft: 0.0,
        cropTop: 0.0,
        cropRight: 0.0,
        cropBottom: 0.0,
      ),
    );
  }

  bool replaceLayerImageBytes(String layerId, Uint8List pngBytes) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked || target.type != LayerType.image) {
      return false;
    }
    if (!_isValidLocalPng(pngBytes)) {
      return false;
    }
    final Uint8List safeBytes = Uint8List.fromList(pngBytes);
    final String encoded = base64Encode(safeBytes);
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(
        imagePngBase64: encoded,
        imageBytes: safeBytes,
      ),
    );
    return true;
  }

  bool addLocalImageLayer(
    Uint8List pngBytes, {
    String name = 'Uploaded Image',
  }) {
    final StudioProject? project = activeProject;
    if (project == null) return false;
    if (!_isValidLocalPng(pngBytes)) {
      return false;
    }
    final Uint8List safeBytes = Uint8List.fromList(pngBytes);
    final String encoded = base64Encode(safeBytes);
    final String id = _nextId('img');
    final double w = (project.width * 0.5).clamp(180.0, 720.0);
    final double h = (project.height * 0.5).clamp(180.0, 720.0);
    final String trimmedName =
        name.trim().isEmpty ? 'Uploaded Image' : name.trim();
    final CanvasLayer layer = CanvasLayer(
      id: id,
      name: trimmedName,
      type: LayerType.image,
      x: (project.width - w) / 2.0,
      y: (project.height - h) / 2.0,
      width: w,
      height: h,
      imagePngBase64: encoded,
      imageBytes: safeBytes,
    );
    _mutateActiveProject(
      (StudioProject p) => p.copyWith(
        layers: List<CanvasLayer>.unmodifiable(
          <CanvasLayer>[...p.layers, layer],
        ),
      ),
    );
    _selectedLayerIds
      ..clear()
      ..add(id);
    _selectedLayerId = id;
    notifyListeners();
    return true;
  }

  CanvasLayer? _findActiveLayer(String layerId) {
    final StudioProject? project = activeProject;
    if (project == null) return null;
    for (final CanvasLayer l in project.layers) {
      if (l.id == layerId) return l;
    }
    return null;
  }

  static bool _isValidLocalPng(Uint8List bytes) {
    if (bytes.length < 8 || bytes.length > _maxLocalPngBytes) {
      return false;
    }
    return bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47 &&
        bytes[4] == 0x0D &&
        bytes[5] == 0x0A &&
        bytes[6] == 0x1A &&
        bytes[7] == 0x0A;
  }

  void renameActiveProject(String newTitle) {
    final String trimmed = newTitle.trim();
    if (trimmed.isEmpty) return;
    _mutateActiveProject(
      (StudioProject p) => p.copyWith(title: trimmed),
    );
  }

  void setCanvasBackgroundColor(Color color) {
    _mutateActiveProject(
      (StudioProject p) => p.copyWith(backgroundColor: color),
    );
  }

  void setActiveProjectBackgroundColor(Color color) {
    final StudioProject? current = activeProject;
    if (current == null || current.backgroundColor == color) return;
    _mutateActiveProject(
      (StudioProject p) => p.copyWith(backgroundColor: color),
    );
  }

  void updateLayerEffects(String layerId, LayerEffects effects) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;
    if (target.effects == effects) return;
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(effects: effects),
    );
  }

  void setLayerFilterPreset(
    String layerId,
    LayerFilterPreset preset, {
    double? strength,
  }) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;
    final LayerEffects next = target.effects.copyWith(
      preset: preset,
      presetStrength: strength ?? target.effects.presetStrength,
    );
    if (target.effects == next) return;
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(effects: next),
    );
  }

  void updateLayerAdjustments(String layerId, LayerAdjustments adjustments) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;
    if (target.effects.adjustments == adjustments) return;
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(
        effects: l.effects.copyWith(adjustments: adjustments),
      ),
    );
  }

  void updateLayerShadow(String layerId, LayerShadow shadow) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;
    if (target.effects.shadow == shadow) return;
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(
        effects: l.effects.copyWith(shadow: shadow),
      ),
    );
  }

  void updateLayerGlow(String layerId, LayerGlow glow) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;
    if (target.effects.glow == glow) return;
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(
        effects: l.effects.copyWith(glow: glow),
      ),
    );
  }

  void updateLayerTextEffect(String layerId, LayerTextEffect textEffect) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;
    if (target.effects.textEffect == textEffect) return;
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(
        effects: l.effects.copyWith(textEffect: textEffect),
      ),
    );
  }

  void setLayerBlendMode(String layerId, LayerBlendMode blendMode) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;
    if (target.effects.blendMode == blendMode) return;
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(
        effects: l.effects.copyWith(blendMode: blendMode),
      ),
    );
  }

  void updateLayerShapeGradient(String layerId, ShapeGradientFill gradient) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;
    if (target.effects.shapeGradient == gradient) return;
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(
        effects: l.effects.copyWith(shapeGradient: gradient),
      ),
    );
  }

  void resetLayerEffects(String layerId) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;
    if (target.effects == LayerEffects.none) return;
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(effects: LayerEffects.none),
    );
  }

  void resetLayerAdjustments(String layerId) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;
    if (target.effects.adjustments == LayerAdjustments.none) return;
    _updateLayer(
      layerId,
      (CanvasLayer l) => l.copyWith(
        effects: l.effects.copyWith(adjustments: LayerAdjustments.none),
      ),
    );
  }

  void copySelectedLayerStyle() {
    final CanvasLayer? source = selectedLayer;
    if (source == null) return;
    _styleClipboard = LayerStyleClipboard(
      sourceType: source.type,
      effects: source.effects,
      opacity: source.opacity,
      fillColor: source.fillColor,
      strokeColor: source.strokeColor,
      strokeWidth: source.strokeWidth,
      cornerRadius: source.cornerRadius,
      fontFamily: source.fontFamily,
      fontSize: source.fontSize,
      fontWeight: source.fontWeight,
      isItalic: source.isItalic,
      isUnderline: source.isUnderline,
      lineHeight: source.lineHeight,
      letterSpacing: source.letterSpacing,
      textAlign: source.textAlign,
    );
    notifyListeners();
  }

  bool pasteStyleToSelectedLayers() {
    final StudioProject? project = activeProject;
    final LayerStyleClipboard? clip = _styleClipboard;
    if (project == null || clip == null || _selectedLayerIds.isEmpty) {
      return false;
    }

    final bool hasUnlocked = project.layers.any(
      (CanvasLayer l) => _selectedLayerIds.contains(l.id) && !l.locked,
    );
    if (!hasUnlocked) {
      return false;
    }

    _mutateActiveProject((StudioProject p) {
      final List<CanvasLayer> updated = p.layers.map((CanvasLayer l) {
        if (!_selectedLayerIds.contains(l.id) || l.locked) {
          return l;
        }
        final LayerEffects mergedEffects = LayerEffects(
          preset: clip.effects.preset,
          presetStrength: clip.effects.presetStrength,
          duotoneDark: clip.effects.duotoneDark,
          duotoneLight: clip.effects.duotoneLight,
          adjustments: clip.effects.adjustments,
          shadow: clip.effects.shadow,
          glow: clip.effects.glow,
          textEffect: (l.type == LayerType.text &&
                  clip.sourceType == LayerType.text)
              ? clip.effects.textEffect
              : l.effects.textEffect,
          blendMode: clip.effects.blendMode,
          shapeGradient: (l.type == LayerType.shape &&
                  clip.sourceType == LayerType.shape)
              ? clip.effects.shapeGradient
              : l.effects.shapeGradient,
        );

        if (l.type == LayerType.shape && clip.sourceType == LayerType.shape) {
          return l.copyWith(
            opacity: clip.opacity,
            fillColor: clip.fillColor,
            strokeColor: clip.strokeColor,
            strokeWidth: clip.strokeWidth,
            cornerRadius: clip.cornerRadius,
            effects: mergedEffects,
          );
        }
        if (l.type == LayerType.text && clip.sourceType == LayerType.text) {
          return l.copyWith(
            opacity: clip.opacity,
            fillColor: clip.fillColor,
            fontFamily: clip.fontFamily,
            fontSize: clip.fontSize,
            fontWeight: clip.fontWeight,
            isItalic: clip.isItalic,
            isUnderline: clip.isUnderline,
            lineHeight: clip.lineHeight,
            letterSpacing: clip.letterSpacing,
            textAlign: clip.textAlign,
            effects: mergedEffects,
          );
        }
        return l.copyWith(
          opacity: clip.opacity,
          effects: mergedEffects,
        );
      }).toList(growable: false);
      return p.copyWith(layers: List<CanvasLayer>.unmodifiable(updated));
    });
    return true;
  }

  void addTextLayer({
    String text = 'New Editable Text',
    Color? color,
  }) {
    final StudioProject? project = activeProject;
    if (project == null) return;
    final String id = _nextId('text');
    final double w = (project.width * 0.55).clamp(240.0, 760.0);
    const double h = 110.0;
    final CanvasLayer layer = CanvasLayer(
      id: id,
      name: 'Text ${project.layers.length + 1}',
      type: LayerType.text,
      x: (project.width - w) / 2.0,
      y: (project.height - h) / 2.0,
      width: w,
      height: h,
      text: text,
      fontSize: 56.0,
      fontWeight: FontWeight.w700,
      fillColor: color ?? _contrastingInkFor(project.backgroundColor),
    );
    _mutateActiveProject(
      (StudioProject p) => p.copyWith(
        layers: <CanvasLayer>[...p.layers, layer],
      ),
    );
    _selectedLayerIds
      ..clear()
      ..add(id);
    _selectedLayerId = id;
    notifyListeners();
  }

  void addShapeLayer(ShapeKind kind) {
    final StudioProject? project = activeProject;
    if (project == null) return;
    final String id = _nextId('shape');
    final double size = (project.width * 0.34).clamp(180.0, 420.0);
    final double width = kind == ShapeKind.pillBadge ? size * 1.15 : size;
    final double height = kind == ShapeKind.pillBadge ? 92.0 : size;
    final String label = switch (kind) {
      ShapeKind.rectangle => 'Rectangle',
      ShapeKind.roundedCard => 'Rounded Card',
      ShapeKind.circle => 'Circle',
      ShapeKind.pillBadge => 'Pill Badge',
    };
    final CanvasLayer layer = CanvasLayer(
      id: id,
      name: '$label ${project.layers.length + 1}',
      type: LayerType.shape,
      shapeKind: kind,
      x: (project.width - width) / 2.0,
      y: (project.height - height) / 2.0,
      width: width,
      height: height,
      cornerRadius: kind == ShapeKind.roundedCard ? 32.0 : 0.0,
      fillColor: kind == ShapeKind.circle
          ? const Color(0xFF4F46E5)
          : const Color(0xFFF5B800),
      strokeColor: const Color(0xFF111827),
      strokeWidth: 4.0,
    );
    _mutateActiveProject(
      (StudioProject p) => p.copyWith(
        layers: <CanvasLayer>[...p.layers, layer],
      ),
    );
    _selectedLayerIds
      ..clear()
      ..add(id);
    _selectedLayerId = id;
    notifyListeners();
  }

  /// Captures a single undo checkpoint before a continuous drag/resize gesture.
  void beginGestureEdit() {
    final StudioProject? current = activeProject;
    if (current == null) return;
    _pushUndo(current);
  }

  void moveLayer(
    String layerId,
    double dx,
    double dy, {
    bool recordUndo = true,
  }) {
    _updateLayer(
      layerId,
      (CanvasLayer layer) => layer.locked
          ? layer
          : layer.copyWith(x: layer.x + dx, y: layer.y + dy),
      recordUndo: recordUndo,
    );
  }

  void resizeLayer(
    String layerId, {
    required double width,
    required double height,
    bool recordUndo = true,
  }) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;

    double nextW = width.clamp(48.0, 2400.0);
    double nextH = height.clamp(32.0, 2400.0);
    if (target.aspectRatioLocked && target.width > 0 && target.height > 0) {
      final double aspect = target.width / target.height;
      final double dw = (width - target.width).abs();
      final double dh = (height - target.height).abs();
      if (dw >= dh) {
        nextW = width.clamp(48.0, 2400.0);
        nextH = (nextW / aspect).clamp(32.0, 2400.0);
        nextW = (nextH * aspect).clamp(48.0, 2400.0);
      } else {
        nextH = height.clamp(32.0, 2400.0);
        nextW = (nextH * aspect).clamp(48.0, 2400.0);
        nextH = (nextW / aspect).clamp(32.0, 2400.0);
      }
    }

    _updateLayer(
      layerId,
      (CanvasLayer layer) => layer.copyWith(
        width: nextW,
        height: nextH,
      ),
      recordUndo: recordUndo,
    );
  }

  void rotateLayer(
    String layerId,
    double rotationDegrees, {
    bool recordUndo = true,
  }) {
    final double normalized = ((rotationDegrees % 360) + 360) % 360;
    _updateLayer(
      layerId,
      (CanvasLayer layer) =>
          layer.locked ? layer : layer.copyWith(rotation: normalized),
      recordUndo: recordUndo,
    );
  }

  void updateLayerFill(String layerId, Color color) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;
    _updateLayer(
      layerId,
      (CanvasLayer layer) => layer.copyWith(fillColor: color),
    );
  }

  void updateLayerStroke(
    String layerId, {
    Color? strokeColor,
    double? strokeWidth,
  }) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;
    _updateLayer(
      layerId,
      (CanvasLayer layer) => layer.copyWith(
        strokeColor: strokeColor ?? layer.strokeColor,
        strokeWidth: strokeWidth ?? layer.strokeWidth,
      ),
    );
  }

  void updateTextLayer(
    String layerId, {
    String? text,
    double? fontSize,
    LayerTextAlign? textAlign,
    FontWeight? fontWeight,
  }) {
    final CanvasLayer? target = _findActiveLayer(layerId);
    if (target == null || target.locked) return;
    _updateLayer(
      layerId,
      (CanvasLayer layer) => layer.copyWith(
        text: text ?? layer.text,
        fontSize: fontSize?.clamp(14.0, 220.0) ?? layer.fontSize,
        textAlign: textAlign ?? layer.textAlign,
        fontWeight: fontWeight ?? layer.fontWeight,
      ),
    );
  }

  void toggleLayerVisibility(String layerId) {
    _updateLayer(
      layerId,
      (CanvasLayer layer) => layer.copyWith(visible: !layer.visible),
    );
  }

  void toggleLayerLock(String layerId) {
    _updateLayer(
      layerId,
      (CanvasLayer layer) => layer.copyWith(locked: !layer.locked),
    );
  }

  /// Moves a layer up (toward front, higher index) or down (toward back, lower index).
  void reorderLayer(String layerId, {required bool moveUp}) {
    final StudioProject? project = activeProject;
    if (project == null) return;
    final int idx = project.layers.indexWhere((CanvasLayer l) => l.id == layerId);
    if (idx == -1) return;
    if (project.layers[idx].locked) return;
    final int targetIdx = moveUp ? idx + 1 : idx - 1;
    if (targetIdx < 0 || targetIdx >= project.layers.length) return;

    _mutateActiveProject((StudioProject p) {
      final List<CanvasLayer> updated = List<CanvasLayer>.from(p.layers);
      final CanvasLayer item = updated.removeAt(idx);
      updated.insert(targetIdx, item);
      return p.copyWith(layers: updated);
    });
  }

  void deleteLayer(String layerId) {
    final StudioProject? project = activeProject;
    if (project == null) return;
    final int idx = project.layers.indexWhere((CanvasLayer l) => l.id == layerId);
    if (idx == -1) return;
    if (project.layers[idx].locked) return;

    _mutateActiveProject((StudioProject p) {
      final List<CanvasLayer> updated =
          p.layers.where((CanvasLayer l) => l.id != layerId).toList();
      return p.copyWith(layers: updated);
    });

    _selectedLayerIds.remove(layerId);
    if (_selectedLayerId == layerId) {
      final StudioProject? refreshed = activeProject;
      _selectedLayerId = refreshed != null && refreshed.layers.isNotEmpty
          ? refreshed.layers.last.id
          : null;
      if (_selectedLayerId != null) {
        _selectedLayerIds.add(_selectedLayerId!);
      }
      notifyListeners();
    }
  }

  void undo() {
    if (_undoStack.isEmpty || _activeProjectId == null) return;
    _activeGestureSnapshot = null;
    final StudioProject? current = activeProject;
    if (current != null) {
      _redoStack.add(current);
    }
    final StudioProject previous = _undoStack.removeLast();
    _replaceActiveProject(previous);
    _reconcileSelection(previous);
    notifyListeners();
  }

  void redo() {
    if (_redoStack.isEmpty || _activeProjectId == null) return;
    _activeGestureSnapshot = null;
    final StudioProject? current = activeProject;
    if (current != null) {
      _undoStack.add(current);
    }
    final StudioProject next = _redoStack.removeLast();
    _replaceActiveProject(next);
    _reconcileSelection(next);
    notifyListeners();
  }

  /// Splits the currently selected unlocked PNG image layer locally into
  /// tightly-bounded connected components (0 credits, 0 network, 1 undo step).
  Future<RasterSplitResult> splitSelectedImageLayerAuto({
    int maxParts = RasterLayerSplitter.maxExtractedLayers,
  }) async {
    if (_isDisposed) {
      return const RasterSplitResult(
        outcome: SplitOutcome.invalidImage,
        parts: <ExtractedRasterPart>[],
        sourceWidth: 0,
        sourceHeight: 0,
        message: 'Studio session is no longer active.',
      );
    }

    final StudioProject? project = activeProject;
    final CanvasLayer? sourceLayer = selectedLayer;
    if (project == null ||
        _selectedLayerIds.length != 1 ||
        sourceLayer == null ||
        sourceLayer.type != LayerType.image) {
      return const RasterSplitResult(
        outcome: SplitOutcome.invalidImage,
        parts: <ExtractedRasterPart>[],
        sourceWidth: 0,
        sourceHeight: 0,
        message: 'Select a single PNG image layer to separate objects.',
      );
    }
    if (sourceLayer.locked) {
      return const RasterSplitResult(
        outcome: SplitOutcome.invalidImage,
        parts: <ExtractedRasterPart>[],
        sourceWidth: 0,
        sourceHeight: 0,
        message: 'Unlock this layer before separating objects.',
      );
    }
    if (isLayerEditInFlightForLayer(project.id, sourceLayer.id)) {
      return const RasterSplitResult(
        outcome: SplitOutcome.invalidImage,
        parts: <ExtractedRasterPart>[],
        sourceWidth: 0,
        sourceHeight: 0,
        message:
            'Wait for the active AI layer edit on this layer to finish before splitting.',
      );
    }

    if (sourceLayer.hasCrop) {
      return const RasterSplitResult(
        outcome: SplitOutcome.invalidImage,
        parts: <ExtractedRasterPart>[],
        sourceWidth: 0,
        sourceHeight: 0,
        message:
            'Reset crop on this layer before splitting so hidden edges are not exposed.',
      );
    }

    final Uint8List? pngBytes = _resolveImageLayerPngBytes(sourceLayer);
    if (pngBytes == null) {
      return const RasterSplitResult(
        outcome: SplitOutcome.invalidImage,
        parts: <ExtractedRasterPart>[],
        sourceWidth: 0,
        sourceHeight: 0,
        message:
            'Only PNG image layers can be separated locally. This layer does not contain valid PNG data.',
      );
    }

    final int requestEpoch = _jobsSessionEpoch;
    final String targetProjectId = project.id;
    final String targetLayerId = sourceLayer.id;
    final String? expectedImagePngBase64 = sourceLayer.imagePngBase64;
    final double expectedX = sourceLayer.x;
    final double expectedY = sourceLayer.y;
    final double expectedWidth = sourceLayer.width;
    final double expectedHeight = sourceLayer.height;
    final double expectedRotation = sourceLayer.rotation;
    final bool expectedHasCrop = sourceLayer.hasCrop;

    final RasterSplitResult result =
        await RasterLayerSplitter.splitDisconnectedAsync(
      pngBytes,
      maxParts: maxParts,
      baseName: sourceLayer.name,
    );

    if (_isDisposed || _jobsSessionEpoch != requestEpoch) {
      return const RasterSplitResult(
        outcome: SplitOutcome.invalidImage,
        parts: <ExtractedRasterPart>[],
        sourceWidth: 0,
        sourceHeight: 0,
        message: 'Studio session changed before object separation finished.',
      );
    }
    if (!result.didSplit) {
      return result;
    }

    // Re-verify active project and target layer identity/geometry after async extraction.
    final StudioProject? currentProject = activeProject;
    if (currentProject == null || currentProject.id != targetProjectId) {
      return const RasterSplitResult(
        outcome: SplitOutcome.invalidImage,
        parts: <ExtractedRasterPart>[],
        sourceWidth: 0,
        sourceHeight: 0,
        message: 'Active project changed before object separation finished.',
      );
    }

    final int layerIdx = currentProject.layers.indexWhere(
      (CanvasLayer l) => l.id == targetLayerId,
    );
    if (layerIdx == -1) {
      return const RasterSplitResult(
        outcome: SplitOutcome.invalidImage,
        parts: <ExtractedRasterPart>[],
        sourceWidth: 0,
        sourceHeight: 0,
        message: 'Target layer was removed before object separation finished.',
      );
    }

    final CanvasLayer currentLayer = currentProject.layers[layerIdx];
    if (currentLayer.type != LayerType.image ||
        currentLayer.locked ||
        currentLayer.hasCrop ||
        currentLayer.hasCrop != expectedHasCrop ||
        currentLayer.imagePngBase64 != expectedImagePngBase64 ||
        currentLayer.x != expectedX ||
        currentLayer.y != expectedY ||
        currentLayer.width != expectedWidth ||
        currentLayer.height != expectedHeight ||
        currentLayer.rotation != expectedRotation ||
        isLayerEditInFlightForLayer(targetProjectId, targetLayerId)) {
      return const RasterSplitResult(
        outcome: SplitOutcome.invalidImage,
        parts: <ExtractedRasterPart>[],
        sourceWidth: 0,
        sourceHeight: 0,
        message:
            'Target layer changed, became locked, or is busy before object separation finished.',
      );
    }

    final Set<String> usedIds = _collectAllUsedLayerIds(currentProject);
    final List<CanvasLayer> extractedLayers = <CanvasLayer>[];
    for (int idx = 0; idx < result.parts.length; idx++) {
      final ExtractedRasterPart part = result.parts[idx];
      final String partId = _allocateDeterministicId(
        '${currentLayer.id}-part-${idx + 1}',
        usedIds,
      );
      extractedLayers.add(
        _buildExtractedPartLayer(
          currentLayer,
          part,
          id: partId,
          fallbackName: '${currentLayer.name} ${idx + 1}',
        ),
      );
    }

    _mutateActiveProject((StudioProject p) {
      final int idx = p.layers.indexWhere(
        (CanvasLayer l) => l.id == targetLayerId,
      );
      if (idx == -1) return p;
      final List<CanvasLayer> updated = List<CanvasLayer>.from(p.layers);
      updated.replaceRange(idx, idx + 1, extractedLayers);
      return p.copyWith(layers: List<CanvasLayer>.unmodifiable(updated));
    });

    _selectedLayerIds
      ..clear()
      ..addAll(extractedLayers.map((CanvasLayer l) => l.id));
    _selectedLayerId = extractedLayers.last.id;
    _safeNotifyListeners();
    return result;
  }

  /// Lifts a rectangular region out of the selected unlocked PNG image layer
  /// locally (0 credits, 0 network, 1 undo step), placing the lifted cutout
  /// cleanly above any remainder and selecting the lifted layer for dragging.
  Future<ManualCutoutResult> cutoutSelectedImageLayerRect(
    Rect normalizedRect,
  ) {
    return _cutoutSelectedImageLayer(
      runCutout: (Uint8List bytes, String layerName) {
        return RasterLayerSplitter.cutoutRectAsync(
          bytes,
          normalizedRect,
          liftedName: '$layerName Cutout',
          remainderName: layerName,
        );
      },
    );
  }

  /// Lifts a freehand lasso polygon out of the selected unlocked PNG image
  /// layer locally (0 credits, 0 network, 1 undo step), placing the lifted
  /// cutout cleanly above any remainder and selecting the lifted layer.
  Future<ManualCutoutResult> cutoutSelectedImageLayerLasso(
    List<Offset> normalizedPolygon,
  ) {
    return _cutoutSelectedImageLayer(
      runCutout: (Uint8List bytes, String layerName) {
        return RasterLayerSplitter.cutoutLassoAsync(
          bytes,
          normalizedPolygon,
          liftedName: '$layerName Cutout',
          remainderName: layerName,
        );
      },
    );
  }

  Future<ManualCutoutResult> _cutoutSelectedImageLayer({
    required Future<ManualCutoutResult> Function(
      Uint8List pngBytes,
      String layerName,
    ) runCutout,
  }) async {
    if (_isDisposed) {
      return const ManualCutoutResult(
        outcome: SplitOutcome.invalidImage,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: 0,
        sourceHeight: 0,
        message: 'Studio session is no longer active.',
      );
    }

    final StudioProject? project = activeProject;
    final CanvasLayer? sourceLayer = selectedLayer;
    if (project == null ||
        _selectedLayerIds.length != 1 ||
        sourceLayer == null ||
        sourceLayer.type != LayerType.image) {
      return const ManualCutoutResult(
        outcome: SplitOutcome.invalidImage,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: 0,
        sourceHeight: 0,
        message: 'Select a single PNG image layer to lift a cutout.',
      );
    }
    if (sourceLayer.locked) {
      return const ManualCutoutResult(
        outcome: SplitOutcome.invalidImage,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: 0,
        sourceHeight: 0,
        message: 'Unlock this layer before lifting a cutout.',
      );
    }
    if (isLayerEditInFlightForLayer(project.id, sourceLayer.id)) {
      return const ManualCutoutResult(
        outcome: SplitOutcome.invalidImage,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: 0,
        sourceHeight: 0,
        message:
            'Wait for the active AI layer edit on this layer to finish before cutting out.',
      );
    }

    if (sourceLayer.hasCrop) {
      return const ManualCutoutResult(
        outcome: SplitOutcome.invalidImage,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: 0,
        sourceHeight: 0,
        message:
            'Reset crop on this layer before splitting so hidden edges are not exposed.',
      );
    }

    final Uint8List? pngBytes = _resolveImageLayerPngBytes(sourceLayer);
    if (pngBytes == null) {
      return const ManualCutoutResult(
        outcome: SplitOutcome.invalidImage,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: 0,
        sourceHeight: 0,
        message:
            'Only PNG image layers can be cut out locally. This layer does not contain valid PNG data.',
      );
    }

    final int requestEpoch = _jobsSessionEpoch;
    final String targetProjectId = project.id;
    final String targetLayerId = sourceLayer.id;
    final String? expectedImagePngBase64 = sourceLayer.imagePngBase64;
    final double expectedX = sourceLayer.x;
    final double expectedY = sourceLayer.y;
    final double expectedWidth = sourceLayer.width;
    final double expectedHeight = sourceLayer.height;
    final double expectedRotation = sourceLayer.rotation;
    final bool expectedHasCrop = sourceLayer.hasCrop;

    final ManualCutoutResult result = await runCutout(
      pngBytes,
      sourceLayer.name,
    );

    if (_isDisposed || _jobsSessionEpoch != requestEpoch) {
      return const ManualCutoutResult(
        outcome: SplitOutcome.invalidImage,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: 0,
        sourceHeight: 0,
        message: 'Studio session changed before cutout finished.',
      );
    }
    if (!result.didCutout || result.liftedPart == null) {
      return result;
    }

    // Re-verify active project and target layer identity/geometry after async cutout.
    final StudioProject? currentProject = activeProject;
    if (currentProject == null || currentProject.id != targetProjectId) {
      return const ManualCutoutResult(
        outcome: SplitOutcome.invalidImage,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: 0,
        sourceHeight: 0,
        message: 'Active project changed before cutout finished.',
      );
    }

    final int layerIdx = currentProject.layers.indexWhere(
      (CanvasLayer l) => l.id == targetLayerId,
    );
    if (layerIdx == -1) {
      return const ManualCutoutResult(
        outcome: SplitOutcome.invalidImage,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: 0,
        sourceHeight: 0,
        message: 'Target layer was removed before cutout finished.',
      );
    }

    final CanvasLayer currentLayer = currentProject.layers[layerIdx];
    if (currentLayer.type != LayerType.image ||
        currentLayer.locked ||
        currentLayer.hasCrop ||
        currentLayer.hasCrop != expectedHasCrop ||
        currentLayer.imagePngBase64 != expectedImagePngBase64 ||
        currentLayer.x != expectedX ||
        currentLayer.y != expectedY ||
        currentLayer.width != expectedWidth ||
        currentLayer.height != expectedHeight ||
        currentLayer.rotation != expectedRotation ||
        isLayerEditInFlightForLayer(targetProjectId, targetLayerId)) {
      return const ManualCutoutResult(
        outcome: SplitOutcome.invalidImage,
        liftedPart: null,
        remainderPart: null,
        sourceWidth: 0,
        sourceHeight: 0,
        message:
            'Target layer changed, became locked, or is busy before cutout finished.',
      );
    }

    final Set<String> usedIds = _collectAllUsedLayerIds(currentProject);
    final List<CanvasLayer> replacement = <CanvasLayer>[];
    final ExtractedRasterPart? remainder = result.remainderPart;
    if (remainder != null) {
      final String remainderId = _allocateDeterministicId(
        '${currentLayer.id}-remainder',
        usedIds,
      );
      replacement.add(
        _buildExtractedPartLayer(
          currentLayer,
          remainder,
          id: remainderId,
          fallbackName: currentLayer.name,
        ),
      );
    }

    final String liftedId = _allocateDeterministicId(
      '${currentLayer.id}-cutout',
      usedIds,
    );
    final CanvasLayer liftedLayer = _buildExtractedPartLayer(
      currentLayer,
      result.liftedPart!,
      id: liftedId,
      fallbackName: '${currentLayer.name} Cutout',
    );
    replacement.add(liftedLayer);

    _mutateActiveProject((StudioProject p) {
      final int idx = p.layers.indexWhere(
        (CanvasLayer l) => l.id == targetLayerId,
      );
      if (idx == -1) return p;
      final List<CanvasLayer> updated = List<CanvasLayer>.from(p.layers);
      updated.replaceRange(idx, idx + 1, replacement);
      return p.copyWith(layers: List<CanvasLayer>.unmodifiable(updated));
    });

    _selectedLayerIds
      ..clear()
      ..add(liftedLayer.id);
    _selectedLayerId = liftedLayer.id;
    _safeNotifyListeners();
    return result;
  }

  /// Splits the selected unlocked multiline text layer on newlines (ignoring
  /// blank lines; requires >= 2 non-empty lines) into separate live text
  /// layers stacked vertically using `fontSize * lineHeight` in 1 undo step.
  bool splitSelectedMultilineTextLayer() {
    if (_isDisposed || !canSplitSelectedTextLines) return false;
    final StudioProject? project = activeProject;
    final CanvasLayer? source = selectedLayer;
    if (project == null ||
        source == null ||
        source.locked ||
        source.type != LayerType.text) {
      return false;
    }

    final List<String> lines = _extractNonEmptyTextLines(source.text);
    if (lines.length < 2) return false;

    final int layerIdx = project.layers.indexWhere(
      (CanvasLayer l) => l.id == source.id,
    );
    if (layerIdx == -1) return false;

    final double stepY = (source.fontSize * source.lineHeight).clamp(16.0, 600.0);
    final double lineBoxHeight = stepY.clamp(24.0, 4096.0);
    final Set<String> usedIds = _collectAllUsedLayerIds(project);
    final List<CanvasLayer> splitLayers = <CanvasLayer>[];
    for (int idx = 0; idx < lines.length; idx++) {
      final String id = _allocateDeterministicId(
        '${source.id}-line-${idx + 1}',
        usedIds,
      );
      splitLayers.add(
        source.copyWith(
          id: id,
          name: '${source.name} ${idx + 1}',
          text: lines[idx],
          x: source.x,
          y: source.y + (idx * stepY),
          width: source.width,
          height: lineBoxHeight,
        ),
      );
    }

    _mutateActiveProject((StudioProject p) {
      final int idx = p.layers.indexWhere((CanvasLayer l) => l.id == source.id);
      if (idx == -1) return p;
      final List<CanvasLayer> updated = List<CanvasLayer>.from(p.layers);
      updated.replaceRange(idx, idx + 1, splitLayers);
      return p.copyWith(layers: List<CanvasLayer>.unmodifiable(updated));
    });

    _selectedLayerIds
      ..clear()
      ..addAll(splitLayers.map((CanvasLayer l) => l.id));
    _selectedLayerId = splitLayers.last.id;
    _safeNotifyListeners();
    return true;
  }

  Future<StudioProject?> _autoSeparateImportedProjectAsync(
    StudioProject project, {
    required int requestEpoch,
  }) async {
    if (_isDisposed || _jobsSessionEpoch != requestEpoch) return null;
    if (project.layers.isEmpty) return project;
    final int totalLayers = project.layers.length;
    final Set<String> usedIds =
        project.layers.map((CanvasLayer l) => l.id).toSet();
    final List<CanvasLayer> expanded = <CanvasLayer>[];
    bool anyChanged = false;
    int splitLayersCount = 0;
    int totalExtractedParts = 0;

    for (int i = 0; i < totalLayers; i++) {
      if (_isDisposed || _jobsSessionEpoch != requestEpoch) return null;
      final CanvasLayer layer = project.layers[i];
      if (layer.type != LayerType.image || layer.locked || layer.hasCrop) {
        expanded.add(layer);
        continue;
      }

      if (splitLayersCount >= _maxAutoSplitLayersPerImport ||
          totalExtractedParts >= _maxAutoSplitTotalPartsPerImport) {
        expanded.add(layer);
        continue;
      }
      final int remainingPartsBudget =
          _maxAutoSplitTotalPartsPerImport - totalExtractedParts;
      if (remainingPartsBudget < 2) {
        expanded.add(layer);
        continue;
      }

      final Uint8List? bytes = _resolveImageLayerPngBytes(layer);
      if (bytes == null) {
        expanded.add(layer);
        continue;
      }

      final String lowerName = layer.name.toLowerCase();
      final bool isBackdropCandidate = i == 0 ||
          lowerName.contains('background') ||
          lowerName.contains('backdrop');

      if (isBackdropCandidate ||
          !RasterLayerSplitter.shouldAutoSplitImportedLayer(
            layerIndex: i,
            totalLayers: totalLayers,
            isBackdropCandidate: isBackdropCandidate,
            pngBytes: bytes,
          )) {
        expanded.add(layer);
        continue;
      }

      final int maxPartsForLayer = math.min(
        RasterLayerSplitter.maxExtractedLayers,
        remainingPartsBudget,
      );
      final RasterSplitResult result =
          await RasterLayerSplitter.splitDisconnectedAsync(
        bytes,
        maxParts: maxPartsForLayer,
        baseName: layer.name,
      );
      if (_isDisposed || _jobsSessionEpoch != requestEpoch) return null;
      if (!result.didSplit || result.parts.length > remainingPartsBudget) {
        expanded.add(layer);
        continue;
      }

      anyChanged = true;
      splitLayersCount += 1;
      totalExtractedParts += result.parts.length;
      for (int idx = 0; idx < result.parts.length; idx++) {
        final ExtractedRasterPart part = result.parts[idx];
        final String partId = _allocateDeterministicId(
          '${layer.id}-part-${idx + 1}',
          usedIds,
        );
        expanded.add(
          _buildExtractedPartLayer(
            layer,
            part,
            id: partId,
            fallbackName: '${layer.name} ${idx + 1}',
          ),
        );
      }
    }

    if (!anyChanged) return project;
    return project.copyWith(layers: List<CanvasLayer>.unmodifiable(expanded));
  }

  StudioProject _autoSeparateImportedProject(StudioProject project) {
    if (project.layers.isEmpty) return project;
    final int totalLayers = project.layers.length;
    final Set<String> usedIds =
        project.layers.map((CanvasLayer l) => l.id).toSet();
    final List<CanvasLayer> expanded = <CanvasLayer>[];
    bool anyChanged = false;
    int splitLayersCount = 0;
    int totalExtractedParts = 0;

    for (int i = 0; i < totalLayers; i++) {
      final CanvasLayer layer = project.layers[i];
      if (layer.type != LayerType.image || layer.locked || layer.hasCrop) {
        // Preserve all SVG shape and text layers (and any locked/cropped image
        // layers) with their exact IDs and labels intact.
        expanded.add(layer);
        continue;
      }

      if (splitLayersCount >= _maxAutoSplitLayersPerImport ||
          totalExtractedParts >= _maxAutoSplitTotalPartsPerImport) {
        expanded.add(layer);
        continue;
      }
      final int remainingPartsBudget =
          _maxAutoSplitTotalPartsPerImport - totalExtractedParts;
      if (remainingPartsBudget < 2) {
        expanded.add(layer);
        continue;
      }

      final Uint8List? bytes = _resolveImageLayerPngBytes(layer);
      if (bytes == null) {
        expanded.add(layer);
        continue;
      }

      final String lowerName = layer.name.toLowerCase();
      final bool isBackdropCandidate = i == 0 ||
          lowerName.contains('background') ||
          lowerName.contains('backdrop');

      if (isBackdropCandidate ||
          !RasterLayerSplitter.shouldAutoSplitImportedLayer(
            layerIndex: i,
            totalLayers: totalLayers,
            isBackdropCandidate: isBackdropCandidate,
            pngBytes: bytes,
          )) {
        expanded.add(layer);
        continue;
      }

      final int maxPartsForLayer = math.min(
        RasterLayerSplitter.maxExtractedLayers,
        remainingPartsBudget,
      );
      final RasterSplitResult result =
          RasterLayerSplitter.splitDisconnectedSync(
        bytes,
        maxParts: maxPartsForLayer,
        baseName: layer.name,
      );
      if (!result.didSplit || result.parts.length > remainingPartsBudget) {
        expanded.add(layer);
        continue;
      }

      anyChanged = true;
      splitLayersCount += 1;
      totalExtractedParts += result.parts.length;
      for (int idx = 0; idx < result.parts.length; idx++) {
        final ExtractedRasterPart part = result.parts[idx];
        final String partId = _allocateDeterministicId(
          '${layer.id}-part-${idx + 1}',
          usedIds,
        );
        expanded.add(
          _buildExtractedPartLayer(
            layer,
            part,
            id: partId,
            fallbackName: '${layer.name} ${idx + 1}',
          ),
        );
      }
    }

    if (!anyChanged) return project;
    return project.copyWith(layers: List<CanvasLayer>.unmodifiable(expanded));
  }

  CanvasLayer _buildExtractedPartLayer(
    CanvasLayer source,
    ExtractedRasterPart part, {
    required String id,
    required String fallbackName,
  }) {
    final Rect nb = part.normalizedBounds;
    final double partW = (nb.width * source.width).clamp(1.0, 4096.0);
    final double partH = (nb.height * source.height).clamp(1.0, 4096.0);

    // Rotate extracted part center around the original layer center (degrees
    // clockwise, matching layered_canvas.dart) so rotated/flipped layers
    // reassemble in place without jumping apart.
    final double origCx = source.x + (source.width / 2.0);
    final double origCy = source.y + (source.height / 2.0);
    double dx = ((nb.left + (nb.width / 2.0)) - 0.5) * source.width;
    double dy = ((nb.top + (nb.height / 2.0)) - 0.5) * source.height;
    if (source.flipHorizontal) {
      dx = -dx;
    }
    if (source.flipVertical) {
      dy = -dy;
    }
    final double rad = source.rotation * math.pi / 180.0;
    final double cosR = math.cos(rad);
    final double sinR = math.sin(rad);
    final double rotDx = (dx * cosR) - (dy * sinR);
    final double rotDy = (dx * sinR) + (dy * cosR);

    final double partX = origCx + rotDx - (partW / 2.0);
    final double partY = origCy + rotDy - (partH / 2.0);

    final String trimmedSuggested = part.suggestedName.trim();
    final String name =
        trimmedSuggested.isNotEmpty ? trimmedSuggested : fallbackName;

    return source.copyWith(
      id: id,
      name: name,
      x: partX,
      y: partY,
      width: partW,
      height: partH,
      rotation: source.rotation,
      flipHorizontal: source.flipHorizontal,
      flipVertical: source.flipVertical,
      imagePngBase64: part.pngBase64,
      imageBytes: part.pngBytes,
      cropLeft: 0.0,
      cropTop: 0.0,
      cropRight: 0.0,
      cropBottom: 0.0,
    );
  }

  static Uint8List? _resolveImageLayerPngBytes(CanvasLayer layer) {
    final Uint8List? bytes = layer.imageBytes ??
        GenerateService.tryDecodeBase64Png(layer.imagePngBase64);
    if (bytes == null ||
        GenerateService.detectImageMimeType(bytes) != 'image/png') {
      return null;
    }
    return bytes;
  }

  static List<String> _extractNonEmptyTextLines(String rawText) {
    return rawText
        .split(RegExp(r'\r?\n'))
        .map((String line) => line.trim())
        .where((String line) => line.isNotEmpty)
        .toList(growable: false);
  }

  Set<String> _collectAllUsedLayerIds(StudioProject project) {
    final Set<String> used = project.layers.map((CanvasLayer l) => l.id).toSet();
    for (final CanvasLayer l in _clipboardLayers) {
      used.add(l.id);
    }
    return used;
  }

  String _allocateDeterministicId(String desiredId, Set<String> usedIds) {
    if (!usedIds.contains(desiredId)) {
      usedIds.add(desiredId);
      return desiredId;
    }
    int suffix = 2;
    String candidate = '$desiredId-$suffix';
    while (usedIds.contains(candidate)) {
      suffix += 1;
      candidate = '$desiredId-$suffix';
    }
    usedIds.add(candidate);
    return candidate;
  }

  String exportActiveProjectSvg() {
    final StudioProject? project = activeProject;
    if (project == null) return '';
    return svgExporter.exportProject(project);
  }

  void _updateLayer(
    String layerId,
    CanvasLayer Function(CanvasLayer layer) transform, {
    bool recordUndo = true,
  }) {
    _mutateActiveProject(
      (StudioProject p) {
        final List<CanvasLayer> updated = p.layers
            .map((CanvasLayer l) => l.id == layerId ? transform(l) : l)
            .toList(growable: false);
        return p.copyWith(layers: updated);
      },
      recordUndo: recordUndo,
    );
  }

  void _mutateActiveProject(
    StudioProject Function(StudioProject project) transform, {
    bool recordUndo = true,
  }) {
    final StudioProject? current = activeProject;
    if (current == null) return;
    if (recordUndo && _activeGestureSnapshot == null) {
      _pushUndo(current);
    }
    final DateTime now = DateTime.now().toUtc();
    final StudioProject updated = transform(current).copyWith(updatedAt: now);
    _replaceActiveProject(updated);
    _lastSavedAt = now;
    notifyListeners();
  }

  void _pushUndo(StudioProject snapshot) {
    _undoStack.add(snapshot);
    if (_undoStack.length > _maxHistory) {
      _undoStack.removeAt(0);
    }
    _redoStack.clear();
  }

  void _replaceActiveProject(StudioProject updated) {
    final int idx =
        _projects.indexWhere((StudioProject p) => p.id == updated.id);
    if (idx != -1) {
      _projects[idx] = updated;
    }
  }

  void _reconcileSelection(StudioProject project) {
    final Set<String> validIds =
        project.layers.map((CanvasLayer l) => l.id).toSet();
    _selectedLayerIds.retainAll(validIds);
    if (_selectedLayerId != null && !validIds.contains(_selectedLayerId)) {
      if (_selectedLayerIds.isNotEmpty) {
        _selectedLayerId = _selectedLayerIds.last;
      } else if (project.layers.isNotEmpty) {
        _selectedLayerId = project.layers.last.id;
        _selectedLayerIds.add(_selectedLayerId!);
      } else {
        _selectedLayerId = null;
      }
    } else if (_selectedLayerId != null) {
      _selectedLayerIds.add(_selectedLayerId!);
    }
  }

  String _nextId(String prefix) {
    final Set<String> existingIds = <String>{};
    for (final StudioProject p in _projects) {
      existingIds.add(p.id);
      for (final CanvasLayer l in p.layers) {
        existingIds.add(l.id);
        if (l.groupId != null && l.groupId!.isNotEmpty) {
          existingIds.add(l.groupId!);
        }
      }
    }
    for (final CanvasLayer l in _clipboardLayers) {
      existingIds.add(l.id);
      if (l.groupId != null && l.groupId!.isNotEmpty) {
        existingIds.add(l.groupId!);
      }
    }
    String candidate;
    do {
      candidate = '$prefix-${_idCounter++}';
    } while (existingIds.contains(candidate));
    return candidate;
  }

  Color _contrastingInkFor(Color bg) {
    return bg.computeLuminance() > 0.45
        ? const Color(0xFF111827)
        : const Color(0xFFFFFFFF);
  }
}
