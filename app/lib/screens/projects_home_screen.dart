import 'package:flutter/material.dart';

import '../models/project_model.dart';
import '../services/generate_service.dart';
import '../state/studio_controller.dart';
import '../theme/peel_theme.dart';
import '../widgets/layered_canvas.dart';
import '../widgets/peel_logo_mark.dart';
import '../widgets/quota_badge.dart';

/// Screen 2 — Projects Home, Background Generations & Social Preset Picker.
class ProjectsHomeScreen extends StatefulWidget {
  const ProjectsHomeScreen({
    super.key,
    required this.controller,
    required this.onOpenEditor,
    required this.onOpenIntake,
    required this.onSignOut,
    this.onRefreshQuota,
    this.generateService,
    this.onOpenLayerEditJob,
    this.onOpenSettings,
    this.hideAiAndQuota = false,
    this.accountSubtitle,
  });

  final StudioController controller;
  final VoidCallback onOpenEditor;
  final VoidCallback onOpenIntake;
  final VoidCallback onSignOut;
  final Future<void> Function()? onRefreshQuota;
  final GenerateService? generateService;
  final ValueChanged<String>? onOpenLayerEditJob;
  final VoidCallback? onOpenSettings;
  final bool hideAiAndQuota;
  final String? accountSubtitle;

  @override
  State<ProjectsHomeScreen> createState() => _ProjectsHomeScreenState();
}

class _ProjectsHomeScreenState extends State<ProjectsHomeScreen> {
  String? _openingJobId;
  String? _checkingJobId;

  StudioController get controller => widget.controller;
  VoidCallback get onOpenEditor => widget.onOpenEditor;
  VoidCallback get onOpenIntake => widget.onOpenIntake;
  VoidCallback get onSignOut => widget.onSignOut;
  Future<void> Function()? get onRefreshQuota => widget.onRefreshQuota;
  GenerateService? get _generateService => widget.generateService;

  bool get _canSyncBackgroundJobs =>
      !widget.hideAiAndQuota &&
      controller.isGoogleBetaSession &&
      _generateService != null &&
      _generateService!.isConfigured;

  @override
  void initState() {
    super.initState();
    if (_canSyncBackgroundJobs) {
      Future<void>.microtask(_refreshBackgroundJobs);
    }
  }

  Future<void> _refreshBackgroundJobs() async {
    final GenerateService? service = _generateService;
    if (!mounted || service == null || !_canSyncBackgroundJobs) return;
    await controller.syncBackgroundJobs(service);
  }

  Future<void> _checkSingleJob(String jobId) async {
    final GenerateService? service = _generateService;
    if (!mounted || service == null || _checkingJobId == jobId) return;
    setState(() => _checkingJobId = jobId);
    await controller.pollBackgroundJob(service, jobId, manual: true);
    if (!mounted) return;
    setState(() => _checkingJobId = null);
  }

