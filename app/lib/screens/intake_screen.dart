import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../models/project_model.dart';
import '../services/generate_service.dart';
import '../state/studio_controller.dart';
import '../theme/peel_theme.dart';
import '../widgets/quota_badge.dart';

/// Cross-platform picked image payload used by [IntakeScreen] and widget tests.
class PickedImageData {
  const PickedImageData({
    required this.bytes,
    required this.fileName,
    this.mimeType,
  });

  final Uint8List bytes;
  final String fileName;
  final String? mimeType;
}

/// Injectable gallery picker callback for deterministic cross-platform testing.
typedef ImagePickerCallback = Future<PickedImageData?> Function();

class _StyleOption {
  const _StyleOption({required this.label, required this.apiValue});

  final String label;
  final String apiValue;
}

/// Screen 3 — AI Generate & Upload-to-Peel Intake.
///
/// Guardrails:
/// - Live AI Generate (`svg_layering`) and Upload-to-Peel (`svg_layering` /
///   `raster_decompose`) are enabled ONLY for authenticated Google beta sessions
///   with a configured secure API URL.
/// - Reviewer Demo sessions and unconfigured Cloud AI builds are honestly gated
///   with zero silent fake fallbacks, while starter local templates remain
///   available immediately in the signed-in workspace.
class IntakeScreen extends StatefulWidget {
  const IntakeScreen({
    super.key,
    required this.controller,
    required this.onBackToProjects,
    required this.onOpenEditor,
    this.generateService,
    this.imagePickerCallback,
  });

  final StudioController controller;
  final VoidCallback onBackToProjects;
  final VoidCallback onOpenEditor;
  final GenerateService? generateService;
  final ImagePickerCallback? imagePickerCallback;

  @override
  State<IntakeScreen> createState() => _IntakeScreenState();
}

