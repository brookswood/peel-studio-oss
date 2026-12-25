import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../models/project_model.dart';
import '../services/export_share_service.dart';
import '../services/generate_service.dart';
import '../state/studio_controller.dart';
import '../theme/peel_theme.dart';
import '../widgets/legal_dialogs.dart';

/// Screen 5 — Export & Quota Drawer / Sheet.
///
/// Provides:
/// - Real local standalone SVG export with live preview, Copy-to-Clipboard, and Save/Share
/// - Real local PNG export (1x / 2x) via `RepaintBoundary.toImage` with Save/Share
/// - Live AI Quota & Studio Limits panel (fail-closed) with clear 1-credit pricing copy
/// - One-tap project deletion with accessible confirmation dialog
/// - Return to Sign-In & Privacy Policy / Terms of Service links
class ExportDrawerSheet extends StatefulWidget {
  const ExportDrawerSheet({
    super.key,
    required this.controller,
    required this.canvasRepaintKey,
    required this.onProjectDeleted,
    required this.onReturnToSignIn,
    this.shareHandler,
    this.onOpenSettings,
    this.hideAiAndQuota = false,
    this.signOutLabel = 'Return to Sign-In',
    this.onOpenPrivacyPolicy,
    this.onOpenTermsOfService,
  });

  final StudioController controller;
  final GlobalKey canvasRepaintKey;
  final VoidCallback onProjectDeleted;
  final VoidCallback onReturnToSignIn;
  final ExportShareHandler? shareHandler;
  final VoidCallback? onOpenSettings;
  final bool hideAiAndQuota;
  final String signOutLabel;
  final VoidCallback? onOpenPrivacyPolicy;
  final VoidCallback? onOpenTermsOfService;

  @override
  State<ExportDrawerSheet> createState() => _ExportDrawerSheetState();
}

class _ExportDrawerSheetState extends State<ExportDrawerSheet> {
  String? _svgPreview;
  String? _exportFeedback;
  ExportShareOutcome? _feedbackOutcome;
  bool _isExportingPng = false;
  bool _isExportingSvg = false;
  bool _copiedSvg = false;

  ExportShareHandler get _effectiveShareHandler =>
      widget.shareHandler ?? ExportShareService.shareBytes;

  Rect? _resolveShareOrigin(BuildContext? buttonContext) {
    return ExportShareService.sharePositionOriginFromContext(buttonContext) ??
        ExportShareService.sharePositionOriginFromContext(context);
  }

  void _generateSvg() {
    final String svg = widget.controller.exportActiveProjectSvg();
    setState(() {
      _svgPreview = svg;
      _copiedSvg = false;
      _feedbackOutcome = ExportShareOutcome.shared;
      _exportFeedback =
          'Generated layered SVG (${svg.length} chars) with <g> groups and live <text> nodes.';
    });
  }

  Future<void> _copySvgToClipboard() async {
    final String svg = _svgPreview ?? widget.controller.exportActiveProjectSvg();
    await Clipboard.setData(ClipboardData(text: svg));
    if (!mounted) return;
    setState(() {
      _svgPreview = svg;
      _copiedSvg = true;
      _feedbackOutcome = ExportShareOutcome.shared;
      _exportFeedback =
          'Copied layered SVG (${svg.length} chars) to clipboard.';
    });
  }

  Future<void> _shareSvg(BuildContext buttonContext) async {
    final StudioProject? project = widget.controller.activeProject;
    if (project == null) return;

    final Rect? shareOrigin = _resolveShareOrigin(buttonContext);
    final String svg = _svgPreview ?? widget.controller.exportActiveProjectSvg();
    final Uint8List svgBytes = Uint8List.fromList(utf8.encode(svg));
    final String fileName = sanitizeExportFileName(project.title, 'svg');

    setState(() {
      _isExportingSvg = true;
      _svgPreview = svg;
      _exportFeedback = null;
      _feedbackOutcome = null;
    });

    try {
      final ExportShareResult result = await _effectiveShareHandler(
        bytes: svgBytes,
        fileName: fileName,
        mimeType: 'image/svg+xml',
        subject: '${project.title} (SVG)',
        sharePositionOrigin: shareOrigin,
      );

      if (!mounted) return;
      final String kb = (svgBytes.length / 1024).toStringAsFixed(1);
      final String feedbackMessage = switch (result.outcome) {
        ExportShareOutcome.shared => 'Shared/saved SVG ($kb KB).',
        ExportShareOutcome.dismissed => 'SVG export cancelled.',
        ExportShareOutcome.unavailable => result.message,
        ExportShareOutcome.failed => result.message,
      };
      setState(() {
        _isExportingSvg = false;
        _feedbackOutcome = result.outcome;
        _exportFeedback = feedbackMessage;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _isExportingSvg = false;
        _feedbackOutcome = ExportShareOutcome.failed;
        _exportFeedback = 'SVG export failed: $error';
      });
    }
  }