  Future<void> _openCompletedJob(GenerateJobSummary job) async {
    final GenerateService? service = _generateService;
    if (!mounted || service == null || _openingJobId != null) return;
    setState(() => _openingJobId = job.jobId);

    if (job.mode == GenerateMode.layerEdit) {
      final String? editedPng = await controller.fetchLayerEditResultPngBase64(
        service,
        job.jobId,
      );
      if (!mounted) return;
      setState(() => _openingJobId = null);
      if (editedPng == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              controller.jobsError ??
                  'We couldn\u2019t load that layer edit right now. Tap Refresh and try again.',
            ),
          ),
        );
        return;
      }

      final bool targetExists = controller.findTargetImageLayer(
            projectId: job.targetProjectId,
            layerId: job.targetLayerId,
          ) !=
          null;
      if (targetExists &&
          job.targetProjectId != null &&
          job.targetLayerId != null) {
        controller.openProject(job.targetProjectId!);
        controller.selectLayer(job.targetLayerId!);
        if (widget.onOpenLayerEditJob != null) {
          widget.onOpenLayerEditJob!(job.jobId);
        } else {
          onOpenEditor();
        }
      } else {
        await _showOrphanLayerEditDialog(context, service, job);
      }
      return;
    }

    final StudioProject? project =
        await controller.openCompletedJobInEditor(service, job.jobId);
    if (!mounted) return;
    setState(() => _openingJobId = null);
    if (project != null) {
      onOpenEditor();
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            controller.jobsError ??
                'We couldn\u2019t open that generated design right now. Tap Refresh and try again.',
          ),
        ),
      );
    }
  }

  Future<void> _showOrphanLayerEditDialog(
    BuildContext context,
    GenerateService service,
    GenerateJobSummary job,
  ) {
    final String layerName = job.targetLayerName ?? 'Image Layer';
    return showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) {
        return AlertDialog(
          key: const Key('projects-orphan-layer-edit-dialog'),
          title: const Text('Original Layer Not Found Locally'),
          content: Text(
            'The original project or "$layerName" layer isn\u2019t in your local workspace anymore. '
            'You can open the edited layer as a standalone design without changing any existing projects, or discard it.',
            style: const TextStyle(height: 1.45, fontSize: 14),
          ),
          actions: <Widget>[
            TextButton(
              key: const Key('projects-orphan-discard-button'),
              onPressed: () {
                controller.dismissBackgroundJob(job.jobId);
                Navigator.of(dialogContext).pop();
              },
              child: const Text('Discard'),
            ),
            FilledButton(
              key: const Key('projects-orphan-standalone-button'),
              onPressed: () async {
                final StudioProject? created =
                    await controller.openLayerEditAsStandaloneProject(
                  service,
                  job.jobId,
                );
                if (!dialogContext.mounted) return;
                Navigator.of(dialogContext).pop();
                if (created != null && mounted) {
                  onOpenEditor();
                }
              },
              child: const Text('Open as Standalone Design'),
            ),
          ],
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: controller,
      builder: (BuildContext context, _) {
        final PeelPalette p = context.peel;
        final double width = MediaQuery.sizeOf(context).width;
        final bool isCompact = width < PeelTheme.desktopBreakpoint;
        final bool isNarrow = width < 400;
        final double horizontalPadding = isNarrow ? 12 : (isCompact ? 16 : 32);
        final List<StudioProject> displayedProjects =
            controller.showEmptyStatePreview
                ? const <StudioProject>[]
                : controller.projects;

        return Scaffold(
          backgroundColor: p.studioBackdrop,
          appBar: AppBar(
            titleSpacing: isNarrow ? 12 : null,
            title: PeelWordmark(
              markSize: isNarrow ? 24 : 28,
              fontSize: isNarrow ? 16 : 17,
            ),
            actions: <Widget>[
              if (!isCompact && !widget.hideAiAndQuota)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: QuotaBadge(
                    compact: false,
                    state: controller.quotaUiState,
                    dailyRemaining: controller.dailyAiRemaining,
                    dailyLimit: controller.dailyAiLimit,
                    monthlyRemaining: controller.monthlyAiRemaining,
                    resetAt: controller.quotaResetAt,
                    onTap: () => _showQuotaInfoDialog(context),
                  ),
                ),
              if (!isCompact && !widget.hideAiAndQuota)
                const SizedBox(width: 4),
              IconButton(
                key: const Key('home-settings-button'),
                tooltip: 'Settings',
                padding: isNarrow ? EdgeInsets.zero : null,
                style: IconButton.styleFrom(
                  minimumSize: const Size(
                    PeelTheme.minTouchTarget,
                    PeelTheme.minTouchTarget,
                  ),
                ),
                icon: const Icon(Icons.settings_outlined),
                onPressed: widget.onOpenSettings,
              ),
              Padding(
                padding: EdgeInsets.only(right: isNarrow ? 2 : 4),
                child: IconButton(
                  tooltip: 'Sign out',
                  padding: isNarrow ? EdgeInsets.zero : null,
                  style: IconButton.styleFrom(
                    minimumSize: const Size(
                      PeelTheme.minTouchTarget,
                      PeelTheme.minTouchTarget,
                    ),
                  ),
                  icon: const Icon(Icons.logout_outlined),
                  onPressed: onSignOut,
                ),
              ),
            ],
          ),
          body: SafeArea(
            child: CustomScrollView(
              slivers: <Widget>[
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.fromLTRB(
                      horizontalPadding,
                      20,
                      horizontalPadding,
                      16,
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        if (isCompact && !widget.hideAiAndQuota) ...<Widget>[
                          QuotaBadge(
                            compact: true,
                            state: controller.quotaUiState,
                            dailyRemaining: controller.dailyAiRemaining,
                            dailyLimit: controller.dailyAiLimit,
                            monthlyRemaining: controller.monthlyAiRemaining,
                            resetAt: controller.quotaResetAt,
                            onTap: () => _showQuotaInfoDialog(context),
                          ),
                          const SizedBox(height: 12),
                        ],
                        Wrap(
                          spacing: 12,
                          runSpacing: 12,
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: <Widget>[
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: <Widget>[
                                Text(
                                  'Your Projects',
                                  style: TextStyle(
                                    color: p.primaryInk,
                                    fontSize: 24,
                                    fontWeight: FontWeight.w800,
                                    letterSpacing: -0.4,
                                  ),
                                ),
                                const SizedBox(height: 4),
                                Text(
                                  widget.accountSubtitle ??
                                      (controller.isAppleBetaSession
                                          ? 'Signed in with Apple • Private workspace'
                                          : 'Signed in as ${controller.authSession?.accountLabel ?? 'beta creator'} • Private workspace'),
                                  style: TextStyle(
                                    color: p.secondaryInk,
                                    fontSize: 13,
                                  ),
                                ),
                              ],
                            ),
                            Wrap(
                              spacing: 10,
                              runSpacing: 10,
                              children: <Widget>[
                                if (!widget.hideAiAndQuota)
                                  OutlinedButton.icon(
                                    key: const Key('home-open-intake-button'),
                                    onPressed: onOpenIntake,
                                    icon: const Icon(
                                      Icons.auto_awesome_outlined,
                                      size: 18,
                                    ),
                                    label: const Text('AI / Peel Intake'),
                                  ),
                                FilledButton.icon(
                                  key: const Key('home-new-design-button'),
                                  onPressed: () =>
                                      _showNewDesignPresetSheet(context),
                                  icon: const Icon(Icons.add, size: 18),
                                  label: const Text('New Design'),
                                ),
                              ],
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        if (!widget.hideAiAndQuota &&
                            controller.isGoogleBetaSession &&
                            (controller.backgroundJobs.isNotEmpty ||
                                controller.jobsError != null)) ...<Widget>[
                          _buildBackgroundJobsSection(context),
                          const SizedBox(height: 18),
                        ] else if (_canSyncBackgroundJobs) ...<Widget>[
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              key: const Key('projects-jobs-refresh-button'),
                              onPressed: controller.isLoadingJobs
                                  ? null
                                  : _refreshBackgroundJobs,
                              icon: const Icon(Icons.refresh, size: 18),
                              label: Text(
                                controller.isLoadingJobs
                                    ? 'Checking background designs\u2026'
                                    : 'Refresh background designs',
                              ),
                            ),
                          ),
                          const SizedBox(height: 8),
                        ],
                        MergeSemantics(
                          child: Row(
                            children: <Widget>[
                              Flexible(
                                child: Text(
                                  'Preview empty state',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: p.secondaryInk,
                                    fontSize: 13,
                                    fontWeight: FontWeight.w500,
                                  ),
                                ),
                              ),
                              const SizedBox(width: 8),
                              Switch.adaptive(
                                value: controller.showEmptyStatePreview,
                                onChanged: controller.toggleEmptyStatePreview,
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (displayedProjects.isEmpty)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: _buildEmptyState(context),
                  )
                else
                  SliverPadding(
                    padding: EdgeInsets.fromLTRB(
                      horizontalPadding,
                      0,
                      horizontalPadding,
                      32,
                    ),
                    sliver: SliverGrid(
                      gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                        maxCrossAxisExtent: isCompact ? 420 : 340,
                        mainAxisSpacing: 16,
                        crossAxisSpacing: 16,
                        childAspectRatio: 0.86,
                      ),
                      delegate: SliverChildBuilderDelegate(
                        (BuildContext context, int index) {
                          final StudioProject project =
                              displayedProjects[index];
                          return _ProjectCard(
                            project: project,
                            onOpen: () {
                              controller.openProject(project.id);
                              onOpenEditor();
                            },
                            onDelete: () =>
                                _confirmDeleteProject(context, project),
                          );
                        },
                        childCount: displayedProjects.length,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildBackgroundJobsSection(BuildContext context) {
    final PeelPalette p = context.peel;
    final List<GenerateJobSummary> jobs = controller.backgroundJobs;
    final String? jobsError = controller.jobsError;

    return Container(
      key: const Key('projects-background-jobs-section'),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: p.studioSurface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: p.borderStrong),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  'Background Generations',
                  style: TextStyle(
                    color: p.primaryInk,
                    fontSize: 16,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              if (_canSyncBackgroundJobs)
                TextButton.icon(
                  key: const Key('projects-jobs-refresh-button'),
                  onPressed: controller.isLoadingJobs
                      ? null
                      : _refreshBackgroundJobs,
                  icon: const Icon(Icons.refresh, size: 18),
                  label: Text(
                    controller.isLoadingJobs ? 'Refreshing\u2026' : 'Refresh',
                  ),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'Completed background designs stay available for 24 hours \u2014 open and save or export to keep them.',
            style: TextStyle(
              color: p.secondaryInk,
              fontSize: 12,
              height: 1.35,
            ),
          ),
          if (jobsError != null) ...<Widget>[
            const SizedBox(height: 8),
            Semantics(
              liveRegion: true,
              child: Container(
                key: const Key('projects-jobs-error-banner'),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: p.goldSoft,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: p.peelGold),
                ),
                child: Row(
                  children: <Widget>[
                    Icon(
                      Icons.wifi_off_outlined,
                      color: p.primaryInk,
                      size: 18,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        jobsError,
                        style: TextStyle(
                          color: p.primaryInk,
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
          for (final GenerateJobSummary job in jobs) ...<Widget>[
            const SizedBox(height: 10),
            _buildBackgroundJobCard(p, job),
          ],
        ],
      ),
    );
  }

  Widget _buildBackgroundJobCard(PeelPalette p, GenerateJobSummary job) {
    final String modeLabel = switch (job.mode) {
      GenerateMode.rasterDecompose => 'PNG Layers',
      GenerateMode.layerEdit =>
        'Layer Edit \u2022 ${job.targetLayerName ?? 'Image Layer'}',
      GenerateMode.svgLayering => 'SVG Layers',
    };
    final String metaLine = '$modeLabel \u2022 ${job.aspectRatio}'
        '${job.layerCount != null ? ' \u2022 ${job.layerCount} layers' : ''}';

    final String statusLabel;
    final Color badgeBg;
    final Color badgeBorder;
    final Color badgeInk;
    switch (job.status) {
      case GenerateJobStatus.queued:
        statusLabel = 'Queued';
        badgeBg = p.studioIndigoSoft;
        badgeBorder = p.studioIndigo;
        badgeInk = p.primaryInk;
      case GenerateJobStatus.running:
        statusLabel = 'Generating';
        badgeBg = p.studioIndigoSoft;
        badgeBorder = p.studioIndigo;
        badgeInk = p.primaryInk;
      case GenerateJobStatus.succeeded:
        statusLabel = 'Ready to edit';
        badgeBg = p.goldSoft;
        badgeBorder = p.peelGold;
        badgeInk = p.primaryInk;
      case GenerateJobStatus.failed:
        statusLabel = 'Failed';
        badgeBg = p.destructiveSoft;
        badgeBorder = p.destructiveAccent;
        badgeInk = p.destructive;
    }

    final bool isOpening = _openingJobId == job.jobId;
    final bool isChecking = _checkingJobId == job.jobId;

    return Semantics(
      liveRegion: job.status.isActive || job.status == GenerateJobStatus.failed,
      child: Container(
        key: Key('projects-job-card-${job.jobId}'),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: p.studioBackdrop,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: p.border),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: <Widget>[
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 4,
                  ),
                  decoration: BoxDecoration(
                    color: badgeBg,
                    borderRadius: BorderRadius.circular(999),
                    border: Border.all(color: badgeBorder),
                  ),
                  child: Text(
                    statusLabel,
                    style: TextStyle(
                      color: badgeInk,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
                Text(
                  metaLine,
                  style: TextStyle(
                    color: p.secondaryInk,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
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
            if (job.status.isActive) ...<Widget>[
              const SizedBox(height: 4),
              Text(
                'Safe to switch apps or lock screen',
                style: TextStyle(
                  color: p.secondaryInk,
                  fontSize: 12,
                ),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                key: Key('projects-job-check-${job.jobId}'),
                onPressed: isChecking ? null : () => _checkSingleJob(job.jobId),
                icon: const Icon(Icons.refresh, size: 18),
                label: Text(isChecking ? 'Checking\u2026' : 'Check Status'),
              ),
            ] else if (job.status == GenerateJobStatus.succeeded) ...<Widget>[
              const SizedBox(height: 10),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: <Widget>[
                  FilledButton.icon(
                    key: Key('projects-job-open-${job.jobId}'),
                    onPressed: isOpening
                        ? null
                        : () => _openCompletedJob(job),
                    icon: const Icon(Icons.edit_outlined, size: 18),
                    label: Text(
                      isOpening
                          ? 'Opening\u2026'
                          : (job.mode == GenerateMode.layerEdit
                              ? 'Review & Apply'
                              : 'Open in Editor'),
                    ),
                  ),
                  TextButton(
                    key: Key('projects-job-dismiss-${job.jobId}'),
                    onPressed: () =>
                        controller.dismissBackgroundJob(job.jobId),
                    child: const Text('Dismiss'),
                  ),
                ],
              ),
            ] else ...<Widget>[
              const SizedBox(height: 6),
              Text(
                job.errorMessage ??
                    'This generation did not finish. You can try again with a new request.',
                style: TextStyle(
                  color: p.destructive,
                  fontSize: 13,
                  height: 1.35,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 10),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: <Widget>[
                  OutlinedButton.icon(
                    key: Key('projects-job-retry-${job.jobId}'),
                    onPressed: onOpenIntake,
                    icon: const Icon(Icons.auto_awesome_outlined, size: 18),
                    label: const Text('Try Again'),
                  ),
                  TextButton(
                    key: Key('projects-job-dismiss-${job.jobId}'),
                    onPressed: () =>
                        controller.dismissBackgroundJob(job.jobId),
                    child: const Text('Dismiss'),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    final PeelPalette p = context.peel;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 420),
          child: Card(
            child: Padding(
              padding: const EdgeInsets.all(28),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  const PeelLogoMark(size: 52),
                  const SizedBox(height: 16),
                  Text(
                    'No designs yet',
                    style: TextStyle(
                      color: p.primaryInk,
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    widget.hideAiAndQuota
                        ? 'Start with a social preset canvas to build layered graphics.'
                        : 'Start with a social preset canvas or peel a multi-layer starter composition.',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: p.secondaryInk,
                      fontSize: 14,
                      height: 1.4,
                    ),
                  ),
                  const SizedBox(height: 20),
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    alignment: WrapAlignment.center,
                    children: <Widget>[
                      FilledButton.icon(
                        onPressed: () => _showNewDesignPresetSheet(context),
                        icon: const Icon(Icons.add),
                        label: const Text('New Design'),
                      ),
                      if (!widget.hideAiAndQuota)
                        OutlinedButton.icon(
                          onPressed: onOpenIntake,
                          icon: const Icon(Icons.layers_outlined),
                          label: const Text('Starter Peel Intake'),
                        ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _showNewDesignPresetSheet(BuildContext context) {
    final PeelPalette p = context.peel;
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: p.studioSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (BuildContext sheetContext) {
        final PeelPalette sp = sheetContext.peel;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: <Widget>[
                Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: sp.borderStrong,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  'Choose a Social Preset',
                  style: TextStyle(
                    color: sp.primaryInk,
                    fontSize: 19,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  widget.hideAiAndQuota
                      ? 'Choose a social preset to create a blank layered canvas.'
                      : 'Create a blank layered canvas or jump to the AI / Starter Peel intake.',
                  style: TextStyle(
                    color: sp.secondaryInk,
                    fontSize: 13,
                  ),
                ),
                const SizedBox(height: 16),
                for (final AspectPreset preset in AspectPreset.values)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(12),
                      onTap: () {
                        Navigator.of(sheetContext).pop();
                        controller.createBlankProject(preset);
                        onOpenEditor();
                      },
                      child: Container(
                        constraints: const BoxConstraints(minHeight: 56),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 12,
                        ),
                        decoration: BoxDecoration(
                          border: Border.all(color: sp.border),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Row(
                          children: <Widget>[
                            Container(
                              width: 44,
                              height: 36,
                              alignment: Alignment.center,
                              decoration: BoxDecoration(
                                color: sp.goldSoft,
                                borderRadius: BorderRadius.circular(8),
                                border: Border.all(color: sp.peelGold),
                              ),
                              child: Text(
                                preset.ratioLabel,
                                style: TextStyle(
                                  color: sp.primaryInk,
                                  fontSize: 12,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: <Widget>[
                                  Text(
                                    preset.label,
                                    style: TextStyle(
                                      color: sp.primaryInk,
                                      fontSize: 14,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                  Text(
                                    '${preset.dimensionsLabel} • ${preset.useCase}',
                                    style: TextStyle(
                                      color: sp.secondaryInk,
                                      fontSize: 12,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Icon(
                              Icons.arrow_forward_ios,
                              size: 14,
                              color: sp.mutedSlate,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                if (!widget.hideAiAndQuota) ...<Widget>[
                  const SizedBox(height: 6),
                  OutlinedButton.icon(
                    onPressed: () {
                      Navigator.of(sheetContext).pop();
                      onOpenIntake();
                    },
                    icon: const Icon(Icons.auto_awesome_outlined, size: 18),
                    label: const Text('Open AI Generate / Starter Peel Intake'),
                  ),
                ],
              ],
            ),
          ),
        );
      },
    );
  }

  Future<void> _confirmDeleteProject(
    BuildContext context,
    StudioProject project,
  ) {
    return showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) {
        final ColorScheme colorScheme = Theme.of(dialogContext).colorScheme;
        return AlertDialog(
          title: const Text('Delete design?'),
          content: Text(
            'Delete "${project.title}" from your local workspace? This cannot be undone.',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: colorScheme.error,
                foregroundColor: colorScheme.onError,
              ),
              onPressed: () {
                Navigator.of(dialogContext).pop();
                controller.deleteProject(project.id);
              },
              child: const Text('Delete'),
            ),
          ],
        );
      },
    );
  }

  Future<void> _showQuotaInfoDialog(BuildContext context) {
    return showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) {
        return ListenableBuilder(
          listenable: controller,
          builder: (BuildContext _, Widget? child) {
            final QuotaUiState state = controller.quotaUiState;
            final String? formattedReset =
                GenerateService.formatResetTimeUtc(controller.quotaResetAt);
            final String statusLine = switch (state) {
              QuotaUiState.offline => 'Cloud AI Unavailable',
              QuotaUiState.reviewer => 'Reviewer Demo (AI Disabled)',
              QuotaUiState.standardEditor => 'Standard Editor (Apple Beta)',
              QuotaUiState.loading => 'Checking AI quota…',
              QuotaUiState.error => 'AI status unavailable',
              QuotaUiState.disabled => 'AI generation paused',
              QuotaUiState.exhausted => 'AI generation limit reached',
              QuotaUiState.ready => 'Cloud AI Ready',
            };

            final List<String> lines = <String>[
              '• Status: $statusLine',
            ];
            if (state == QuotaUiState.standardEditor) {
              lines.add(
                '• Layered editing, starter templates, effects, and SVG/PNG exports are ready in your workspace.',
              );
              lines.add(
                '• Cloud AI generation is reserved for invited Google beta accounts.',
              );
            } else {
              if (state == QuotaUiState.ready ||
                  state == QuotaUiState.disabled ||
                  state == QuotaUiState.exhausted) {
                lines.add(
                  '• Daily remaining: ${controller.dailyAiRemaining} of ${controller.dailyAiLimit} generations today',
                );
                lines.add(
                  '• Shared beta capacity: ${controller.monthlyAiRemaining} generations left this month',
                );
                if (formattedReset != null) {
                  lines.add('• Next daily reset: $formattedReset');
                }
                if (controller.quotaFailClosedReason != null &&
                    state != QuotaUiState.ready) {
                  lines.add('• Note: ${controller.quotaFailClosedReason!}');
                }
              } else if (state == QuotaUiState.error &&
                  controller.quotaStatusError != null) {
                lines.add('• ${controller.quotaStatusError!}');
              } else if (state == QuotaUiState.offline ||
                  state == QuotaUiState.reviewer) {
                lines.add(
                  '• Invited Google accounts get up to 15 1K AI generations per day within the shared beta cap.',
                );
              }
              lines.add('• Resolution: 1K output');
              lines.add(
                '• Local editing, SVG export, and PNG export work offline with no quota cost.',
              );
            }

            return AlertDialog(
              title: const Text('AI Quota & Studio Limits'),
              content: Text(
                lines.join('\n'),
                style: const TextStyle(height: 1.5, fontSize: 14),
              ),
              actions: <Widget>[
                if (controller.isGoogleBetaSession && onRefreshQuota != null)
                  TextButton.icon(
                    onPressed: state == QuotaUiState.loading
                        ? null
                        : () => onRefreshQuota!(),
                    icon: const Icon(Icons.refresh, size: 18),
                    label: const Text('Refresh'),
                  ),
                FilledButton(
                  onPressed: () => Navigator.of(dialogContext).pop(),
                  child: const Text('Got it'),
                ),
              ],
            );
          },
        );
      },
    );
  }
}

class _ProjectCard extends StatelessWidget {
  const _ProjectCard({
    required this.project,
    required this.onOpen,
    required this.onDelete,
  });

  final StudioProject project;
  final VoidCallback onOpen;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final PeelPalette p = context.peel;
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onOpen,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Expanded(
              child: Container(
                color: p.studioBackdrop,
                padding: const EdgeInsets.all(14),
                child: Center(
                  child: LayeredCanvas(
                    project: project,
                    selectedLayerId: null,
                    repaintKey: null,
                    interactive: false,
                    onSelectLayer: (String? id) {},
                    onBeginGesture: () {},
                    onMoveLayer: (String id, double dx, double dy) {},
                    onResizeLayer: (String id, double w, double h) {},
                    onRotateLayer: (String id, double deg) {},
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          project.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            color: p.primaryInk,
                            fontSize: 14,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '${project.preset.label} • ${project.layers.length} layers',
                          style: TextStyle(
                            color: p.secondaryInk,
                            fontSize: 12,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: 'Delete ${project.title}',
                    icon: Icon(
                      Icons.delete_outline,
                      color: p.destructive,
                      size: 20,
                    ),
                    onPressed: onDelete,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