class _IntakeScreenState extends State<IntakeScreen>
    with SingleTickerProviderStateMixin {
  late final TabController _tabController;
  late final GenerateService _generateService;
  final TextEditingController _promptController = TextEditingController();
  final TextEditingController _peelPromptController = TextEditingController();

  AspectPreset _selectedPreset = AspectPreset.square1x1;
  String _selectedStyle = 'studio_clean';

  // Upload-to-Peel state
  GenerateMode _peelMode = GenerateMode.svgLayering;
  AspectPreset _peelPreset = AspectPreset.square1x1;
  Uint8List? _pickedImageBytes;
  String? _pickedImageName;
  String? _pickedImageMimeType;
  String? _uploadValidationError;

  // Shared in-flight submit & background job tracking state
  bool _isSubmitting = false;
  bool _isOpeningJob = false;
  bool _isCheckingJobStatus = false;
  int _activeRequestId = 0;
  String? _activeGenerateJobId;
  String? _activePeelJobId;
  String? _lastGeneratedPrompt;
  final Set<String> _autoOpenedJobIds = <String>{};
  String? _generateError;
  String? _peelError;

  static const List<_StyleOption> _styles = <_StyleOption>[
    _StyleOption(label: 'Studio Clean', apiValue: 'studio_clean'),
    _StyleOption(label: 'Bold Editorial', apiValue: 'bold_editorial'),
    _StyleOption(label: 'Geometric Flat', apiValue: 'geometric_flat'),
    _StyleOption(label: 'High-Contrast Promo', apiValue: 'high_contrast_promo'),
  ];

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 2, vsync: this);
    _generateService = widget.generateService ?? GenerateService();
    widget.controller.addListener(_handleControllerChanged);
    if (_generateService.isConfigured &&
        widget.controller.isGoogleBetaSession) {
      Future<void>.microtask(_refreshQuotaStatus);
    }
  }

  @override
  void dispose() {
    _activeRequestId++;
    widget.controller.removeListener(_handleControllerChanged);
    _tabController.dispose();
    _promptController.dispose();
    _peelPromptController.dispose();
    super.dispose();
  }

  void _handleControllerChanged() {
    if (!mounted || _isOpeningJob) return;
    final String? trackedJobId = _activeGenerateJobId ?? _activePeelJobId;
    if (trackedJobId == null) return;
    final GenerateJobSummary? job = widget.controller.jobById(trackedJobId);
    if (job == null) return;

    if (job.status == GenerateJobStatus.succeeded &&
        !_autoOpenedJobIds.contains(job.jobId)) {
      _autoOpenedJobIds.add(job.jobId);
      unawaited(_openCompletedJob(job.jobId));
    }
  }

  Future<void> _openCompletedJob(String jobId) async {
    if (!mounted || _isOpeningJob) return;
    setState(() {
      _isOpeningJob = true;
    });
    final StudioProject? opened = await widget.controller
        .openCompletedJobInEditor(_generateService, jobId);
    if (!mounted) return;
    setState(() {
      _isOpeningJob = false;
    });
    if (opened != null) {
      widget.onOpenEditor();
    } else {
      setState(() {
        if (_activeGenerateJobId == jobId) {
          _generateError = widget.controller.jobsError ??
              'We couldn\u2019t open the generated layers yet. Tap Check status or try again from Projects.';
        } else if (_activePeelJobId == jobId) {
          _peelError = widget.controller.jobsError ??
              'We couldn\u2019t open the peeled layers yet. Tap Check status or try again from Projects.';
        }
      });
    }
  }

  Future<void> _checkTrackedJobStatus(String jobId) async {
    if (!mounted || _isCheckingJobStatus) return;
    setState(() {
      _isCheckingJobStatus = true;
    });
    await widget.controller.pollBackgroundJob(
      _generateService,
      jobId,
      manual: true,
    );
    if (!mounted) return;
    setState(() {
      _isCheckingJobStatus = false;
    });
  }

  QuotaUiState get _effectiveQuotaState {
    if (widget.controller.isReviewerDemoSession) {
      return QuotaUiState.reviewer;
    }
    if (widget.controller.isAppleBetaSession) {
      return QuotaUiState.standardEditor;
    }
    if (!widget.controller.isGoogleBetaSession || !_generateService.isConfigured) {
      return QuotaUiState.offline;
    }
    return widget.controller.quotaUiState;
  }

  bool get _canUseLiveAi => _effectiveQuotaState == QuotaUiState.ready;

  Future<void> _refreshQuotaStatus() async {
    if (!mounted || _isSubmitting) return;
    if (!_generateService.isConfigured ||
        !widget.controller.isGoogleBetaSession) {
      return;
    }
    await widget.controller.syncQuotaStatus(_generateService);
  }

  GenerateJobSummary? _activeJobForTab({required bool isPeel}) {
    final String? jobId = isPeel ? _activePeelJobId : _activeGenerateJobId;
    if (jobId == null) return null;
    return widget.controller.jobById(jobId);
  }

  bool get _hasActiveTrackedJob {
    final GenerateJobSummary? gen = _activeJobForTab(isPeel: false);
    final GenerateJobSummary? peel = _activeJobForTab(isPeel: true);
    return (gen != null && gen.status.isActive) ||
        (peel != null && peel.status.isActive);
  }

  String get _gatingReason {
    if (widget.controller.isReviewerDemoSession) {
      return 'Live AI generation requires an invited Google studio account. Reviewer demo accounts can explore all starter templates, canvas editing, and SVG/PNG exports.';
    }
    if (widget.controller.isAppleBetaSession) {
      return 'Your Apple beta account includes all starter templates, layered vector & text editing, effects, and SVG/PNG export. Live cloud AI generation is currently reserved for invited Google beta accounts.';
    }
    return 'Cloud AI generation isn\u2019t configured in this build yet. You can still edit starter templates and export SVG or PNG in your signed-in workspace.';
  }

  String _disabledButtonLabel(QuotaUiState state, {required bool isPeel}) {
    switch (state) {
      case QuotaUiState.loading:
        return 'Checking AI Quota…';
      case QuotaUiState.error:
        return 'AI Status Unavailable';
      case QuotaUiState.exhausted:
        return 'AI Limit Reached';
      case QuotaUiState.disabled:
        return 'AI Generation Paused';
      case QuotaUiState.standardEditor:
        return 'Invited Google Beta Only';
      case QuotaUiState.offline:
      case QuotaUiState.reviewer:
        return 'Google Studio Account Required';
      case QuotaUiState.ready:
        return isPeel
            ? 'Peel Image into Layers (1 credit)'
            : 'Generate Layered Design (1 credit)';
    }
  }

  Future<void> _submitTextGenerate() async {
    if (_isSubmitting || _hasActiveTrackedJob || !_canUseLiveAi) return;
    String prompt = _promptController.text.trim();
    if (prompt.isEmpty && _lastGeneratedPrompt != null) {
      prompt = _lastGeneratedPrompt!;
      _promptController.text = prompt;
    }
    if (prompt.isEmpty) {
      setState(() {
        _generateError =
            'Describe the layered graphic you want to create before generating.';
      });
      return;
    }
    if (prompt.length > GenerateService.maxPromptLength) {
      setState(() {
        _generateError =
            'Please shorten your description to 1,500 characters or fewer.';
      });
      return;
    }

    final int requestId = ++_activeRequestId;
    final String idempotencyKey = GenerateService.generateIdempotencyKey();
    _lastGeneratedPrompt = prompt;

    setState(() {
      _isSubmitting = true;
      _generateError = null;
      _activeGenerateJobId = null;
    });

    final GenerateJobResult result =
        await widget.controller.submitBackgroundJob(
      _generateService,
      mode: GenerateMode.svgLayering,
      prompt: prompt,
      aspectPreset: _selectedPreset,
      stylePreset: _selectedStyle,
      idempotencyKey: idempotencyKey,
    );

    if (!mounted || requestId != _activeRequestId) return;

    if (result.isSuccess && result.job != null) {
      final GenerateJobSummary job = result.job!;
      setState(() {
        _isSubmitting = false;
        _generateError = null;
        _activeGenerateJobId = job.jobId;
      });
      if (job.status == GenerateJobStatus.succeeded &&
          !_autoOpenedJobIds.contains(job.jobId)) {
        _autoOpenedJobIds.add(job.jobId);
        unawaited(_openCompletedJob(job.jobId));
      }
      return;
    }

    setState(() {
      _isSubmitting = false;
      _generateError = result.message;
    });
  }

  Future<void> _pickImageToPeel() async {
    if (_isSubmitting || _hasActiveTrackedJob) return;
    setState(() {
      _uploadValidationError = null;
      _peelError = null;
    });

    try {
      final PickedImageData? picked;
      if (widget.imagePickerCallback != null) {
        picked = await widget.imagePickerCallback!();
      } else {
        final ImagePicker picker = ImagePicker();
        final XFile? file = await picker.pickImage(source: ImageSource.gallery);
        if (file == null) return;
        final Uint8List bytes = await file.readAsBytes();
        picked = PickedImageData(
          bytes: bytes,
          fileName: file.name,
          mimeType: file.mimeType,
        );
      }

      if (!mounted || picked == null) return;

      final ImageUploadValidation validation =
          GenerateService.validateUploadBytes(picked.bytes);
      if (!validation.isValid || validation.mimeType == null) {
        setState(() {
          _pickedImageBytes = null;
          _pickedImageName = null;
          _pickedImageMimeType = null;
          _uploadValidationError = validation.errorMessage ??
              'Please choose a valid PNG or JPEG image under 5 MB.';
        });
        return;
      }

      final PickedImageData validPick = picked;
      setState(() {
        _pickedImageBytes = validPick.bytes;
        _pickedImageName = validPick.fileName.trim().isEmpty
            ? 'selected-image'
            : validPick.fileName;
        _pickedImageMimeType = validation.mimeType;
        _uploadValidationError = null;
        _peelError = null;
      });
    } on PlatformException {
      if (!mounted) return;
      setState(() {
        _uploadValidationError =
            'Photo library access was denied or unavailable. Enable photo permissions in your device settings and try again.';
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _uploadValidationError =
            'We couldn\u2019t open that image. Please choose a PNG or JPEG file under 5 MB.';
      });
    }
  }

  void _clearPickedImage() {
    if (_isSubmitting || _hasActiveTrackedJob) return;
    setState(() {
      _pickedImageBytes = null;
      _pickedImageName = null;
      _pickedImageMimeType = null;
      _uploadValidationError = null;
      _peelError = null;
    });
  }

  Future<void> _submitUploadPeel() async {
    if (_isSubmitting || _hasActiveTrackedJob || !_canUseLiveAi) return;
    final Uint8List? bytes = _pickedImageBytes;
    final String? mimeType = _pickedImageMimeType;
    if (bytes == null || mimeType == null) {
      setState(() {
        _peelError = 'Choose a PNG or JPEG image before peeling into layers.';
      });
      return;
    }

    final String rawPrompt = _peelPromptController.text.trim();
    final String effectivePrompt = rawPrompt.isEmpty
        ? (_peelMode == GenerateMode.rasterDecompose
            ? 'Peel this image into clean, aligned transparent foreground layers over the background.'
            : 'Peel this image into clean editable vector shapes and live text layers.')
        : rawPrompt;

    if (effectivePrompt.length > GenerateService.maxPromptLength) {
      setState(() {
        _peelError =
            'Please shorten your peeling guidance to 1,500 characters or fewer.';
      });
      return;
    }

    final int requestId = ++_activeRequestId;
    final String idempotencyKey = GenerateService.generateIdempotencyKey();

    setState(() {
      _isSubmitting = true;
      _peelError = null;
      _activePeelJobId = null;
    });

    final GenerateJobResult result =
        await widget.controller.submitBackgroundJob(
      _generateService,
      mode: _peelMode,
      prompt: effectivePrompt,
      aspectPreset: _peelPreset,
      stylePreset: null,
      imageBytes: bytes,
      imageMimeType: mimeType,
      idempotencyKey: idempotencyKey,
    );

    if (!mounted || requestId != _activeRequestId) return;

    if (result.isSuccess && result.job != null) {
      final GenerateJobSummary job = result.job!;
      setState(() {
        _isSubmitting = false;
        _peelError = null;
        _activePeelJobId = job.jobId;
      });
      if (job.status == GenerateJobStatus.succeeded &&
          !_autoOpenedJobIds.contains(job.jobId)) {
        _autoOpenedJobIds.add(job.jobId);
        unawaited(_openCompletedJob(job.jobId));
      }
      return;
    }

    setState(() {
      _isSubmitting = false;
      _peelError = result.message;
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (BuildContext context, _) {
        final PeelPalette p = context.peel;
        return Scaffold(
          backgroundColor: p.studioBackdrop,
          appBar: AppBar(
            leading: IconButton(
              tooltip: 'Back to projects',
              icon: const Icon(Icons.arrow_back),
              onPressed: _isSubmitting ? null : widget.onBackToProjects,
            ),
            title: const Text('Create or Peel Design'),
            bottom: TabBar(
              controller: _tabController,
              labelColor: p.primaryInk,
              unselectedLabelColor: p.secondaryInk,
              indicatorColor: p.studioIndigo,
              tabs: const <Widget>[
                Tab(
                  key: Key('intake-tab-generate'),
                  text: 'Generate with AI',
                ),
                Tab(
                  key: Key('intake-tab-upload'),
                  text: 'Upload Image to Peel',
                ),
              ],
            ),
          ),
          body: SafeArea(
            child: TabBarView(
              controller: _tabController,
              children: <Widget>[
                _buildGenerateTab(p),
                _buildUploadPeelTab(p),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildGenerateTab(PeelPalette p) {
    final QuotaUiState quotaState = _effectiveQuotaState;
    final bool liveEnabled = quotaState == QuotaUiState.ready;
    final GenerateJobSummary? activeJob = _activeJobForTab(isPeel: false);
    final bool isBusy = _isSubmitting ||
        (activeJob != null && activeJob.status.isActive);
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 640),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  QuotaBadge(
                    state: quotaState,
                    dailyRemaining: widget.controller.dailyAiRemaining,
                    dailyLimit: widget.controller.dailyAiLimit,
                    monthlyRemaining: widget.controller.monthlyAiRemaining,
                    resetAt: widget.controller.quotaResetAt,
                  ),
                  _buildOneKBadge(p),
                ],
              ),
              const SizedBox(height: 16),
              _buildQuotaStatusBanner(
                p: p,
                quotaState: quotaState,
                gatedBannerKey: const Key('intake-generate-gated-banner'),
                isPeelTab: false,
              ),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Text(
                        'Describe your layered graphic',
                        style: TextStyle(
                          color: p.primaryInk,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 10),
                      TextField(
                        key: const Key('intake-prompt-field'),
                        controller: _promptController,
                        enabled: !isBusy,
                        maxLines: 3,
                        maxLength: GenerateService.maxPromptLength,
                        decoration: const InputDecoration(
                          labelText: 'Describe your design',
                          hintText:
                              'e.g. Minimal warm geometric coffee shop promo card with bold headline and gold badge',
                        ),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        'Style Preset',
                        style: TextStyle(
                          color: p.primaryInk,
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: _styles.map((_StyleOption option) {
                          final bool selected =
                              option.apiValue == _selectedStyle;
                          return ChoiceChip(
                            label: Text(option.label),
                            selected: selected,
                            selectedColor: p.peelGold,
                            backgroundColor: p.studioSurface,
                            checkmarkColor: p.onPeelGold,
                            side: BorderSide(
                              color: selected ? p.peelGold : p.borderStrong,
                            ),
                            labelStyle: TextStyle(
                              color: selected ? p.onPeelGold : p.primaryInk,
                              fontWeight: FontWeight.w600,
                            ),
                            onSelected: isBusy
                                ? null
                                : (_) {
                                    setState(
                                      () => _selectedStyle = option.apiValue,
                                    );
                                  },
                          );
                        }).toList(),
                      ),
                      const SizedBox(height: 18),
                      Text(
                        'Aspect Ratio (1K output)',
                        style: TextStyle(
                          color: p.primaryInk,
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: AspectPreset.values.map((AspectPreset preset) {
                          final bool selected = preset == _selectedPreset;
                          return ChoiceChip(
                            label: Text(preset.label),
                            selected: selected,
                            selectedColor: p.peelGold,
                            backgroundColor: p.studioSurface,
                            checkmarkColor: p.onPeelGold,
                            side: BorderSide(
                              color: selected ? p.peelGold : p.borderStrong,
                            ),
                            labelStyle: TextStyle(
                              color: selected ? p.onPeelGold : p.primaryInk,
                              fontWeight: FontWeight.w600,
                            ),
                            onSelected: isBusy
                                ? null
                                : (_) {
                                    setState(() => _selectedPreset = preset);
                                  },
                          );
                        }).toList(),
                      ),
                      const SizedBox(height: 12),
                      _buildQuotaSummaryBox(p, quotaState),
                      if (_isSubmitting) ...<Widget>[
                        const SizedBox(height: 16),
                        _buildSubmittingCard(
                          p: p,
                          label: 'Starting background generation\u2026',
                        ),
                      ] else if (activeJob != null) ...<Widget>[
                        const SizedBox(height: 16),
                        _buildBackgroundJobStatusCard(
                          p: p,
                          job: activeJob,
                          isPeel: false,
                          canRetry: liveEnabled && !_isSubmitting,
                          onRetry: _submitTextGenerate,
                        ),
                      ],
                      if (_generateError != null) ...<Widget>[
                        const SizedBox(height: 14),
                        _buildErrorBanner(
                          p: p,
                          bannerKey: const Key('intake-generate-error-banner'),
                          retryKey: const Key('intake-generate-retry-button'),
                          message: _generateError!,
                          onRetry: (liveEnabled && !isBusy)
                              ? _submitTextGenerate
                              : null,
                        ),
                      ],
                      const SizedBox(height: 18),
                      FilledButton.icon(
                        key: liveEnabled
                            ? const Key('intake-generate-button')
                            : const Key('intake-generate-gated-button'),
                        onPressed:
                            (liveEnabled && !isBusy) ? _submitTextGenerate : null,
                        icon: Icon(
                          liveEnabled
                              ? Icons.auto_awesome_outlined
                              : Icons.lock_outline,
                          size: 18,
                        ),
                        label: Text(
                          _isSubmitting
                              ? 'Starting Background Design\u2026'
                              : (activeJob != null && activeJob.status.isActive)
                                  ? 'Working in Background\u2026'
                                  : _disabledButtonLabel(
                                      quotaState,
                                      isPeel: false,
                                    ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      OutlinedButton.icon(
                        key: const Key('intake-regenerate-button'),
                        onPressed:
                            (liveEnabled && !isBusy) ? _submitTextGenerate : null,
                        icon: const Icon(Icons.autorenew, size: 18),
                        label: Text(
                          _isSubmitting
                              ? 'Starting Variant\u2026'
                              : 'Regenerate Variant (1 credit)',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildUploadPeelTab(PeelPalette p) {
    final QuotaUiState quotaState = _effectiveQuotaState;
    final bool liveEnabled = quotaState == QuotaUiState.ready;
    final GenerateJobSummary? activeJob = _activeJobForTab(isPeel: true);
    final bool isBusy = _isSubmitting ||
        (activeJob != null && activeJob.status.isActive);
    final bool canSubmitPeel = liveEnabled &&
        !isBusy &&
        _pickedImageBytes != null &&
        _pickedImageMimeType != null;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 680),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  QuotaBadge(
                    state: quotaState,
                    dailyRemaining: widget.controller.dailyAiRemaining,
                    dailyLimit: widget.controller.dailyAiLimit,
                    monthlyRemaining: widget.controller.monthlyAiRemaining,
                    resetAt: widget.controller.quotaResetAt,
                  ),
                  _buildOneKBadge(p),
                ],
              ),
              const SizedBox(height: 16),
              _buildQuotaStatusBanner(
                p: p,
                quotaState: quotaState,
                gatedBannerKey: const Key('intake-peel-gated-banner'),
                isPeelTab: true,
              ),
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(18),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      Text(
                        'Upload Image to Peel',
                        style: TextStyle(
                          color: p.primaryInk,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        'Choose a PNG or JPEG image (up to 5 MB) and peel it into editable vector + text layers or 3–6 transparent PNG layers.',
                        style: TextStyle(
                          color: p.secondaryInk,
                          fontSize: 13,
                          height: 1.4,
                        ),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        'Peel Output Mode',
                        style: TextStyle(
                          color: p.primaryInk,
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Semantics(
                        label:
                            'Peel output mode: SVG Layers for editable vector shapes and live text, or PNG Layers for 3 to 6 transparent raster layers',
                        child: SegmentedButton<GenerateMode>(
                          key: const Key('intake-peel-mode-toggle'),
                          segments: const <ButtonSegment<GenerateMode>>[
                            ButtonSegment<GenerateMode>(
                              value: GenerateMode.svgLayering,
                              label: Text('SVG Layers'),
                              icon: Icon(Icons.layers_outlined, size: 16),
                            ),
                            ButtonSegment<GenerateMode>(
                              value: GenerateMode.rasterDecompose,
                              label: Text('PNG Layers'),
                              icon: Icon(Icons.filter_none_outlined, size: 16),
                            ),
                          ],
                          selected: <GenerateMode>{_peelMode},
                          onSelectionChanged: isBusy
                              ? null
                              : (Set<GenerateMode> next) {
                                  setState(() => _peelMode = next.first);
                                },
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        _peelMode == GenerateMode.svgLayering
                            ? 'Editable vector shapes and live text layers.'
                            : '3–6 aligned transparent foreground and background PNG layers.',
                        style: TextStyle(
                          color: p.secondaryInk,
                          fontSize: 12,
                          height: 1.35,
                        ),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        'Canvas Aspect Ratio',
                        style: TextStyle(
                          color: p.primaryInk,
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: AspectPreset.values.map((AspectPreset preset) {
                          final bool selected = preset == _peelPreset;
                          return ChoiceChip(
                            label: Text(preset.label),
                            selected: selected,
                            selectedColor: p.peelGold,
                            backgroundColor: p.studioSurface,
                            checkmarkColor: p.onPeelGold,
                            side: BorderSide(
                              color: selected ? p.peelGold : p.borderStrong,
                            ),
                            labelStyle: TextStyle(
                              color: selected ? p.onPeelGold : p.primaryInk,
                              fontWeight: FontWeight.w600,
                            ),
                            onSelected: isBusy
                                ? null
                                : (_) {
                                    setState(() => _peelPreset = preset);
                                  },
                          );
                        }).toList(),
                      ),
                      const SizedBox(height: 14),
                      OutlinedButton.icon(
                        key: const Key('intake-pick-image-button'),
                        onPressed: isBusy ? null : _pickImageToPeel,
                        icon: const Icon(Icons.add_photo_alternate_outlined,
                            size: 18),
                        label: Text(
                          _pickedImageBytes == null
                              ? 'Choose PNG or JPEG (max 5 MB)'
                              : 'Replace Selected Image',
                        ),
                      ),
                      if (_uploadValidationError != null) ...<Widget>[
                        const SizedBox(height: 10),
                        Semantics(
                          liveRegion: true,
                          child: Container(
                            key: const Key('intake-upload-error-banner'),
                            padding: const EdgeInsets.all(12),
                            decoration: BoxDecoration(
                              color: p.destructiveSoft,
                              borderRadius: BorderRadius.circular(10),
                              border:
                                  Border.all(color: p.destructiveAccent),
                            ),
                            child: Text(
                              _uploadValidationError!,
                              style: TextStyle(
                                color: p.destructive,
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ],
                      if (_pickedImageBytes != null) ...<Widget>[
                        const SizedBox(height: 12),
                        Container(
                          key: const Key('intake-selected-image-card'),
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: p.studioBackdrop,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(color: p.border),
                          ),
                          child: Row(
                            children: <Widget>[
                              ClipRRect(
                                borderRadius: BorderRadius.circular(8),
                                child: Image.memory(
                                  _pickedImageBytes!,
                                  width: 56,
                                  height: 56,
                                  fit: BoxFit.cover,
                                  gaplessPlayback: true,
                                  errorBuilder: (
                                    BuildContext context,
                                    Object error,
                                    StackTrace? stackTrace,
                                  ) {
                                    return Container(
                                      width: 56,
                                      height: 56,
                                      color: p.border,
                                      child: Icon(
                                        Icons.image_outlined,
                                        color: p.secondaryInk,
                                      ),
                                    );
                                  },
                                ),
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: <Widget>[
                                    Text(
                                      _pickedImageName ?? 'selected-image',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        color: p.primaryInk,
                                        fontSize: 13,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      '${(_pickedImageBytes!.length / 1024).toStringAsFixed(1)} KB • ${_pickedImageMimeType == 'image/png' ? 'PNG' : 'JPEG'}',
                                      style: TextStyle(
                                        color: p.secondaryInk,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              IconButton(
                                tooltip: 'Remove selected image',
                                onPressed: isBusy ? null : _clearPickedImage,
                                icon: Icon(
                                  Icons.close,
                                  size: 18,
                                  color: p.secondaryInk,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                      const SizedBox(height: 14),
                      TextField(
                        key: const Key('intake-peel-prompt-field'),
                        controller: _peelPromptController,
                        enabled: !isBusy,
                        maxLines: 2,
                        maxLength: GenerateService.maxPromptLength,
                        decoration: const InputDecoration(
                          labelText: 'Peeling guidance (optional)',
                          hintText:
                              'e.g. Separate the foreground subject and keep the headline live',
                        ),
                      ),
                      const SizedBox(height: 12),
                      _buildQuotaSummaryBox(p, quotaState),
                      if (_isSubmitting) ...<Widget>[
                        const SizedBox(height: 14),
                        _buildSubmittingCard(
                          p: p,
                          label: 'Starting background peel\u2026',
                        ),
                      ] else if (activeJob != null) ...<Widget>[
                        const SizedBox(height: 14),
                        _buildBackgroundJobStatusCard(
                          p: p,
                          job: activeJob,
                          isPeel: true,
                          canRetry: canSubmitPeel,
                          onRetry: _submitUploadPeel,
                        ),
                      ],
                      if (_peelError != null) ...<Widget>[
                        const SizedBox(height: 12),
                        _buildErrorBanner(
                          p: p,
                          bannerKey: const Key('intake-peel-error-banner'),
                          retryKey: const Key('intake-peel-retry-button'),
                          message: _peelError!,
                          onRetry: canSubmitPeel ? _submitUploadPeel : null,
                        ),
                      ],
                      const SizedBox(height: 14),
                      FilledButton.icon(
                        key: const Key('intake-peel-submit-button'),
                        onPressed: canSubmitPeel ? _submitUploadPeel : null,
                        icon: Icon(
                          liveEnabled
                              ? Icons.layers_outlined
                              : Icons.lock_outline,
                          size: 18,
                        ),
                        label: Text(
                          _isSubmitting
                              ? 'Starting Background Peel\u2026'
                              : (activeJob != null && activeJob.status.isActive)
                                  ? 'Working in Background\u2026'
                                  : _disabledButtonLabel(
                                      quotaState,
                                      isPeel: true,
                                    ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      OutlinedButton.icon(
                        key: const Key('intake-peel-regenerate-button'),
                        onPressed: canSubmitPeel ? _submitUploadPeel : null,
                        icon: const Icon(Icons.autorenew, size: 18),
                        label: Text(
                          _isSubmitting
                              ? 'Starting Variant\u2026'
                              : 'Regenerate Variant (1 credit)',
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 22),
              Text(
                'Local Multi-Layer Starter Compositions',
                style: TextStyle(
                  color: p.primaryInk,
                  fontSize: 18,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                'Create a real editable layered SVG project with vector shapes and live text layers in your studio editor.',
                style: TextStyle(
                  color: p.secondaryInk,
                  fontSize: 13,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 14),
              _StarterCompositionTile(
                title: 'Peeled Launch Card (1:1 Square)',
                subtitle:
                    '8 editable layers • Hero card, badge pill, live headline & CTA',
                ratio: '1:1',
                onUse: () {
                  widget.controller.createFromStarterTemplate('launch');
                  widget.onOpenEditor();
                },
              ),
              const SizedBox(height: 10),
              _StarterCompositionTile(
                title: 'Peeled Creator Story (9:16 Story / Reel)',
                subtitle:
                    '6 editable layers • Gold banner, checklist card & handle pill',
                ratio: '9:16',
                onUse: () {
                  widget.controller.createFromStarterTemplate('story');
                  widget.onOpenEditor();
                },
              ),
              const SizedBox(height: 10),
              _StarterCompositionTile(
                title: 'Peeled Episode Cover (16:9 Thumbnail)',
                subtitle:
                    '6 editable layers • Split panel, circle accent & live title',
                ratio: '16:9',
                onUse: () {
                  widget.controller.createFromStarterTemplate('thumbnail');
                  widget.onOpenEditor();
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildQuotaStatusBanner({
    required PeelPalette p,
    required QuotaUiState quotaState,
    required Key gatedBannerKey,
    required bool isPeelTab,
  }) {
    if (quotaState == QuotaUiState.ready) {
      return const SizedBox.shrink();
    }

    if (quotaState == QuotaUiState.standardEditor) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: _buildGatedBanner(
          p: p,
          key: gatedBannerKey,
          title: 'Standard Editor Beta',
          body:
              'Your Apple beta account includes all starter templates, layered vector & text editing, effects, and SVG/PNG export. Live cloud AI generation is currently reserved for invited Google beta accounts.',
        ),
      );
    }

    if (quotaState == QuotaUiState.offline ||
        quotaState == QuotaUiState.reviewer) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: _buildGatedBanner(
          p: p,
          key: gatedBannerKey,
          title: widget.controller.isReviewerDemoSession
              ? (isPeelTab
                  ? 'Upload-to-Peel AI is paused in Reviewer Demo'
                  : 'AI Generation is paused in Reviewer Demo')
              : (isPeelTab
                  ? 'Sign in with Google to Peel Uploaded Images'
                  : 'Sign in with Google for Live AI Generation'),
          body: _gatingReason,
        ),
      );
    }

    if (quotaState == QuotaUiState.loading) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Semantics(
          liveRegion: true,
          child: Container(
            key: const Key('intake-quota-loading-banner'),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: p.studioBackdrop,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: p.borderStrong),
            ),
            child: Row(
              children: <Widget>[
                Icon(
                  Icons.sync_outlined,
                  color: p.primaryInk,
                  size: 20,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Checking AI quota…',
                    style: TextStyle(
                      color: p.primaryInk,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    if (quotaState == QuotaUiState.error) {
      return Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Semantics(
          liveRegion: true,
          child: Container(
            key: const Key('intake-quota-error-banner'),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: p.destructiveSoft,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: p.destructiveAccent),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Icon(
                      Icons.cloud_off_outlined,
                      color: p.destructive,
                      size: 20,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Text(
                            'AI status unavailable',
                            style: TextStyle(
                              color: p.destructive,
                              fontSize: 14,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            widget.controller.quotaStatusError ??
                                'Check your connection and retry to verify AI availability.',
                            style: TextStyle(
                              color: p.destructive,
                              fontSize: 13,
                              height: 1.35,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerRight,
                  child: TextButton.icon(
                    key: const Key('intake-quota-retry-button'),
                    onPressed: _isSubmitting ? null : _refreshQuotaStatus,
                    icon: const Icon(Icons.refresh, size: 18),
                    label: const Text('Retry'),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    // QuotaUiState.disabled or QuotaUiState.exhausted
    final String? formattedReset =
        GenerateService.formatResetTimeUtc(widget.controller.quotaResetAt);
    final String title;
    if (widget.controller.dailyAiRemaining <= 0) {
      title = 'Daily AI limit reached';
    } else if (widget.controller.monthlyAiRemaining <= 0) {
      title = 'Shared beta capacity reached';
    } else {
      title = 'AI generation is currently paused';
    }
    final String reason = widget.controller.quotaFailClosedReason ??
        'Live AI generation is currently unavailable. Local editing and exports remain available anytime.';
    final String countsLine =
        'Today: ${widget.controller.dailyAiRemaining}/${widget.controller.dailyAiLimit} left • Shared beta: ${widget.controller.monthlyAiRemaining} left'
        '${formattedReset != null ? ' • Resets $formattedReset' : ''}';

    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Semantics(
        liveRegion: true,
        child: Container(
          key: const Key('intake-quota-disabled-banner'),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: p.goldSoft,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: p.peelGold),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Icon(
                    Icons.pause_circle_outline,
                    color: p.primaryInk,
                    size: 20,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          title,
                          style: TextStyle(
                            color: p.primaryInk,
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          reason,
                          style: TextStyle(
                            color: p.primaryInk,
                            fontSize: 13,
                            height: 1.4,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Text(
                          countsLine,
                          style: TextStyle(
                            color: p.secondaryInk,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  key: const Key('intake-quota-refresh-button'),
                  onPressed: _isSubmitting ? null : _refreshQuotaStatus,
                  icon: const Icon(Icons.refresh, size: 18),
                  label: const Text('Refresh status (0 credits)'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildQuotaSummaryBox(PeelPalette p, QuotaUiState quotaState) {
    final String? formattedReset =
        GenerateService.formatResetTimeUtc(widget.controller.quotaResetAt);
    final String text;
    switch (quotaState) {
      case QuotaUiState.ready:
        text =
            'Each generation, upload peel, or variant uses 1 credit (1 daily + 1 shared pool). '
            'Remaining today: ${widget.controller.dailyAiRemaining}/${widget.controller.dailyAiLimit} • Shared beta: ${widget.controller.monthlyAiRemaining} left • 1K output'
            '${formattedReset != null ? ' • Resets $formattedReset' : ''}';
      case QuotaUiState.disabled:
      case QuotaUiState.exhausted:
        text =
            'Each generation or variant uses 1 credit. '
            'Today: ${widget.controller.dailyAiRemaining}/${widget.controller.dailyAiLimit} • Shared beta: ${widget.controller.monthlyAiRemaining} left'
            '${formattedReset != null ? ' • Resets $formattedReset' : ''}';
      case QuotaUiState.loading:
        text = 'Checking AI quota before enabling live generation…';
      case QuotaUiState.error:
        text = 'AI status unavailable. Retry above to check your live quota.';
      case QuotaUiState.standardEditor:
        text =
            'Starter templates, layered editing, effects, and SVG/PNG exports are ready in your workspace. Cloud AI generation is not enabled for this beta group.';
      case QuotaUiState.offline:
      case QuotaUiState.reviewer:
        text =
            'Layer editing and SVG/PNG exports remain available in your signed-in workspace. Invited Google accounts unlock live 1K AI generation.';
    }

    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: p.studioBackdrop,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: p.border),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              text,
              style: TextStyle(
                color: p.secondaryInk,
                fontSize: 12,
                height: 1.4,
              ),
            ),
          ),
          if (quotaState == QuotaUiState.ready)
            IconButton(
              key: const Key('intake-quota-inline-refresh-button'),
              tooltip: 'Refresh status (0 credits)',
              onPressed: _isSubmitting ? null : _refreshQuotaStatus,
              icon: Icon(
                Icons.refresh,
                size: 18,
                color: p.secondaryInk,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildOneKBadge(PeelPalette p) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      decoration: BoxDecoration(
        color: p.studioSurface,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: p.borderStrong),
      ),
      child: Text(
        '1K',
        style: TextStyle(
          color: p.primaryInk,
          fontSize: 12,
          fontWeight: FontWeight.w800,
        ),
      ),
    );
  }

  Widget _buildGatedBanner({
    required PeelPalette p,
    required Key key,
    required String title,
    required String body,
  }) {
    return Container(
      key: key,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: p.goldSoft,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.peelGold),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Icon(
            Icons.info_outline,
            color: p.primaryInk,
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  title,
                  style: TextStyle(
                    color: p.primaryInk,
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  body,
                  style: TextStyle(
                    color: p.primaryInk,
                    fontSize: 13,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSubmittingCard({
    required PeelPalette p,
    required String label,
  }) {
    return Semantics(
      liveRegion: true,
      child: Container(
        key: const Key('intake-loading-banner'),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: p.studioIndigoSoft,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: p.studioIndigo),
        ),
        child: Row(
          children: <Widget>[
            SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(
                strokeWidth: 2.4,
                color: p.studioIndigo,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                label,
                style: TextStyle(
                  color: p.primaryInk,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  height: 1.35,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBackgroundJobStatusCard({
    required PeelPalette p,
    required GenerateJobSummary job,
    required bool isPeel,
    required bool canRetry,
    required VoidCallback onRetry,
  }) {
    if (job.status == GenerateJobStatus.failed) {
      return _buildErrorBanner(
        p: p,
        bannerKey: Key(
          isPeel ? 'intake-peel-job-failed-banner' : 'intake-generate-job-failed-banner',
        ),
        retryKey: Key(
          isPeel ? 'intake-peel-job-retry-button' : 'intake-generate-job-retry-button',
        ),
        message: job.errorMessage ??
            'This background generation did not finish. You can try again with a new request.',
        onRetry: canRetry ? onRetry : null,
      );
    }

    if (job.status == GenerateJobStatus.succeeded) {
      return Semantics(
        liveRegion: true,
        child: Container(
          key: const Key('intake-background-job-card'),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: p.goldSoft,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: p.peelGold),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(
                    Icons.check_circle_outline,
                    color: p.successDark,
                    size: 20,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Ready to edit',
                      style: TextStyle(
                        color: p.primaryInk,
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Text(
                job.promptPreview,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: p.secondaryInk,
                  fontSize: 13,
                ),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: <Widget>[
                  FilledButton.icon(
                    key: const Key('intake-job-open-editor-button'),
                    onPressed: _isOpeningJob
                        ? null
                        : () => _openCompletedJob(job.jobId),
                    icon: const Icon(Icons.edit_outlined, size: 18),
                    label: Text(
                      _isOpeningJob ? 'Opening Editor\u2026' : 'Open in Editor',
                    ),
                  ),
                  OutlinedButton(
                    key: const Key('intake-job-back-to-projects-button'),
                    onPressed: widget.onBackToProjects,
                    child: const Text('Back to Projects'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    final String statusLabel = job.status == GenerateJobStatus.queued
        ? 'Queued'
        : 'Working in background';
    final String? pausedNotice = widget.controller.jobsError;

    return Semantics(
      liveRegion: true,
      child: Container(
        key: const Key('intake-background-job-card'),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: p.studioIndigoSoft,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: p.studioIndigo),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(
                    strokeWidth: 2.4,
                    color: p.studioIndigo,
                  ),
                ),
                const SizedBox(width: 10),
                Flexible(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: p.studioSurface,
                      borderRadius: BorderRadius.circular(999),
                      border: Border.all(color: p.studioIndigo),
                    ),
                    child: Text(
                      statusLabel,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: p.primaryInk,
                        fontSize: 12,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              job.promptPreview,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: p.primaryInk,
                fontSize: 14,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Working in the background \u2014 you can switch apps, lock your screen, or return to Projects. Your design will be waiting when it\u2019s ready.',
              style: TextStyle(
                color: p.primaryInk,
                fontSize: 13,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              'Completed background designs stay available for 24 hours \u2014 open and save or export to keep them.',
              style: TextStyle(
                color: p.secondaryInk,
                fontSize: 12,
                height: 1.35,
              ),
            ),
            if (pausedNotice != null) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                pausedNotice,
                style: TextStyle(
                  color: p.destructive,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
            const SizedBox(height: 12),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: <Widget>[
                OutlinedButton.icon(
                  key: const Key('intake-job-back-to-projects-button'),
                  onPressed: widget.onBackToProjects,
                  icon: const Icon(Icons.arrow_back, size: 18),
                  label: const Text('Back to Projects'),
                ),
                TextButton.icon(
                  key: const Key('intake-job-check-status-button'),
                  onPressed: _isCheckingJobStatus
                      ? null
                      : () => _checkTrackedJobStatus(job.jobId),
                  icon: const Icon(Icons.refresh, size: 18),
                  label: Text(
                    _isCheckingJobStatus
                        ? 'Checking\u2026'
                        : 'Refresh status (0 credits)',
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildErrorBanner({
    required PeelPalette p,
    required Key bannerKey,
    required Key retryKey,
    required String message,
    VoidCallback? onRetry,
  }) {
    return Semantics(
      liveRegion: true,
      child: Container(
        key: bannerKey,
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: p.destructiveSoft,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: p.destructiveAccent),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(
                  Icons.error_outline,
                  color: p.destructive,
                  size: 18,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    message,
                    style: TextStyle(
                      color: p.destructive,
                      fontSize: 13,
                      height: 1.35,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            if (onRetry != null) ...<Widget>[
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton.icon(
                  key: retryKey,
                  onPressed: onRetry,
                  icon: const Icon(Icons.refresh, size: 16),
                  label: const Text('Try Again (1 credit)'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _StarterCompositionTile extends StatelessWidget {
  const _StarterCompositionTile({
    required this.title,
    required this.subtitle,
    required this.ratio,
    required this.onUse,
  });

  final String title;
  final String subtitle;
  final String ratio;
  final VoidCallback onUse;

  @override
  Widget build(BuildContext context) {
    final PeelPalette p = context.peel;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          children: <Widget>[
            Container(
              width: 48,
              height: 44,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                color: p.goldSoft,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: p.peelGold),
              ),
              child: Text(
                ratio,
                style: TextStyle(
                  color: p.primaryInk,
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(
                    title,
                    style: TextStyle(
                      color: p.primaryInk,
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    subtitle,
                    style: TextStyle(
                      color: p.secondaryInk,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 10),
            FilledButton(
              onPressed: onUse,
              child: const Text('Open'),
            ),
          ],
        ),
      ),
    );
  }
}