  Future<void> _exportPng(double pixelRatio, BuildContext buttonContext) async {
    final StudioProject? project = widget.controller.activeProject;
    if (project == null) return;

    final Rect? shareOrigin = _resolveShareOrigin(buttonContext);

    setState(() {
      _isExportingPng = true;
      _exportFeedback = null;
      _feedbackOutcome = null;
    });
    try {
      final RenderObject? renderObject =
          widget.canvasRepaintKey.currentContext?.findRenderObject();
      if (renderObject is! RenderRepaintBoundary) {
        setState(() {
          _isExportingPng = false;
          _feedbackOutcome = ExportShareOutcome.failed;
          _exportFeedback =
              'Canvas render boundary is not ready yet. Try again after canvas paints.';
        });
        return;
      }

      final ui.Image image = await renderObject.toImage(pixelRatio: pixelRatio);
      final ByteData? byteData =
          await image.toByteData(format: ui.ImageByteFormat.png);
      final int imageWidth = image.width;
      final int imageHeight = image.height;
      image.dispose();

      if (!mounted) return;
      if (byteData == null) {
        setState(() {
          _isExportingPng = false;
          _feedbackOutcome = ExportShareOutcome.failed;
          _exportFeedback = 'PNG encoding returned no bytes.';
        });
        return;
      }

      final Uint8List pngBytes = byteData.buffer.asUint8List(
        byteData.offsetInBytes,
        byteData.lengthInBytes,
      );
      final String fileName = sanitizeExportFileName(project.title, 'png');
      final ExportShareResult result = await _effectiveShareHandler(
        bytes: pngBytes,
        fileName: fileName,
        mimeType: 'image/png',
        subject: '${project.title} (${pixelRatio.toInt()}x PNG)',
        sharePositionOrigin: shareOrigin,
      );

      if (!mounted) return;
      final String kb = (pngBytes.length / 1024).toStringAsFixed(1);
      final String feedbackMessage = switch (result.outcome) {
        ExportShareOutcome.shared =>
          'Shared/saved PNG (${imageWidth}x$imageHeight, $kb KB).',
        ExportShareOutcome.dismissed => 'PNG export cancelled.',
        ExportShareOutcome.unavailable => result.message,
        ExportShareOutcome.failed => result.message,
      };
      setState(() {
        _isExportingPng = false;
        _feedbackOutcome = result.outcome;
        _exportFeedback = feedbackMessage;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _isExportingPng = false;
        _feedbackOutcome = ExportShareOutcome.failed;
        _exportFeedback = 'PNG export failed: $error';
      });
    }
  }

  Future<void> _confirmDeleteProject(StudioProject project) async {
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) {
        final PeelPalette p = dialogContext.peel;
        return AlertDialog(
          title: const Text('Delete this project?'),
          content: Text(
            'Permanently delete "${project.title}" from your local workspace?',
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(
                backgroundColor: p.destructive,
                foregroundColor: Theme.of(dialogContext).colorScheme.onError,
              ),
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Delete Project'),
            ),
          ],
        );
      },
    );

    if (confirmed == true && mounted) {
      widget.controller.deleteProject(project.id);
      Navigator.of(context).pop();
      widget.onProjectDeleted();
    }
  }

  Widget _buildFeedbackBanner(PeelPalette p, String message) {
    final ExportShareOutcome outcome =
        _feedbackOutcome ?? ExportShareOutcome.shared;
    final (Color bgColor, Color borderColor, Color iconColor, IconData icon) =
        switch (outcome) {
      ExportShareOutcome.shared => (
          p.studioIndigoSoft,
          p.studioIndigo,
          p.studioIndigo,
          Icons.check_circle_outline,
        ),
      ExportShareOutcome.dismissed => (
          p.studioBackdrop,
          p.borderStrong,
          p.secondaryInk,
          Icons.info_outline,
        ),
      ExportShareOutcome.unavailable => (
          p.goldSoft,
          p.peelGoldHover,
          p.primaryInk,
          Icons.info_outline,
        ),
      ExportShareOutcome.failed => (
          p.destructiveSoft,
          p.destructiveAccent,
          p.destructive,
          Icons.error_outline,
        ),
    };

    return Semantics(
      liveRegion: true,
      child: Container(
        key: const Key('export-feedback-banner'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: borderColor),
        ),
        child: Row(
          children: <Widget>[
            Icon(
              icon,
              size: 18,
              color: iconColor,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                message,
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
    );
  }

  @override
  Widget build(BuildContext context) {
    final StudioProject? project = widget.controller.activeProject;
    if (project == null) {
      return const SizedBox.shrink();
    }
    final PeelPalette p = context.peel;

    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 28),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    'Export & Studio Settings',
                    style: TextStyle(
                      color: p.primaryInk,
                      fontSize: 19,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Close export drawer',
                  onPressed: () => Navigator.of(context).pop(),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            Text(
              '${project.title} • ${project.preset.label} (${project.preset.dimensionsLabel})',
              style: TextStyle(
                color: p.secondaryInk,
                fontSize: 13,
              ),
            ),
            if (widget.onOpenSettings != null) ...<Widget>[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                key: const Key('export-open-settings-button'),
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(PeelTheme.minTouchTarget, 46),
                ),
                onPressed: () {
                  Navigator.of(context).pop();
                  widget.onOpenSettings!();
                },
                icon: const Icon(Icons.settings_outlined, size: 18),
                label: const Text('Appearance & App Settings'),
              ),
            ],
            const SizedBox(height: 16),

            // 1. Real Local SVG Export
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Text(
                      'Layered SVG Export (Local)',
                      style: TextStyle(
                        color: p.primaryInk,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Exports standalone <svg> with <g id="..."> groups, embedded PNG <image> layers, and escaped live <text> elements.',
                      style: TextStyle(
                        color: p.secondaryInk,
                        fontSize: 12,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: <Widget>[
                        Builder(
                          builder: (BuildContext buttonContext) {
                            return FilledButton.icon(
                              key: const Key('export-share-svg-button'),
                              onPressed: _isExportingSvg
                                  ? null
                                  : () => _shareSvg(buttonContext),
                              icon: const Icon(
                                Icons.ios_share_outlined,
                                size: 18,
                              ),
                              label: const Text('Save / Share SVG'),
                            );
                          },
                        ),
                        OutlinedButton.icon(
                          key: const Key('export-svg-preview-button'),
                          onPressed: _generateSvg,
                          icon: const Icon(Icons.code, size: 18),
                          label: const Text('Generate SVG'),
                        ),
                        OutlinedButton.icon(
                          key: const Key('export-svg-copy-button'),
                          onPressed: _copySvgToClipboard,
                          icon: Icon(
                            _copiedSvg ? Icons.check : Icons.copy_outlined,
                            size: 18,
                          ),
                          label: Text(_copiedSvg ? 'Copied SVG' : 'Copy SVG'),
                        ),
                      ],
                    ),
                    if (_svgPreview != null) ...<Widget>[
                      const SizedBox(height: 12),
                      Container(
                        constraints: const BoxConstraints(maxHeight: 160),
                        padding: const EdgeInsets.all(10),
                        decoration: BoxDecoration(
                          color: p.isDark
                              ? p.studioBackdrop
                              : PeelColors.primaryInk,
                          borderRadius: BorderRadius.circular(10),
                          border: p.isDark ? Border.all(color: p.border) : null,
                        ),
                        child: SingleChildScrollView(
                          child: SelectableText(
                            _svgPreview!,
                            style: const TextStyle(
                              color: Color(0xFFE5E7EB),
                              fontFamily: 'monospace',
                              fontSize: 11,
                              height: 1.35,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 12),

            // 2. Real Local PNG Export (1x / 2x)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[
                    Text(
                      'PNG Raster Export (Local)',
                      style: TextStyle(
                        color: p.primaryInk,
                        fontSize: 15,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'Renders your active canvas into PNG bytes at 1x or crisp 2x resolution and opens Save / Share.',
                      style: TextStyle(
                        color: p.secondaryInk,
                        fontSize: 12,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: <Widget>[
                        Builder(
                          builder: (BuildContext buttonContext) {
                            return OutlinedButton.icon(
                              key: const Key('export-png-1x-button'),
                              onPressed: _isExportingPng
                                  ? null
                                  : () => _exportPng(1.0, buttonContext),
                              icon: const Icon(Icons.image_outlined, size: 18),
                              label: const Text('Save / Share 1x PNG'),
                            );
                          },
                        ),
                        Builder(
                          builder: (BuildContext buttonContext) {
                            return FilledButton.icon(
                              key: const Key('export-png-2x-button'),
                              onPressed: _isExportingPng
                                  ? null
                                  : () => _exportPng(2.0, buttonContext),
                              icon: const Icon(
                                Icons.high_quality_outlined,
                                size: 18,
                              ),
                              label: const Text('Save / Share 2x PNG'),
                            );
                          },
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),

            if (_exportFeedback != null) ...<Widget>[
              const SizedBox(height: 12),
              _buildFeedbackBanner(p, _exportFeedback!),
            ],
            const SizedBox(height: 12),

            // 3. Live AI Quota & Studio Limits Panel
            if (!widget.hideAiAndQuota) ...<Widget>[
              ListenableBuilder(
                listenable: widget.controller,
                builder: (BuildContext _, Widget? child) {
                  final QuotaUiState quotaState =
                      widget.controller.quotaUiState;
                  final String? formattedReset =
                      GenerateService.formatResetTimeUtc(
                    widget.controller.quotaResetAt,
                  );
                  final String statusLabel = switch (quotaState) {
                    QuotaUiState.offline => 'Cloud AI Unavailable',
                    QuotaUiState.reviewer => 'Reviewer Demo (AI Disabled)',
                    QuotaUiState.standardEditor =>
                      'Standard Editor (Apple Beta)',
                    QuotaUiState.loading => 'Checking AI quota…',
                    QuotaUiState.error => 'AI status unavailable',
                    QuotaUiState.disabled => 'Paused',
                    QuotaUiState.exhausted => 'Limit reached',
                    QuotaUiState.ready => 'Ready (Google Beta)',
                  };
                  final bool hasVerifiedCounts =
                      quotaState == QuotaUiState.ready ||
                          quotaState == QuotaUiState.disabled ||
                          quotaState == QuotaUiState.exhausted;

                  return Card(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          Row(
                            children: <Widget>[
                              Icon(
                                Icons.shield_outlined,
                                size: 18,
                                color: p.primaryInk,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                'AI Quota & Studio Limits',
                                style: TextStyle(
                                  color: p.primaryInk,
                                  fontSize: 15,
                                  fontWeight: FontWeight.w700,
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 10),
                          _quotaRow(p, 'Cloud AI Status', statusLabel),
                          if (hasVerifiedCounts) ...<Widget>[
                            _quotaRow(
                              p,
                              'Daily Remaining',
                              '${widget.controller.dailyAiRemaining} / ${widget.controller.dailyAiLimit} today',
                            ),
                            _quotaRow(
                              p,
                              'Shared Beta Left',
                              '${widget.controller.monthlyAiRemaining} this month',
                            ),
                            if (formattedReset != null)
                              _quotaRow(p, 'Next Reset', formattedReset),
                          ],
                          _quotaRow(p, 'Allowed Resolution', '1K output'),
                          _quotaRow(
                            p,
                            'AI Generation Cost',
                            '1 credit per generation, regeneration, or layer re-prompt',
                          ),
                          _quotaRow(
                            p,
                            'Local Effects & Export',
                            '0 credits (free)',
                          ),
                          const SizedBox(height: 6),
                          Text(
                            '1 credit = 1 daily + 1 shared pool credit per generation, regeneration, or layer re-prompt. Local effects, filters, and PNG/SVG export use 0 credits.',
                            style: TextStyle(
                              color: p.secondaryInk,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
              const SizedBox(height: 16),
            ] else
              const SizedBox(height: 4),

            // 4. Project Deletion & Session Actions
            OutlinedButton.icon(
              key: const Key('export-delete-project-button'),
              style: OutlinedButton.styleFrom(
                foregroundColor: p.destructive,
                side: BorderSide(color: p.destructiveAccent),
              ),
              onPressed: () => _confirmDeleteProject(project),
              icon: const Icon(Icons.delete_outline, size: 18),
              label: const Text('Delete Project'),
            ),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              key: const Key('export-sign-out-button'),
              onPressed: () {
                Navigator.of(context).pop();
                widget.onReturnToSignIn();
              },
              icon: const Icon(Icons.logout_outlined, size: 18),
              label: Text(widget.signOutLabel),
            ),
            const SizedBox(height: 12),
            LegalLinksRow(
              privacyKey: const Key('export-privacy-link'),
              termsKey: const Key('export-terms-link'),
              onOpenPrivacyPolicy: widget.onOpenPrivacyPolicy,
              onOpenTermsOfService: widget.onOpenTermsOfService,
            ),
          ],
        ),
      ),
    );
  }

  Widget _quotaRow(PeelPalette p, String label, String value) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: <Widget>[
          Text(
            label,
            style: TextStyle(
              color: p.secondaryInk,
              fontSize: 13,
            ),
          ),
          const SizedBox(width: 8),
          Flexible(
            child: Text(
              value,
              textAlign: TextAlign.end,
              style: TextStyle(
                color: p.primaryInk,
                fontSize: 13,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
