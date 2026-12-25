import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';

import '../models/layer_model.dart';
import '../models/project_model.dart';
import '../services/generate_service.dart';
import '../state/studio_controller.dart';
import '../theme/peel_theme.dart';
import '../widgets/layer_effects_panel.dart';
import '../widgets/layer_split_sheet.dart';
import '../widgets/layered_canvas.dart';
import 'export_drawer.dart';

/// Cross-platform picked PNG payload for local layer import & replacement.
class EditorPickedImage {
  const EditorPickedImage({
    required this.bytes,
    required this.fileName,
  });

  final Uint8List bytes;
  final String fileName;
}

/// Injectable local image picker callback for deterministic widget tests.
typedef EditorImagePickerCallback = Future<EditorPickedImage?> Function();

enum _RailTool {
  layers,
  effects,
  text,
  shapes,
  image,
  arrange,
  ai,
}

enum _RightPanelSection {
  inspector,
  effects,
  layers,
  arrange,
  shapes,
}

/// Screen 4 — Interactive Layered Canvas Editor (Web Desktop + iOS Touch-First).
class EditorScreen extends StatefulWidget {
  const EditorScreen({
    super.key,
    required this.controller,
    required this.onBackToProjects,
    required this.onReturnToSignIn,
    this.generateService,
    this.initialLayerEditJobId,
    this.onConsumedInitialLayerEditJob,
    this.imagePickerCallback,
    this.onOpenSettings,
    this.hideAiAndQuota = false,
    this.signOutLabel = 'Return to Sign-In',
    this.onOpenPrivacyPolicy,
    this.onOpenTermsOfService,
  });

  final StudioController controller;
  final VoidCallback onBackToProjects;
  final VoidCallback onReturnToSignIn;
  final GenerateService? generateService;
  final String? initialLayerEditJobId;
  final VoidCallback? onConsumedInitialLayerEditJob;
  final EditorImagePickerCallback? imagePickerCallback;
  final VoidCallback? onOpenSettings;
  final bool hideAiAndQuota;
  final String signOutLabel;
  final VoidCallback? onOpenPrivacyPolicy;
  final VoidCallback? onOpenTermsOfService;

  @override
  State<EditorScreen> createState() => _EditorScreenState();
}

class _EditorScreenState extends State<EditorScreen> {
  static const List<String> _fontFamilies = <String>[
    'Inter',
    'Plus Jakarta Sans',
    'Georgia',
    'Courier New',
  ];

  final GlobalKey _canvasRepaintKey = GlobalKey();
  final TransformationController _transformController =
      TransformationController();
  final TextEditingController _textEditController = TextEditingController();
  final Map<String, Uint8List> _thumbnailCache = <String, Uint8List>{};
  final Map<String, String> _sessionLayerPromptsByJobId = <String, String>{};

  _RailTool _activeTool = _RailTool.layers;
  _RightPanelSection _rightSection = _RightPanelSection.inspector;
  bool _inspectorExpanded = true;
  bool _multiSelectMode = false;
  bool _compareOriginal = false;
  double _zoom = 1.0;
  String? _syncedTextLayerId;
  String? _lastSelectedLayerIdForCompare;
  String? _promptCacheUserId;
  String? _appliedBannerMessage;
  bool _openedInitialLayerEditJob = false;

  @override
  void initState() {
    super.initState();
    _scheduleInitialLayerEditSheetIfNeeded();
  }

  @override
  void didUpdateWidget(covariant EditorScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.initialLayerEditJobId != oldWidget.initialLayerEditJobId &&
        widget.initialLayerEditJobId != null) {
      _openedInitialLayerEditJob = false;
      _scheduleInitialLayerEditSheetIfNeeded();
    }
  }

  void _scheduleInitialLayerEditSheetIfNeeded() {
    final String? jobId = widget.initialLayerEditJobId;
    if (jobId == null || _openedInitialLayerEditJob) return;
    _openedInitialLayerEditJob = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.onConsumedInitialLayerEditJob?.call();
      final GenerateJobSummary? job = widget.controller.jobById(jobId);
      if (job != null && job.targetLayerId != null) {
        widget.controller.selectLayer(job.targetLayerId);
      }
      _openSingleLayerAiSheet(
        widget.controller.selectedLayer,
        initialJobId: jobId,
      );
    });
  }

  @override
  void dispose() {
    _transformController.dispose();
    _textEditController.dispose();
    super.dispose();
  }

  void _setZoom(double nextZoom) {
    final double clamped = nextZoom.clamp(0.5, 2.5);
    setState(() {
      _zoom = clamped;
      _transformController.value = Matrix4.diagonal3Values(clamped, clamped, 1.0);
    });
  }

  void _syncTextField(CanvasLayer? selected) {
    if (selected == null || selected.type != LayerType.text) {
      _syncedTextLayerId = null;
      return;
    }
    if (_syncedTextLayerId != selected.id ||
        _textEditController.text != selected.text) {
      _syncedTextLayerId = selected.id;
      _textEditController.value = TextEditingValue(
        text: selected.text,
        selection: TextSelection.collapsed(offset: selected.text.length),
      );
    }
  }

  bool _isTypingInTextField() {
    final FocusNode? focus = FocusManager.instance.primaryFocus;
    if (focus == null) return false;
    final BuildContext? focusContext = focus.context;
    if (focusContext == null) return false;
    if (focusContext.widget is EditableText) return true;
    return focusContext.findAncestorWidgetOfExactType<EditableText>() != null;
  }

  bool get _isShiftPressed => HardwareKeyboard.instance.isShiftPressed;

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<EditorPickedImage?> _pickLocalPngImage() async {
    try {
      if (widget.imagePickerCallback != null) {
        return await widget.imagePickerCallback!();
      }
      final ImagePicker picker = ImagePicker();
      final XFile? file = await picker.pickImage(source: ImageSource.gallery);
      if (file == null) return null;
      final Uint8List bytes = await file.readAsBytes();
      return EditorPickedImage(bytes: bytes, fileName: file.name);
    } catch (_) {
      _showSnack('Could not open image picker. Please try again.');
      return null;
    }
  }

  Future<void> _handleAddLocalImage() async {
    final EditorPickedImage? picked = await _pickLocalPngImage();
    if (!mounted || picked == null) return;
    if (GenerateService.detectImageMimeType(picked.bytes) != 'image/png') {
      _showSnack('Please choose a valid PNG image (.png) to add as a layer.');
      return;
    }
    final String cleanName = picked.fileName
        .replaceAll(RegExp(r'\.[A-Za-z0-9]+$'), '')
        .trim();
    final bool added = widget.controller.addLocalImageLayer(
      picked.bytes,
      name: cleanName.isEmpty ? 'Uploaded Image' : cleanName,
    );
    if (added) {
      _showSnack('Added PNG image layer to canvas.');
    } else {
      _showSnack('Could not add that PNG image layer.');
    }
  }

  Future<void> _handleReplaceLayerImage(CanvasLayer layer) async {
    if (layer.locked) {
      _showSnack('Unlock "${layer.name}" before replacing its PNG image.');
      return;
    }
    final EditorPickedImage? picked = await _pickLocalPngImage();
    if (!mounted || picked == null) return;
    if (GenerateService.detectImageMimeType(picked.bytes) != 'image/png') {
      _showSnack('Please choose a valid PNG image (.png) to replace this layer.');
      return;
    }
    final bool replaced = widget.controller.replaceLayerImageBytes(
      layer.id,
      picked.bytes,
    );
    if (replaced) {
      _showSnack('Replaced image on "${layer.name}". Use Undo anytime to revert.');
    } else {
      _showSnack('Could not replace the image on "${layer.name}".');
    }
  }

  Future<void> _openRenameLayerDialog(CanvasLayer layer) async {
    if (layer.locked) return;
    final String? nextName = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) {
        return _RenameLayerDialog(initialName: layer.name);
      },
    );
    if (!mounted || nextName == null || nextName.isEmpty) return;
    widget.controller.renameLayer(layer.id, nextName);
  }

  Future<void> _openLayerSplitSheet() async {
    if (!widget.controller.canSplitSelectedLayer) {
      _showSnack(_splitLayerDisabledReason(widget.controller.selectedLayer));
      return;
    }
    if (_compareOriginal) {
      setState(() => _compareOriginal = false);
    }
    final String? resultMessage = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      enableDrag: false,
      useSafeArea: true,
      backgroundColor: context.peel.studioSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (BuildContext sheetContext) {
        return AnimatedBuilder(
          animation: widget.controller,
          builder: (BuildContext context, _) {
            return Padding(
              padding: EdgeInsets.only(
                bottom: MediaQuery.viewInsetsOf(sheetContext).bottom,
              ),
              child: LayerSplitSheet(
                controller: widget.controller,
              ),
            );
          },
        );
      },
    );
    if (!mounted || resultMessage == null || resultMessage.isEmpty) return;
    _showSnack(resultMessage);
  }

  void _openExportSheet() {
    if (_compareOriginal) {
      setState(() => _compareOriginal = false);
    }
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: context.peel.studioSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (BuildContext _) {
        return AnimatedBuilder(
          animation: widget.controller,
          builder: (BuildContext context, _) {
            return FractionallySizedBox(
              heightFactor: 0.88,
              child: ExportDrawerSheet(
                controller: widget.controller,
                canvasRepaintKey: _canvasRepaintKey,
                onProjectDeleted: widget.onBackToProjects,
                onReturnToSignIn: widget.onReturnToSignIn,
                onOpenSettings: widget.onOpenSettings,
                hideAiAndQuota: widget.hideAiAndQuota,
                signOutLabel: widget.signOutLabel,
                onOpenPrivacyPolicy: widget.onOpenPrivacyPolicy,
                onOpenTermsOfService: widget.onOpenTermsOfService,
              ),
            );
          },
        );
      },
    );
  }

  void _openSingleLayerAiSheet(
    CanvasLayer? selected, {
    String? initialJobId,
  }) {
    final StudioProject? project = widget.controller.activeProject;
    if (project == null) return;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: context.peel.studioSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (BuildContext sheetContext) {
        return AnimatedBuilder(
          animation: widget.controller,
          builder: (BuildContext context, _) {
            return Padding(
              padding: EdgeInsets.only(
                bottom: MediaQuery.viewInsetsOf(sheetContext).bottom,
              ),
              child: SafeArea(
                child: _SingleLayerAiRepromptSheet(
                  controller: widget.controller,
                  generateService: widget.generateService,
                  projectId: project.id,
                  initialLayerId: selected?.id,
                  initialJobId: initialJobId,
                  sessionPromptsByJobId: _sessionLayerPromptsByJobId,
                  onApplied: (String layerName) {
                    if (!mounted) return;
                    setState(() {
                      _appliedBannerMessage =
                          'Applied AI edit to "$layerName". Use Undo anytime to revert.';
                    });
                  },
                ),
              ),
            );
          },
        );
      },
    );
  }

  void _openMobileSheet({
    required String Function(StudioProject project) titleBuilder,
    required Widget Function(
      BuildContext sheetContext,
      StudioProject project,
      StateSetter setSheetState,
    ) bodyBuilder,
    Key? sheetKey,
  }) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: context.peel.studioSurface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (BuildContext sheetContext) {
        return StatefulBuilder(
          builder: (BuildContext context, StateSetter setSheetState) {
            return AnimatedBuilder(
              animation: widget.controller,
              builder: (BuildContext context, _) {
                final StudioProject? activeProject =
                    widget.controller.activeProject;
                if (activeProject == null) {
                  return const SizedBox.shrink();
                }
                final PeelPalette sheetPalette = context.peel;
                final String title = titleBuilder(activeProject);
                return SafeArea(
                  child: Padding(
                    padding: EdgeInsets.only(
                      bottom: MediaQuery.viewInsetsOf(sheetContext).bottom,
                    ),
                    child: ConstrainedBox(
                      key: sheetKey,
                      constraints: BoxConstraints(
                        maxHeight:
                            MediaQuery.sizeOf(sheetContext).height * 0.78,
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Padding(
                            padding: const EdgeInsets.fromLTRB(18, 12, 8, 8),
                            child: Row(
                              children: <Widget>[
                                Expanded(
                                  child: Text(
                                    title,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: sheetPalette.primaryInk,
                                      fontSize: 17,
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                ),
                                IconButton(
                                  tooltip: 'Close $title',
                                  onPressed: () =>
                                      Navigator.of(sheetContext).pop(),
                                  icon: const Icon(Icons.close),
                                ),
                              ],
                            ),
                          ),
                          const Divider(height: 1),
                          Flexible(
                            child: bodyBuilder(
                              sheetContext,
                              activeProject,
                              setSheetState,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            );
          },
        );
      },
    );
  }

  Uint8List? _decodeLayerThumbnail(CanvasLayer layer) {
    if (layer.imageBytes != null && layer.imageBytes!.isNotEmpty) {
      return layer.imageBytes;
    }
    final String? b64 = layer.imagePngBase64;
    if (b64 == null || b64.isEmpty) return null;
    final Uint8List? cached = _thumbnailCache[b64];
    if (cached != null) return cached;
    try {
      final Uint8List decoded = base64Decode(b64);
      if (decoded.isNotEmpty) {
        _thumbnailCache[b64] = decoded;
        return decoded;
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  int _unlockedSelectedCount() {
    return widget.controller.selectedLayers
        .where((CanvasLayer l) => !l.locked)
        .length;
  }

  String _aiRePromptDisabledReason(CanvasLayer? selected) {
    if (widget.controller.hasMultiSelection) {
      return 'AI Re-Prompt works on one unlocked PNG image layer at a time. Select a single image layer to continue.';
    }
    if (selected == null) {
      return 'Select an unlocked PNG image layer to use AI Re-Prompt.';
    }
    if (selected.locked) {
      return 'Unlock this layer in the Layers panel to use AI Re-Prompt.';
    }
    if (selected.type != LayerType.image) {
      return 'AI Re-Prompt is available for PNG image layers. Edit text and shapes directly above.';
    }
    if (selected.imagePngBase64 == null ||
        selected.imagePngBase64!.trim().isEmpty) {
      return 'This image layer does not contain PNG data for AI Re-Prompt.';
    }
    return '';
  }

  String _splitLayerDisabledReason(CanvasLayer? selected) {
    if (widget.controller.hasMultiSelection) {
      return 'Select a single unlocked image layer to split.';
    }
    if (selected == null || selected.type != LayerType.image) {
      return 'Select an unlocked PNG image layer to split.';
    }
    if (selected.locked) {
      return 'Unlock "${selected.name}" before splitting.';
    }
    final StudioProject? project = widget.controller.activeProject;
    if (project != null &&
        widget.controller.isLayerEditInFlightForLayer(
          project.id,
          selected.id,
        )) {
      return 'Wait for the active AI edit on "${selected.name}" to finish before splitting.';
    }
    if (!widget.controller.canSplitSelectedLayer) {
      return 'This image layer cannot be split right now.';
    }
    return 'Split "${selected.name}" into separate layers (0 credits)';
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (BuildContext context, _) {
        final StudioProject? project = widget.controller.activeProject;
        if (project == null) {
          return Scaffold(
            body: Center(
              child: FilledButton(
                onPressed: widget.onBackToProjects,
                child: const Text('Return to Projects'),
              ),
            ),
          );
        }

        final CanvasLayer? selected = widget.controller.selectedLayer;
        _syncTextField(selected);
        if (_lastSelectedLayerIdForCompare != selected?.id) {
          _lastSelectedLayerIdForCompare = selected?.id;
          _compareOriginal = false;
        }
        final String? currentUserId = widget.controller.authSession?.userId;
        if (_promptCacheUserId != currentUserId) {
          _promptCacheUserId = currentUserId;
          _sessionLayerPromptsByJobId.clear();
        }

        final bool isDesktop =
            MediaQuery.sizeOf(context).width >= PeelTheme.desktopBreakpoint;

        return CallbackShortcuts(
          bindings: <ShortcutActivator, VoidCallback>{
            // Undo / Redo
            const SingleActivator(LogicalKeyboardKey.keyZ, meta: true): () {
              if (!_isTypingInTextField()) widget.controller.undo();
            },
            const SingleActivator(LogicalKeyboardKey.keyZ, control: true): () {
              if (!_isTypingInTextField()) widget.controller.undo();
            },
            const SingleActivator(
              LogicalKeyboardKey.keyZ,
              meta: true,
              shift: true,
            ): () {
              if (!_isTypingInTextField()) widget.controller.redo();
            },
            const SingleActivator(
              LogicalKeyboardKey.keyZ,
              control: true,
              shift: true,
            ): () {
              if (!_isTypingInTextField()) widget.controller.redo();
            },
            // Copy / Paste / Duplicate / Select All
            const SingleActivator(LogicalKeyboardKey.keyC, meta: true): () {
              if (!_isTypingInTextField()) {
                widget.controller.copySelectedLayers();
              }
            },
            const SingleActivator(LogicalKeyboardKey.keyC, control: true): () {
              if (!_isTypingInTextField()) {
                widget.controller.copySelectedLayers();
              }
            },
            const SingleActivator(LogicalKeyboardKey.keyV, meta: true): () {
              if (!_isTypingInTextField()) widget.controller.pasteLayers();
            },
            const SingleActivator(LogicalKeyboardKey.keyV, control: true): () {
              if (!_isTypingInTextField()) widget.controller.pasteLayers();
            },
            const SingleActivator(LogicalKeyboardKey.keyD, meta: true): () {
              if (!_isTypingInTextField()) {
                widget.controller.duplicateSelectedLayers();
              }
            },
            const SingleActivator(LogicalKeyboardKey.keyD, control: true): () {
              if (!_isTypingInTextField()) {
                widget.controller.duplicateSelectedLayers();
              }
            },
            const SingleActivator(LogicalKeyboardKey.keyA, meta: true): () {
              if (!_isTypingInTextField()) widget.controller.selectAllLayers();
            },
            const SingleActivator(LogicalKeyboardKey.keyA, control: true): () {
              if (!_isTypingInTextField()) widget.controller.selectAllLayers();
            },
            // Delete unlocked selection
            const SingleActivator(LogicalKeyboardKey.delete): () {
              if (!_isTypingInTextField()) {
                widget.controller.deleteSelectedLayers();
              }
            },
            const SingleActivator(LogicalKeyboardKey.backspace): () {
              if (!_isTypingInTextField()) {
                widget.controller.deleteSelectedLayers();
              }
            },
            // 1px Arrow Nudge
            const SingleActivator(LogicalKeyboardKey.arrowUp): () {
              if (!_isTypingInTextField()) {
                widget.controller.nudgeSelectedLayers(0, -1);
              }
            },
            const SingleActivator(LogicalKeyboardKey.arrowDown): () {
              if (!_isTypingInTextField()) {
                widget.controller.nudgeSelectedLayers(0, 1);
              }
            },
            const SingleActivator(LogicalKeyboardKey.arrowLeft): () {
              if (!_isTypingInTextField()) {
                widget.controller.nudgeSelectedLayers(-1, 0);
              }
            },
            const SingleActivator(LogicalKeyboardKey.arrowRight): () {
              if (!_isTypingInTextField()) {
                widget.controller.nudgeSelectedLayers(1, 0);
              }
            },
            // 10px Shift+Arrow Nudge
            const SingleActivator(
              LogicalKeyboardKey.arrowUp,
              shift: true,
            ): () {
              if (!_isTypingInTextField()) {
                widget.controller.nudgeSelectedLayers(0, -10);
              }
            },
            const SingleActivator(
              LogicalKeyboardKey.arrowDown,
              shift: true,
            ): () {
              if (!_isTypingInTextField()) {
                widget.controller.nudgeSelectedLayers(0, 10);
              }
            },
            const SingleActivator(
              LogicalKeyboardKey.arrowLeft,
              shift: true,
            ): () {
              if (!_isTypingInTextField()) {
                widget.controller.nudgeSelectedLayers(-10, 0);
              }
            },
            const SingleActivator(
              LogicalKeyboardKey.arrowRight,
              shift: true,
            ): () {
              if (!_isTypingInTextField()) {
                widget.controller.nudgeSelectedLayers(10, 0);
              }
            },
          },
          child: Focus(
            autofocus: true,
            child: Scaffold(
              backgroundColor: context.peel.studioBackdrop,
              appBar: _buildTopBar(project, isDesktop),
              body: SafeArea(
                child: Column(
                  children: <Widget>[
                    if (_appliedBannerMessage != null)
                      _buildAppliedConfirmationBanner(_appliedBannerMessage!),
                    _buildPendingLayerEditBanner(project),
                    Expanded(
                      child: isDesktop
                          ? _buildDesktopBody(project, selected)
                          : _buildMobileBody(project, selected),
                    ),
                  ],
                ),
              ),
              bottomNavigationBar: isDesktop
                  ? null
                  : _buildMobileBottomToolbar(project, selected),
            ),
          ),
        );
      },
    );
  }

  Widget _buildAppliedConfirmationBanner(String message) {
    final PeelPalette p = context.peel;
    return Semantics(
      liveRegion: true,
      child: Container(
        key: const Key('editor-layer-edit-applied-banner'),
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: p.goldSoft,
          border: Border(bottom: BorderSide(color: p.peelGold)),
        ),
        child: Row(
          children: <Widget>[
            Icon(
              Icons.check_circle_outline,
              size: 18,
              color: p.primaryInk,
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
            IconButton(
              tooltip: 'Dismiss confirmation',
              onPressed: () => setState(() => _appliedBannerMessage = null),
              icon: const Icon(Icons.close, size: 18),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPendingLayerEditBanner(StudioProject project) {
    final List<GenerateJobSummary> readyJobs =
        widget.controller.pendingLayerEditJobsForProject(project.id);
    if (readyJobs.isEmpty) return const SizedBox.shrink();
    final PeelPalette p = context.peel;
    final GenerateJobSummary job = readyJobs.first;
    final String layerLabel = job.targetLayerName ?? 'Image Layer';

    return Semantics(
      liveRegion: true,
      child: Container(
        key: const Key('editor-layer-edit-ready-banner'),
        width: double.infinity,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: p.studioIndigoSoft,
          border: Border(bottom: BorderSide(color: p.studioIndigo)),
        ),
        child: Wrap(
          spacing: 10,
          runSpacing: 6,
          alignment: WrapAlignment.spaceBetween,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: <Widget>[
            Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  Icons.auto_awesome,
                  size: 18,
                  color: p.studioIndigo,
                ),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    'AI edit ready for "$layerLabel"',
                    style: TextStyle(
                      color: p.primaryInk,
                      fontSize: 13,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                ),
              ],
            ),
            FilledButton(
              key: Key('editor-layer-edit-ready-review-${job.jobId}'),
              onPressed: () {
                if (job.targetLayerId != null) {
                  widget.controller.selectLayer(job.targetLayerId);
                }
                _openSingleLayerAiSheet(
                  widget.controller.selectedLayer,
                  initialJobId: job.jobId,
                );
              },
              child: const Text('Review & Apply'),
            ),
          ],
        ),
      ),
    );
  }

  PreferredSizeWidget _buildTopBar(StudioProject project, bool isDesktop) {
    final PeelPalette p = context.peel;
    return AppBar(
      leading: IconButton(
        tooltip: 'Back to projects',
        icon: const Icon(Icons.arrow_back),
        onPressed: widget.onBackToProjects,
      ),
      titleSpacing: isDesktop ? null : 4,
      title: Row(
        children: <Widget>[
          Flexible(
            child: Text(
              project.title,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (isDesktop) ...<Widget>[
            const SizedBox(width: 10),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
              decoration: BoxDecoration(
                color: p.studioBackdrop,
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: p.border),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Icon(
                    Icons.check_circle,
                    size: 13,
                    color: p.successDark,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    'Saved locally',
                    style: TextStyle(
                      color: p.secondaryInk,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
      actions: <Widget>[
        IconButton(
          key: const Key('editor-undo-button'),
          tooltip: 'Undo',
          onPressed: widget.controller.canUndo ? widget.controller.undo : null,
          icon: const Icon(Icons.undo),
        ),
        IconButton(
          key: const Key('editor-redo-button'),
          tooltip: 'Redo',
          onPressed: widget.controller.canRedo ? widget.controller.redo : null,
          icon: const Icon(Icons.redo),
        ),
        if (isDesktop)
          IconButton(
            tooltip: _inspectorExpanded ? 'Hide inspector' : 'Show inspector',
            onPressed: () {
              setState(() => _inspectorExpanded = !_inspectorExpanded);
            },
            icon: Icon(
              _inspectorExpanded
                  ? Icons.view_sidebar
                  : Icons.view_sidebar_outlined,
            ),
          ),
        Padding(
          padding: EdgeInsets.only(right: isDesktop ? 10 : 8, left: 2),
          child: FilledButton.icon(
            key: const Key('editor-export-button'),
            style: isDesktop
                ? null
                : FilledButton.styleFrom(
                    minimumSize: const Size(PeelTheme.minTouchTarget, 44),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                  ),
            onPressed: _openExportSheet,
            icon: const Icon(Icons.ios_share_outlined, size: 17),
            label: const Text('Export'),
          ),
        ),
      ],
    );
  }

  Widget _buildDesktopBody(StudioProject project, CanvasLayer? selected) {
    final PeelPalette p = context.peel;
    return Row(
      children: <Widget>[
        // Left Icon Rail
        Container(
          width: 76,
          decoration: BoxDecoration(
            color: p.studioSurface,
            border: Border(right: BorderSide(color: p.border)),
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Column(
              children: <Widget>[
                _railButton(
                  key: const Key('editor-rail-layers'),
                  tool: _RailTool.layers,
                  icon: Icons.layers_outlined,
                  label: 'Layers',
                  onTapExtra: () => setState(
                    () => _rightSection = _RightPanelSection.layers,
                  ),
                ),
                _railButton(
                  key: const Key('editor-rail-effects'),
                  tool: _RailTool.effects,
                  icon: Icons.auto_fix_high_outlined,
                  label: 'Effects',
                  onTapExtra: () => setState(
                    () => _rightSection = _RightPanelSection.effects,
                  ),
                ),
                _railButton(
                  key: const Key('editor-rail-text'),
                  tool: _RailTool.text,
                  icon: Icons.text_fields,
                  label: 'Text',
                  onTapExtra: () {
                    widget.controller.addTextLayer();
                    setState(
                      () => _rightSection = _RightPanelSection.inspector,
                    );
                  },
                ),
                _railButton(
                  key: const Key('editor-rail-shapes'),
                  tool: _RailTool.shapes,
                  icon: Icons.interests_outlined,
                  label: 'Shapes',
                  onTapExtra: () => setState(
                    () => _rightSection = _RightPanelSection.shapes,
                  ),
                ),
                _railButton(
                  key: const Key('editor-rail-add-image'),
                  tool: _RailTool.image,
                  icon: Icons.add_photo_alternate_outlined,
                  label: 'Image',
                  onTapExtra: _handleAddLocalImage,
                ),
                _railButton(
                  key: const Key('editor-rail-arrange'),
                  tool: _RailTool.arrange,
                  icon: Icons.align_horizontal_center_outlined,
                  label: 'Arrange',
                  onTapExtra: () => setState(
                    () => _rightSection = _RightPanelSection.arrange,
                  ),
                ),
                if (!widget.hideAiAndQuota)
                  _railButton(
                    key: const Key('editor-rail-ai'),
                    tool: _RailTool.ai,
                    icon: Icons.auto_awesome_outlined,
                    label: 'AI',
                    onTapExtra: () => _openSingleLayerAiSheet(selected),
                  ),
              ],
            ),
          ),
        ),

        // Center Canvas Stage with Top Contextual Bar + Zoom Bar
        Expanded(
          child: Column(
            children: <Widget>[
              _buildDesktopContextualBar(project, selected),
              Expanded(
                child: _buildCanvasStage(project),
              ),
              _buildZoomBar(project),
            ],
          ),
        ),

        // Collapsible Layers, Inspector & Arrange Right Panel
        if (_inspectorExpanded)
          Container(
            width: 340,
            decoration: BoxDecoration(
              color: p.studioSurface,
              border: Border(left: BorderSide(color: p.border)),
            ),
            child: _buildDesktopRightPanel(project, selected),
          ),
      ],
    );
  }

  Widget _buildDesktopContextualBar(
    StudioProject project,
    CanvasLayer? selected,
  ) {
    final PeelPalette p = context.peel;
    final List<CanvasLayer> selectedLayers = widget.controller.selectedLayers;
    final bool hasSelection = selectedLayers.isNotEmpty;
    final bool hasUnlockedSelection = _unlockedSelectedCount() > 0;

    final String selectionSummary;
    if (selectedLayers.length > 1) {
      selectionSummary = '${selectedLayers.length} layers selected';
    } else if (selected != null) {
      selectionSummary = selected.name;
    } else {
      selectionSummary = 'Canvas (${project.layers.length} layers)';
    }

    return Container(
      key: const Key('editor-contextual-bar'),
      height: 50,
      decoration: BoxDecoration(
        color: p.studioSurface,
        border: Border(bottom: BorderSide(color: p.border)),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          children: <Widget>[
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                color: hasSelection ? p.studioIndigoSoft : p.studioBackdrop,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                selectionSummary,
                style: TextStyle(
                  color: hasSelection ? p.studioIndigo : p.secondaryInk,
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            const SizedBox(width: 8),
            IconButton(
              key: const Key('editor-action-duplicate'),
              tooltip: 'Duplicate selected',
              onPressed: hasSelection
                  ? widget.controller.duplicateSelectedLayers
                  : null,
              icon: const Icon(Icons.copy_all_outlined, size: 19),
            ),
            IconButton(
              key: const Key('editor-action-copy'),
              tooltip: 'Copy selected',
              onPressed: hasSelection
                  ? widget.controller.copySelectedLayers
                  : null,
              icon: const Icon(Icons.content_copy_outlined, size: 19),
            ),
            IconButton(
              key: const Key('editor-action-paste'),
              tooltip: 'Paste layers',
              onPressed: widget.controller.hasClipboard
                  ? widget.controller.pasteLayers
                  : null,
              icon: const Icon(Icons.content_paste_outlined, size: 19),
            ),
            const VerticalDivider(width: 14, indent: 10, endIndent: 10),
            TextButton.icon(
              key: const Key('editor-action-group'),
              onPressed: widget.controller.canGroupSelection
                  ? widget.controller.groupSelectedLayers
                  : null,
              icon: const Icon(Icons.workspaces_outline, size: 17),
              label: const Text('Group'),
            ),
            TextButton.icon(
              key: const Key('editor-action-ungroup'),
              onPressed: widget.controller.canUngroupSelection
                  ? widget.controller.ungroupSelectedLayers
                  : null,
              icon: const Icon(Icons.layers_clear_outlined, size: 17),
              label: const Text('Ungroup'),
            ),
            const VerticalDivider(width: 14, indent: 10, endIndent: 10),
            if (selected?.type == LayerType.image ||
                selectedLayers.any(
                  (CanvasLayer l) => l.type == LayerType.image,
                )) ...<Widget>[
              Tooltip(
                message: _splitLayerDisabledReason(selected),
                child: TextButton.icon(
                  key: const Key('editor-split-layer-button'),
                  onPressed: widget.controller.canSplitSelectedLayer
                      ? _openLayerSplitSheet
                      : null,
                  icon: const Icon(Icons.content_cut_outlined, size: 17),
                  label: const Text('Split Layer'),
                ),
              ),
              const VerticalDivider(width: 14, indent: 10, endIndent: 10),
            ],
            IconButton(
              key: const Key('editor-action-flip-h'),
              tooltip: 'Flip horizontally',
              onPressed: hasUnlockedSelection
                  ? widget.controller.flipSelectedLayersHorizontal
                  : null,
              icon: const Icon(Icons.flip, size: 19),
            ),
            IconButton(
              key: const Key('editor-action-flip-v'),
              tooltip: 'Flip vertically',
              onPressed: hasUnlockedSelection
                  ? widget.controller.flipSelectedLayersVertical
                  : null,
              icon: const RotatedBox(
                quarterTurns: 1,
                child: Icon(Icons.flip, size: 19),
              ),
            ),
            const VerticalDivider(width: 14, indent: 10, endIndent: 10),
            IconButton(
              key: const Key('editor-action-delete'),
              tooltip: 'Delete selected',
              onPressed: hasUnlockedSelection
                  ? widget.controller.deleteSelectedLayers
                  : null,
              icon: Icon(
                Icons.delete_outline,
                size: 19,
                color: hasUnlockedSelection ? p.destructive : p.mutedSlate,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildMobileBody(StudioProject project, CanvasLayer? selected) {
    final PeelPalette p = context.peel;
    final List<CanvasLayer> selectedLayers = widget.controller.selectedLayers;
    final bool hasSelection = selectedLayers.isNotEmpty;
    final bool hasUnlockedSelection = _unlockedSelectedCount() > 0;

    return Column(
      children: <Widget>[
        Expanded(
          child: _buildCanvasStage(project),
        ),
        Container(
          width: double.infinity,
          decoration: BoxDecoration(
            color: p.studioSurface,
            border: Border(top: BorderSide(color: p.border)),
          ),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
            child: Row(
              children: <Widget>[
                Text(
                  selectedLayers.length > 1
                      ? '${selectedLayers.length} selected'
                      : (selected != null ? selected.name : 'No layer selected'),
                  style: TextStyle(
                    color: p.primaryInk,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(width: 6),
                if (hasSelection) ...<Widget>[
                  if (selected?.type == LayerType.image ||
                      selectedLayers.any(
                        (CanvasLayer l) => l.type == LayerType.image,
                      ))
                    Tooltip(
                      message: _splitLayerDisabledReason(selected),
                      child: TextButton.icon(
                        key: const Key('editor-split-layer-button'),
                        onPressed: widget.controller.canSplitSelectedLayer
                            ? _openLayerSplitSheet
                            : null,
                        icon: const Icon(Icons.content_cut_outlined, size: 17),
                        label: const Text('Split Layer'),
                      ),
                    ),
                  IconButton(
                    tooltip: 'Duplicate selected',
                    onPressed: widget.controller.duplicateSelectedLayers,
                    icon: const Icon(Icons.copy_all_outlined, size: 18),
                  ),
                  IconButton(
                    tooltip: 'Flip horizontally',
                    onPressed: hasUnlockedSelection
                        ? widget.controller.flipSelectedLayersHorizontal
                        : null,
                    icon: const Icon(Icons.flip, size: 18),
                  ),
                  IconButton(
                    tooltip: 'Delete selected layer',
                    onPressed: hasUnlockedSelection
                        ? widget.controller.deleteSelectedLayers
                        : null,
                    icon: Icon(
                      Icons.delete_outline,
                      size: 18,
                      color:
                          hasUnlockedSelection ? p.destructive : p.mutedSlate,
                    ),
                  ),
                ],
                IconButton(
                  key: const Key('mobile-zoom-out'),
                  tooltip: 'Zoom out',
                  onPressed: () => _setZoom(_zoom - 0.15),
                  icon: const Icon(Icons.remove, size: 18),
                ),
                TextButton(
                  key: const Key('mobile-zoom-reset'),
                  onPressed: () => _setZoom(1.0),
                  child: Text('${(_zoom * 100).round()}%'),
                ),
                IconButton(
                  key: const Key('mobile-zoom-in'),
                  tooltip: 'Zoom in',
                  onPressed: () => _setZoom(_zoom + 0.15),
                  icon: const Icon(Icons.add, size: 18),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildMobileBottomToolbar(
    StudioProject project,
    CanvasLayer? selected,
  ) {
    final PeelPalette p = context.peel;
    return Container(
      decoration: BoxDecoration(
        color: p.studioSurface,
        border: Border(top: BorderSide(color: p.border)),
      ),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
          child: Row(
            children: <Widget>[
              _mobileNavAction(
                key: const Key('mobile-nav-layers'),
                icon: Icons.layers_outlined,
                label: 'Layers',
                onTap: () => _openMobileSheet(
                  sheetKey: const Key('mobile-layers-sheet'),
                  titleBuilder: (StudioProject p) =>
                      'Layers (${p.layers.length})',
                  bodyBuilder: (
                    BuildContext ctx,
                    StudioProject p,
                    StateSetter setSheetState,
                  ) =>
                      _buildLayersPanel(p, onStateMutated: () => setSheetState(() {})),
                ),
              ),
              _mobileNavAction(
                key: const Key('mobile-nav-style'),
                icon: Icons.tune,
                label: 'Style',
                onTap: () => _openMobileSheet(
                  sheetKey: const Key('mobile-inspector-sheet'),
                  titleBuilder: (_) => 'Layer Inspector',
                  bodyBuilder: (BuildContext ctx, StudioProject p, _) =>
                      _buildLayerInspector(p, widget.controller.selectedLayer),
                ),
              ),
              _mobileNavAction(
                key: const Key('mobile-nav-effects'),
                icon: Icons.auto_fix_high_outlined,
                label: 'Effects',
                onTap: () => _openMobileSheet(
                  sheetKey: const Key('mobile-effects-sheet'),
                  titleBuilder: (_) => 'Effects',
                  bodyBuilder: (
                    BuildContext ctx,
                    StudioProject p,
                    StateSetter setSheetState,
                  ) =>
                      _buildEffectsPanelHost(
                    p,
                    widget.controller.selectedLayer,
                    onCompareChanged: (bool next) {
                      setState(() => _compareOriginal = next);
                      setSheetState(() {});
                    },
                  ),
                ),
              ),
              _mobileNavAction(
                key: const Key('mobile-nav-arrange'),
                icon: Icons.align_horizontal_center_outlined,
                label: 'Arrange',
                onTap: () => _openMobileSheet(
                  sheetKey: const Key('mobile-arrange-sheet'),
                  titleBuilder: (_) => 'Arrange & Transform',
                  bodyBuilder: (BuildContext ctx, StudioProject p, _) =>
                      _buildArrangePanel(p, widget.controller.selectedLayer),
                ),
              ),
              _mobileNavAction(
                key: const Key('mobile-nav-text'),
                icon: Icons.text_fields,
                label: 'Text',
                onTap: () => widget.controller.addTextLayer(),
              ),
              _mobileNavAction(
                key: const Key('mobile-nav-shapes'),
                icon: Icons.interests_outlined,
                label: 'Shapes',
                onTap: () => _openMobileSheet(
                  sheetKey: const Key('mobile-shapes-sheet'),
                  titleBuilder: (_) => 'Add Shape Layer',
                  bodyBuilder: (BuildContext ctx, StudioProject p, _) =>
                      _buildShapesPicker(),
                ),
              ),
              _mobileNavAction(
                key: const Key('mobile-nav-image'),
                icon: Icons.add_photo_alternate_outlined,
                label: 'Image',
                onTap: _handleAddLocalImage,
              ),
              if (!widget.hideAiAndQuota)
                _mobileNavAction(
                  key: const Key('mobile-nav-ai'),
                  icon: Icons.auto_awesome_outlined,
                  label: 'AI',
                  onTap: () => _openSingleLayerAiSheet(selected),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _mobileNavAction({
    Key? key,
    required IconData icon,
    required String label,
    required VoidCallback onTap,
  }) {
    final PeelPalette p = context.peel;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Semantics(
        button: true,
        label: label,
        child: InkWell(
          key: key,
          onTap: onTap,
          borderRadius: BorderRadius.circular(10),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minWidth: 58, minHeight: 46),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  Icon(icon, size: 20, color: p.primaryInk),
                  const SizedBox(height: 2),
                  Text(
                    label,
                    style: TextStyle(
                      color: p.primaryInk,
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _railButton({
    Key? key,
    required _RailTool tool,
    required IconData icon,
    required String label,
    VoidCallback? onTapExtra,
  }) {
    final PeelPalette p = context.peel;
    final bool active = _activeTool == tool;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4, horizontal: 8),
      child: InkWell(
        key: key,
        borderRadius: BorderRadius.circular(12),
        onTap: () {
          setState(() {
            _activeTool = tool;
            _inspectorExpanded = true;
          });
          onTapExtra?.call();
        },
        child: Container(
          width: 60,
          height: 56,
          decoration: BoxDecoration(
            color: active ? p.studioIndigoSoft : Colors.transparent,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              Icon(
                icon,
                size: 20,
                color: active ? p.studioIndigo : p.secondaryInk,
              ),
              const SizedBox(height: 3),
              Text(
                label,
                style: TextStyle(
                  color: active ? p.studioIndigo : p.secondaryInk,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildCanvasStage(StudioProject project) {
    return InteractiveViewer(
      transformationController: _transformController,
      minScale: 0.5,
      maxScale: 2.5,
      boundaryMargin: const EdgeInsets.all(120),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: LayeredCanvas(
            project: project,
            selectedLayerId: widget.controller.selectedLayerId,
            selectedLayerIds: widget.controller.selectedLayerIds,
            repaintKey: _canvasRepaintKey,
            compareOriginal: _compareOriginal,
            snapToCenterGuides: true,
            onSelectLayer: (String? id) {
              widget.controller.selectLayer(
                id,
                additive: id != null && (_multiSelectMode || _isShiftPressed),
              );
            },
            onSelectLayerWithOptions: (
              String? id, {
              bool additive = false,
            }) {
              widget.controller.selectLayer(
                id,
                additive:
                    id != null && (additive || _multiSelectMode || _isShiftPressed),
              );
            },
            onBeginGesture: widget.controller.beginGestureEdit,
            onTransformStart: widget.controller.beginTransformGesture,
            onTransformEnd: widget.controller.endTransformGesture,
            onMoveLayer: (String id, double dx, double dy) {
              widget.controller.moveLayer(id, dx, dy, recordUndo: false);
            },
            onMoveSelectedLayers: (double dx, double dy) {
              widget.controller.moveSelectedLayersBy(
                dx,
                dy,
                recordUndo: false,
              );
            },
            onResizeLayer: (String id, double w, double h) {
              widget.controller.resizeLayer(
                id,
                width: w,
                height: h,
                recordUndo: false,
              );
            },
            onRotateLayer: (String id, double deg) {
              widget.controller.rotateLayer(id, deg, recordUndo: false);
            },
          ),
        ),
      ),
    );
  }

  Widget _buildZoomBar(StudioProject project) {
    final PeelPalette p = context.peel;
    return Container(
      height: 46,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      decoration: BoxDecoration(
        color: p.studioSurface,
        border: Border(top: BorderSide(color: p.border)),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              '${project.preset.label} • ${project.preset.dimensionsLabel}',
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: p.secondaryInk,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          IconButton(
            key: const Key('editor-zoom-out'),
            tooltip: 'Zoom out',
            onPressed: () => _setZoom(_zoom - 0.15),
            icon: const Icon(Icons.remove, size: 18),
          ),
          TextButton(
            key: const Key('editor-zoom-reset'),
            onPressed: () => _setZoom(1.0),
            child: Text('${(_zoom * 100).round()}%'),
          ),
          IconButton(
            key: const Key('editor-zoom-in'),
            tooltip: 'Zoom in',
            onPressed: () => _setZoom(_zoom + 0.15),
            icon: const Icon(Icons.add, size: 18),
          ),
        ],
      ),
    );
  }

  Widget _buildDesktopRightPanel(StudioProject project, CanvasLayer? selected) {
    if (_rightSection == _RightPanelSection.shapes) {
      return Column(
        children: <Widget>[
          _buildRightPanelTabStrip(),
          const Divider(height: 1),
          Expanded(child: _buildShapesPicker()),
        ],
      );
    }
    return Column(
      children: <Widget>[
        _buildRightPanelTabStrip(),
        const Divider(height: 1),
        Expanded(
          child: switch (_rightSection) {
            _RightPanelSection.inspector =>
              _buildLayerInspector(project, selected),
            _RightPanelSection.effects =>
              _buildEffectsPanelHost(project, selected),
            _RightPanelSection.layers => _buildLayersPanel(project),
            _RightPanelSection.arrange => _buildArrangePanel(project, selected),
            _RightPanelSection.shapes => _buildShapesPicker(),
          },
        ),
      ],
    );
  }

  Widget _buildEffectsPanelHost(
    StudioProject project,
    CanvasLayer? selected, {
    ValueChanged<bool>? onCompareChanged,
  }) {
    final PeelPalette p = context.peel;
    if (widget.controller.hasMultiSelection) {
      final bool canPaste =
          widget.controller.hasStyleClipboard && _unlockedSelectedCount() > 0;
      return SingleChildScrollView(
        key: const Key('effects-panel-multi-select'),
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              'Select a Single Layer for Effects',
              style: TextStyle(
                color: p.primaryInk,
                fontSize: 15,
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Filters, adjustments, shadows, glow, and blend modes edit one layer at a time (0 credits). You can still paste a copied style onto unlocked selected layers.',
              style: TextStyle(
                color: p.secondaryInk,
                fontSize: 13,
                height: 1.4,
              ),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              key: const Key('effects-paste-style'),
              onPressed: canPaste
                  ? () => widget.controller.pasteStyleToSelectedLayers()
                  : null,
              icon: const Icon(Icons.format_paint_outlined, size: 17),
              label: const Text('Paste Style to Selected'),
            ),
          ],
        ),
      );
    }

    if (selected == null) {
      return SingleChildScrollView(
        key: const Key('effects-panel-empty'),
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(
              'No Layer Selected',
              style: TextStyle(
                color: p.primaryInk,
                fontSize: 15,
                fontWeight: FontWeight.w800,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              'Tap any image, text, or shape layer on the canvas or in the Layers list to apply filters, adjustments, shadows, glow, blend modes, and style effects (0 credits).',
              style: TextStyle(
                color: p.secondaryInk,
                fontSize: 13,
                height: 1.4,
              ),
            ),
          ],
        ),
      );
    }

    return LayerEffectsPanel(
      controller: widget.controller,
      layer: selected,
      compareOriginal: _compareOriginal,
      onCompareOriginalChanged: onCompareChanged ??
          (bool value) {
            setState(() => _compareOriginal = value);
          },
    );
  }

  Widget _buildRightPanelTabStrip() {
    final PeelPalette p = context.peel;
    Widget tab({
      required Key key,
      required String label,
      required _RightPanelSection section,
    }) {
      final bool active = _rightSection == section;
      return Expanded(
        child: InkWell(
          key: key,
          onTap: () => setState(() => _rightSection = section),
          child: Container(
            height: 46,
            alignment: Alignment.center,
            padding: const EdgeInsets.symmetric(horizontal: 4),
            decoration: BoxDecoration(
              border: Border(
                bottom: BorderSide(
                  color: active ? p.studioIndigo : Colors.transparent,
                  width: 2.5,
                ),
              ),
            ),
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: active ? p.studioIndigo : p.secondaryInk,
                fontSize: 12,
                fontWeight: active ? FontWeight.w800 : FontWeight.w600,
              ),
            ),
          ),
        ),
      );
    }

    return Row(
      children: <Widget>[
        tab(
          key: const Key('right-tab-inspector'),
          label: 'Inspector',
          section: _RightPanelSection.inspector,
        ),
        tab(
          key: const Key('right-tab-effects'),
          label: 'Effects',
          section: _RightPanelSection.effects,
        ),
        tab(
          key: const Key('right-tab-layers'),
          label: 'Layers',
          section: _RightPanelSection.layers,
        ),
        tab(
          key: const Key('right-tab-arrange'),
          label: 'Arrange',
          section: _RightPanelSection.arrange,
        ),
      ],
    );
  }

  Widget _buildShapesPicker() {
    final PeelPalette p = context.peel;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        Text(
          'Add Vector Shape',
          style: TextStyle(
            color: p.primaryInk,
            fontSize: 15,
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(height: 12),
        _shapeAddTile(
          icon: Icons.crop_square,
          title: 'Rectangle',
          onTap: () => widget.controller.addShapeLayer(ShapeKind.rectangle),
        ),
        _shapeAddTile(
          icon: Icons.rounded_corner,
          title: 'Rounded Card',
          onTap: () => widget.controller.addShapeLayer(ShapeKind.roundedCard),
        ),
        _shapeAddTile(
          icon: Icons.circle_outlined,
          title: 'Circle',
          onTap: () => widget.controller.addShapeLayer(ShapeKind.circle),
        ),
        _shapeAddTile(
          icon: Icons.label_outline,
          title: 'Pill Badge',
          onTap: () => widget.controller.addShapeLayer(ShapeKind.pillBadge),
        ),
      ],
    );
  }

  Widget _shapeAddTile({
    required IconData icon,
    required String title,
    required VoidCallback onTap,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: OutlinedButton.icon(
        onPressed: onTap,
        icon: Icon(icon, size: 18),
        label: Align(
          alignment: Alignment.centerLeft,
          child: Text(title),
        ),
      ),
    );
  }

  Widget _buildLayersPanel(
    StudioProject project, {
    VoidCallback? onStateMutated,
  }) {
    final PeelPalette p = context.peel;
    // Display top-most layer first for intuitive visual stacking order.
    final List<CanvasLayer> reversed = project.layers.reversed.toList();
    final List<CanvasLayer> selectedLayers = widget.controller.selectedLayers;
    final CanvasLayer? singleSelected =
        selectedLayers.length == 1 ? selectedLayers.first : null;
    final bool hasSelection = selectedLayers.isNotEmpty;
    final bool hasUnlockedSelection = _unlockedSelectedCount() > 0;

    return Column(
      children: <Widget>[
        // Selection & Grouping Toolbar
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: <Widget>[
                  FilterChip(
                    key: const Key('layers-multiselect-toggle'),
                    label: const Text('Multi-Select'),
                    selected: _multiSelectMode,
                    onSelected: (bool value) {
                      setState(() => _multiSelectMode = value);
                      onStateMutated?.call();
                    },
                  ),
                  ActionChip(
                    key: const Key('layers-select-all'),
                    label: const Text('Select All'),
                    onPressed: project.layers.isEmpty
                        ? null
                        : widget.controller.selectAllLayers,
                  ),
                  ActionChip(
                    key: const Key('layers-group-button'),
                    label: const Text('Group'),
                    onPressed: widget.controller.canGroupSelection
                        ? widget.controller.groupSelectedLayers
                        : null,
                  ),
                  ActionChip(
                    key: const Key('layers-ungroup-button'),
                    label: const Text('Ungroup'),
                    onPressed: widget.controller.canUngroupSelection
                        ? widget.controller.ungroupSelectedLayers
                        : null,
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 4,
                runSpacing: 4,
                children: <Widget>[
                  OutlinedButton.icon(
                    key: const Key('layers-duplicate-button'),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(PeelTheme.minTouchTarget, 44),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                    ),
                    onPressed: hasSelection
                        ? widget.controller.duplicateSelectedLayers
                        : null,
                    icon: const Icon(Icons.copy_all_outlined, size: 16),
                    label: const Text('Duplicate'),
                  ),
                  OutlinedButton.icon(
                    key: const Key('layers-copy-button'),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(PeelTheme.minTouchTarget, 44),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                    ),
                    onPressed: hasSelection
                        ? widget.controller.copySelectedLayers
                        : null,
                    icon: const Icon(Icons.content_copy_outlined, size: 16),
                    label: const Text('Copy'),
                  ),
                  OutlinedButton.icon(
                    key: const Key('layers-paste-button'),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(PeelTheme.minTouchTarget, 44),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                    ),
                    onPressed: widget.controller.hasClipboard
                        ? widget.controller.pasteLayers
                        : null,
                    icon: const Icon(Icons.content_paste_outlined, size: 16),
                    label: const Text('Paste'),
                  ),
                  OutlinedButton.icon(
                    key: const Key('layers-delete-button'),
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size(PeelTheme.minTouchTarget, 44),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      foregroundColor: p.destructive,
                    ),
                    onPressed: hasUnlockedSelection
                        ? widget.controller.deleteSelectedLayers
                        : null,
                    icon: const Icon(Icons.delete_outline, size: 16),
                    label: const Text('Delete'),
                  ),
                ],
              ),
              if (singleSelected != null) ...<Widget>[
                const SizedBox(height: 6),
                Wrap(
                  spacing: 4,
                  runSpacing: 4,
                  children: <Widget>[
                    _zOrderButton(
                      key: const Key('layer-order-front'),
                      label: 'Front',
                      icon: Icons.vertical_align_top,
                      onPressed: singleSelected.locked
                          ? null
                          : () => widget.controller
                              .bringLayerToFront(singleSelected.id),
                    ),
                    _zOrderButton(
                      key: const Key('layer-order-forward'),
                      label: 'Forward',
                      icon: Icons.arrow_upward,
                      onPressed: singleSelected.locked
                          ? null
                          : () => widget.controller
                              .bringLayerForward(singleSelected.id),
                    ),
                    _zOrderButton(
                      key: const Key('layer-order-backward'),
                      label: 'Backward',
                      icon: Icons.arrow_downward,
                      onPressed: singleSelected.locked
                          ? null
                          : () => widget.controller
                              .sendLayerBackward(singleSelected.id),
                    ),
                    _zOrderButton(
                      key: const Key('layer-order-back'),
                      label: 'Back',
                      icon: Icons.vertical_align_bottom,
                      onPressed: singleSelected.locked
                          ? null
                          : () => widget.controller
                              .sendLayerToBack(singleSelected.id),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(
          child: reversed.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Text(
                      'No layers yet. Add a text, shape, or PNG image layer to start.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: p.secondaryInk),
                    ),
                  ),
                )
              : ReorderableListView.builder(
                  key: const Key('layers-reorderable-list'),
                  padding: const EdgeInsets.all(10),
                  buildDefaultDragHandles: false,
                  itemCount: reversed.length,
                  // Keep `onReorder` for cross-SDK compatibility with pre-3.47 Flutter
                  // while silencing Flutter 3.47's deprecation lint for `onReorderItem`.
                  // ignore: deprecated_member_use
                  onReorder: (int oldUiIndex, int newUiIndex) {
                    int targetUiIndex = newUiIndex;
                    if (targetUiIndex > oldUiIndex) {
                      targetUiIndex -= 1;
                    }
                    if (oldUiIndex == targetUiIndex) return;
                    final int stackOld = project.layers.length - 1 - oldUiIndex;
                    final int stackNew =
                        project.layers.length - 1 - targetUiIndex;
                    widget.controller.reorderLayerByIndex(stackOld, stackNew);
                  },
                  itemBuilder: (BuildContext context, int index) {
                    final PeelPalette itemPalette = context.peel;
                    final CanvasLayer layer = reversed[index];
                    final bool isSelected =
                        widget.controller.isLayerSelected(layer.id);
                    return Padding(
                      key: ValueKey<String>('layer-item-${layer.id}'),
                      padding: const EdgeInsets.only(bottom: 6),
                      child: Material(
                        color: isSelected
                            ? itemPalette.studioIndigoSoft
                            : itemPalette.studioBackdrop,
                        borderRadius: BorderRadius.circular(10),
                        child: InkWell(
                          key: Key('layer-row-${layer.id}'),
                          borderRadius: BorderRadius.circular(10),
                          onTap: () {
                            widget.controller.selectLayer(
                              layer.id,
                              additive: _multiSelectMode || _isShiftPressed,
                            );
                          },
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 6,
                            ),
                            child: Row(
                              children: <Widget>[
                                if (_multiSelectMode ||
                                    widget.controller.hasMultiSelection)
                                  Padding(
                                    padding: const EdgeInsets.only(right: 4),
                                    child: Icon(
                                      isSelected
                                          ? Icons.check_box
                                          : Icons.check_box_outline_blank,
                                      size: 20,
                                      color: isSelected
                                          ? itemPalette.studioIndigo
                                          : itemPalette.secondaryInk,
                                    ),
                                  ),
                                _buildLayerThumbnail(itemPalette, layer),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: <Widget>[
                                      Text(
                                        layer.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: itemPalette.primaryInk,
                                          fontSize: 13,
                                          fontWeight: isSelected
                                              ? FontWeight.w700
                                              : FontWeight.w600,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Wrap(
                                        spacing: 4,
                                        runSpacing: 2,
                                        children: <Widget>[
                                          _layerMiniBadge(
                                            itemPalette,
                                            switch (layer.type) {
                                              LayerType.image => 'Image',
                                              LayerType.text => 'Text',
                                              LayerType.shape => 'Shape',
                                            },
                                          ),
                                          if (layer.groupId != null)
                                            _layerMiniBadge(
                                              itemPalette,
                                              'Grouped',
                                              highlighted: true,
                                            ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 4),
                                IconButton(
                                  key: Key('layer-rename-${layer.id}'),
                                  tooltip: 'Rename ${layer.name}',
                                  padding: EdgeInsets.zero,
                                  visualDensity: VisualDensity.compact,
                                  constraints: const BoxConstraints(
                                    minWidth: 36,
                                    minHeight: PeelTheme.minTouchTarget,
                                  ),
                                  icon: const Icon(Icons.edit_outlined, size: 17),
                                  onPressed: layer.locked
                                      ? null
                                      : () => _openRenameLayerDialog(layer),
                                ),
                                IconButton(
                                  key: Key('layer-visibility-${layer.id}'),
                                  tooltip: layer.visible
                                      ? 'Hide layer'
                                      : 'Show layer',
                                  padding: EdgeInsets.zero,
                                  visualDensity: VisualDensity.compact,
                                  constraints: const BoxConstraints(
                                    minWidth: 36,
                                    minHeight: PeelTheme.minTouchTarget,
                                  ),
                                  icon: Icon(
                                    layer.visible
                                        ? Icons.visibility_outlined
                                        : Icons.visibility_off_outlined,
                                    size: 17,
                                  ),
                                  onPressed: () => widget.controller
                                      .toggleLayerVisibility(layer.id),
                                ),
                                IconButton(
                                  key: Key('layer-lock-${layer.id}'),
                                  tooltip: layer.locked
                                      ? 'Unlock layer'
                                      : 'Lock layer',
                                  padding: EdgeInsets.zero,
                                  visualDensity: VisualDensity.compact,
                                  constraints: const BoxConstraints(
                                    minWidth: 36,
                                    minHeight: PeelTheme.minTouchTarget,
                                  ),
                                  icon: Icon(
                                    layer.locked
                                        ? Icons.lock
                                        : Icons.lock_open_outlined,
                                    size: 17,
                                  ),
                                  onPressed: () => widget.controller
                                      .toggleLayerLock(layer.id),
                                ),
                                ReorderableDragStartListener(
                                  index: index,
                                  child: SizedBox(
                                    width: 32,
                                    height: PeelTheme.minTouchTarget,
                                    child: Center(
                                      child: Icon(
                                        Icons.drag_handle,
                                        size: 18,
                                        color: itemPalette.secondaryInk,
                                        semanticLabel: 'Drag to reorder layer',
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _zOrderButton({
    required Key key,
    required String label,
    required IconData icon,
    required VoidCallback? onPressed,
  }) {
    return OutlinedButton.icon(
      key: key,
      style: OutlinedButton.styleFrom(
        minimumSize: const Size(PeelTheme.minTouchTarget, 44),
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      ),
      onPressed: onPressed,
      icon: Icon(icon, size: 15),
      label: Text(label, style: const TextStyle(fontSize: 12)),
    );
  }

  Widget _buildLayerThumbnail(PeelPalette p, CanvasLayer layer) {
    if (layer.type == LayerType.image) {
      final Uint8List? bytes = _decodeLayerThumbnail(layer);
      return Container(
        width: 34,
        height: 34,
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          color: p.studioSurface,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: p.borderStrong),
        ),
        child: bytes != null
            ? Image.memory(
                bytes,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                errorBuilder: (
                  BuildContext context,
                  Object error,
                  StackTrace? stackTrace,
                ) =>
                    Icon(
                  Icons.image_outlined,
                  size: 18,
                  color: p.secondaryInk,
                ),
              )
            : Icon(
                Icons.image_outlined,
                size: 18,
                color: p.secondaryInk,
              ),
      );
    }

    if (layer.type == LayerType.text) {
      final Color glyphColor = p.isDark
          ? (layer.fillColor.computeLuminance() < 0.08
              ? p.primaryInk
              : layer.fillColor)
          : (layer.fillColor == Colors.white ? p.primaryInk : layer.fillColor);
      return Container(
        width: 34,
        height: 34,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: p.studioSurface,
          borderRadius: BorderRadius.circular(6),
          border: Border.all(color: p.borderStrong),
        ),
        child: Text(
          'T',
          style: TextStyle(
            color: glyphColor,
            fontSize: 17,
            fontWeight: FontWeight.w800,
          ),
        ),
      );
    }

    return Container(
      width: 34,
      height: 34,
      decoration: BoxDecoration(
        color: layer.fillColor,
        shape: layer.shapeKind == ShapeKind.circle
            ? BoxShape.circle
            : BoxShape.rectangle,
        borderRadius: layer.shapeKind == ShapeKind.circle
            ? null
            : BorderRadius.circular(6),
        border: Border.all(
          color: layer.strokeWidth > 0 ? layer.strokeColor : p.borderStrong,
          width: layer.strokeWidth > 0 ? 2 : 1,
        ),
      ),
    );
  }

  Widget _layerMiniBadge(
    PeelPalette p,
    String label, {
    bool highlighted = false,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: highlighted ? p.goldSoft : p.studioSurface,
        borderRadius: BorderRadius.circular(999),
        border: Border.all(
          color: highlighted ? p.peelGold : p.border,
        ),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: p.primaryInk,
          fontSize: 10,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }

  Widget _buildArrangePanel(StudioProject project, CanvasLayer? selected) {
    final PeelPalette p = context.peel;
    final List<CanvasLayer> selectedLayers = widget.controller.selectedLayers;
    final int unlockedCount = _unlockedSelectedCount();
    final bool canAlign = unlockedCount >= 1;
    final bool canDistribute = unlockedCount >= 3;
    final String alignHeading =
        selectedLayers.length >= 2 ? 'Align Selection' : 'Align to Page';

    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        Text(
          alignHeading,
          key: const Key('arrange-align-heading'),
          style: TextStyle(
            color: p.primaryInk,
            fontSize: 14,
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            _arrangeIconButton(
              key: const Key('align-left'),
              tooltip: 'Align left',
              label: 'Left',
              icon: Icons.align_horizontal_left,
              onPressed: canAlign
                  ? () => widget.controller
                      .alignSelectedLayers(LayerAlignDirection.left)
                  : null,
            ),
            _arrangeIconButton(
              key: const Key('align-center-h'),
              tooltip: 'Align center horizontally',
              label: 'Center H',
              icon: Icons.align_horizontal_center,
              onPressed: canAlign
                  ? () => widget.controller
                      .alignSelectedLayers(LayerAlignDirection.centerHorizontal)
                  : null,
            ),
            _arrangeIconButton(
              key: const Key('align-right'),
              tooltip: 'Align right',
              label: 'Right',
              icon: Icons.align_horizontal_right,
              onPressed: canAlign
                  ? () => widget.controller
                      .alignSelectedLayers(LayerAlignDirection.right)
                  : null,
            ),
            _arrangeIconButton(
              key: const Key('align-top'),
              tooltip: 'Align top',
              label: 'Top',
              icon: Icons.align_vertical_top,
              onPressed: canAlign
                  ? () => widget.controller
                      .alignSelectedLayers(LayerAlignDirection.top)
                  : null,
            ),
            _arrangeIconButton(
              key: const Key('align-center-v'),
              tooltip: 'Align center vertically',
              label: 'Center V',
              icon: Icons.align_vertical_center,
              onPressed: canAlign
                  ? () => widget.controller
                      .alignSelectedLayers(LayerAlignDirection.centerVertical)
                  : null,
            ),
            _arrangeIconButton(
              key: const Key('align-bottom'),
              tooltip: 'Align bottom',
              label: 'Bottom',
              icon: Icons.align_vertical_bottom,
              onPressed: canAlign
                  ? () => widget.controller
                      .alignSelectedLayers(LayerAlignDirection.bottom)
                  : null,
            ),
          ],
        ),
        const SizedBox(height: 16),
        Text(
          'Distribute',
          style: TextStyle(
            color: p.primaryInk,
            fontSize: 14,
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            OutlinedButton.icon(
              key: const Key('distribute-horizontal'),
              onPressed: canDistribute
                  ? () => widget.controller
                      .distributeSelectedLayers(LayerDistributeAxis.horizontal)
                  : null,
              icon: const Icon(Icons.horizontal_distribute, size: 17),
              label: const Text('Space Horizontally'),
            ),
            OutlinedButton.icon(
              key: const Key('distribute-vertical'),
              onPressed: canDistribute
                  ? () => widget.controller
                      .distributeSelectedLayers(LayerDistributeAxis.vertical)
                  : null,
              icon: const Icon(Icons.vertical_distribute, size: 17),
              label: const Text('Space Vertically'),
            ),
          ],
        ),
        if (!canDistribute) ...<Widget>[
          const SizedBox(height: 6),
          Text(
            'Select 3 or more unlocked layers to distribute evenly.',
            style: TextStyle(
              color: p.secondaryInk,
              fontSize: 12,
            ),
          ),
        ],
        const SizedBox(height: 16),
        Text(
          'Flip & Group',
          style: TextStyle(
            color: p.primaryInk,
            fontSize: 14,
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            OutlinedButton.icon(
              key: const Key('arrange-flip-h'),
              onPressed: canAlign
                  ? widget.controller.flipSelectedLayersHorizontal
                  : null,
              icon: const Icon(Icons.flip, size: 17),
              label: const Text('Flip H'),
            ),
            OutlinedButton.icon(
              key: const Key('arrange-flip-v'),
              onPressed: canAlign
                  ? widget.controller.flipSelectedLayersVertical
                  : null,
              icon: const RotatedBox(
                quarterTurns: 1,
                child: Icon(Icons.flip, size: 17),
              ),
              label: const Text('Flip V'),
            ),
            OutlinedButton.icon(
              key: const Key('arrange-group-button'),
              onPressed: widget.controller.canGroupSelection
                  ? widget.controller.groupSelectedLayers
                  : null,
              icon: const Icon(Icons.workspaces_outline, size: 17),
              label: const Text('Group'),
            ),
            OutlinedButton.icon(
              key: const Key('arrange-ungroup-button'),
              onPressed: widget.controller.canUngroupSelection
                  ? widget.controller.ungroupSelectedLayers
                  : null,
              icon: const Icon(Icons.layers_clear_outlined, size: 17),
              label: const Text('Ungroup'),
            ),
          ],
        ),
        if (selectedLayers.length >= 2) ...<Widget>[
          const SizedBox(height: 16),
          Text(
            'Scale Selection',
            key: const Key('arrange-scale-heading'),
            style: TextStyle(
              color: p.primaryInk,
              fontSize: 14,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 8),
          Builder(
            builder: (BuildContext context) {
              final bool canScaleSelection = selectedLayers.length >= 2 &&
                  selectedLayers.every((CanvasLayer l) => !l.locked);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: <Widget>[
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: <Widget>[
                      _arrangeScaleButton(
                        key: const Key('arrange-scale-down-10'),
                        tooltip: 'Scale selection down by 10%',
                        label: '-10%',
                        onPressed: canScaleSelection
                            ? () => _scaleSelectedLayers(0.9)
                            : null,
                      ),
                      _arrangeScaleButton(
                        key: const Key('arrange-scale-up-10'),
                        tooltip: 'Scale selection up by 10%',
                        label: '+10%',
                        onPressed: canScaleSelection
                            ? () => _scaleSelectedLayers(1.1)
                            : null,
                      ),
                      _arrangeScaleButton(
                        key: const Key('arrange-scale-50'),
                        tooltip: 'Scale selection to 50%',
                        label: '50%',
                        onPressed: canScaleSelection
                            ? () => _scaleSelectedLayers(0.5)
                            : null,
                      ),
                      _arrangeScaleButton(
                        key: const Key('arrange-scale-200'),
                        tooltip: 'Scale selection to 200%',
                        label: '200%',
                        onPressed: canScaleSelection
                            ? () => _scaleSelectedLayers(2.0)
                            : null,
                      ),
                    ],
                  ),
                  if (!canScaleSelection) ...<Widget>[
                    const SizedBox(height: 6),
                    Text(
                      'Unlock all selected layers to scale the selection.',
                      style: TextStyle(
                        color: p.secondaryInk,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ],
              );
            },
          ),
        ],
        if (selected != null && !widget.controller.hasMultiSelection) ...<Widget>[
          const SizedBox(height: 18),
          _buildExactGeometrySection(selected),
        ],
        const SizedBox(height: 18),
        const Divider(height: 1),
        const SizedBox(height: 16),
        Text(
          'Page Background',
          key: const Key('arrange-page-bg-heading'),
          style: TextStyle(
            color: p.primaryInk,
            fontSize: 14,
            fontWeight: FontWeight.w800,
          ),
        ),
        const SizedBox(height: 8),
        _buildColorSwatches(
          selectedColor: project.backgroundColor,
          onSelect: widget.controller.setActiveProjectBackgroundColor,
          swatchKeyPrefix: 'arrange-page-bg-swatch',
        ),
        const SizedBox(height: 10),
        _HexColorInput(
          fieldKey: const Key('arrange-page-bg-hex'),
          color: project.backgroundColor,
          label: 'Page Background Hex (#RRGGBB)',
          onColorSubmitted: widget.controller.setActiveProjectBackgroundColor,
        ),
      ],
    );
  }

  void _scaleSelectedLayers(double factor) {
    final List<CanvasLayer> selectedLayers = widget.controller.selectedLayers;
    if (selectedLayers.length < 2 ||
        selectedLayers.any((CanvasLayer l) => l.locked)) {
      return;
    }

    double minX = selectedLayers.first.x;
    double minY = selectedLayers.first.y;
    double maxX = selectedLayers.first.x + selectedLayers.first.width;
    double maxY = selectedLayers.first.y + selectedLayers.first.height;
    for (final CanvasLayer layer in selectedLayers.skip(1)) {
      if (layer.x < minX) minX = layer.x;
      if (layer.y < minY) minY = layer.y;
      if (layer.x + layer.width > maxX) maxX = layer.x + layer.width;
      if (layer.y + layer.height > maxY) maxY = layer.y + layer.height;
    }
    widget.controller.resizeSelectedLayersBy(
      scaleX: factor,
      scaleY: factor,
      anchorX: (minX + maxX) / 2.0,
      anchorY: (minY + maxY) / 2.0,
    );
  }

  Widget _arrangeScaleButton({
    required Key key,
    required String tooltip,
    required String label,
    required VoidCallback? onPressed,
  }) {
    return Tooltip(
      message: tooltip,
      child: OutlinedButton(
        key: key,
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(PeelTheme.minTouchTarget, 44),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        ),
        onPressed: onPressed,
        child: Text(label, style: const TextStyle(fontSize: 12)),
      ),
    );
  }

  Widget _arrangeIconButton({
    required Key key,
    required String tooltip,
    required String label,
    required IconData icon,
    required VoidCallback? onPressed,
  }) {
    return Tooltip(
      message: tooltip,
      child: OutlinedButton.icon(
        key: key,
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(PeelTheme.minTouchTarget, 44),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        ),
        onPressed: onPressed,
        icon: Icon(icon, size: 16),
        label: Text(label, style: const TextStyle(fontSize: 12)),
      ),
    );
  }

  Widget _buildExactGeometrySection(CanvasLayer layer) {
    final PeelPalette p = context.peel;
    final bool locked = layer.locked;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                'Exact Geometry',
                style: TextStyle(
                  color: p.primaryInk,
                  fontSize: 14,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            OutlinedButton.icon(
              key: const Key('geometry-aspect-lock'),
              style: OutlinedButton.styleFrom(
                minimumSize: const Size(PeelTheme.minTouchTarget, 44),
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                backgroundColor:
                    layer.aspectRatioLocked ? p.studioIndigoSoft : null,
              ),
              onPressed: locked
                  ? null
                  : () =>
                      widget.controller.toggleLayerAspectRatioLock(layer.id),
              icon: Icon(
                layer.aspectRatioLocked ? Icons.link : Icons.link_off,
                size: 16,
              ),
              label: Text(
                layer.aspectRatioLocked ? 'Ratio Locked' : 'Lock Ratio',
                style: const TextStyle(fontSize: 12),
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        _GeometryNumericRow(
          label: 'X',
          unit: 'px',
          value: layer.x,
          step: 10,
          enabled: !locked,
          fieldKey: const Key('geometry-x-field'),
          decKey: const Key('geometry-x-dec'),
          incKey: const Key('geometry-x-inc'),
          onCommit: (double val) =>
              widget.controller.setLayerGeometry(layer.id, x: val),
        ),
        const SizedBox(height: 8),
        _GeometryNumericRow(
          label: 'Y',
          unit: 'px',
          value: layer.y,
          step: 10,
          enabled: !locked,
          fieldKey: const Key('geometry-y-field'),
          decKey: const Key('geometry-y-dec'),
          incKey: const Key('geometry-y-inc'),
          onCommit: (double val) =>
              widget.controller.setLayerGeometry(layer.id, y: val),
        ),
        const SizedBox(height: 8),
        _GeometryNumericRow(
          label: 'W',
          unit: 'px',
          value: layer.width,
          step: 10,
          minValue: 16,
          enabled: !locked,
          fieldKey: const Key('geometry-w-field'),
          decKey: const Key('geometry-w-dec'),
          incKey: const Key('geometry-w-inc'),
          onCommit: (double val) =>
              widget.controller.setLayerGeometry(layer.id, width: val),
        ),
        const SizedBox(height: 8),
        _GeometryNumericRow(
          label: 'H',
          unit: 'px',
          value: layer.height,
          step: 10,
          minValue: 16,
          enabled: !locked,
          fieldKey: const Key('geometry-h-field'),
          decKey: const Key('geometry-h-dec'),
          incKey: const Key('geometry-h-inc'),
          onCommit: (double val) =>
              widget.controller.setLayerGeometry(layer.id, height: val),
        ),
        const SizedBox(height: 8),
        _GeometryNumericRow(
          label: 'Rot',
          unit: '°',
          value: layer.rotation,
          step: 15,
          enabled: !locked,
          fieldKey: const Key('geometry-rotation-field'),
          decKey: const Key('geometry-rotation-dec'),
          incKey: const Key('geometry-rotation-inc'),
          onCommit: (double val) =>
              widget.controller.setLayerGeometry(layer.id, rotation: val),
        ),
      ],
    );
  }

  Widget _buildLayerInspector(StudioProject project, CanvasLayer? selected) {
    final PeelPalette p = context.peel;
    if (widget.controller.hasMultiSelection) {
      final List<CanvasLayer> selectedLayers = widget.controller.selectedLayers;
      final bool hasUnlocked = _unlockedSelectedCount() > 0;
      return SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
          Text(
            '${selectedLayers.length} Layers Selected',
            key: const Key('inspector-multi-select-heading'),
            style: TextStyle(
              color: p.primaryInk,
              fontSize: 15,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              FilledButton.icon(
                onPressed: widget.controller.canGroupSelection
                    ? widget.controller.groupSelectedLayers
                    : null,
                icon: const Icon(Icons.workspaces_outline, size: 17),
                label: const Text('Group'),
              ),
              OutlinedButton.icon(
                onPressed: widget.controller.canUngroupSelection
                    ? widget.controller.ungroupSelectedLayers
                    : null,
                icon: const Icon(Icons.layers_clear_outlined, size: 17),
                label: const Text('Ungroup'),
              ),
              OutlinedButton.icon(
                onPressed: widget.controller.duplicateSelectedLayers,
                icon: const Icon(Icons.copy_all_outlined, size: 17),
                label: const Text('Duplicate'),
              ),
              OutlinedButton.icon(
                onPressed: hasUnlocked
                    ? widget.controller.flipSelectedLayersHorizontal
                    : null,
                icon: const Icon(Icons.flip, size: 17),
                label: const Text('Flip H'),
              ),
              OutlinedButton.icon(
                onPressed: hasUnlocked
                    ? widget.controller.flipSelectedLayersVertical
                    : null,
                icon: const RotatedBox(
                  quarterTurns: 1,
                  child: Icon(Icons.flip, size: 17),
                ),
                label: const Text('Flip V'),
              ),
              OutlinedButton.icon(
                style: OutlinedButton.styleFrom(
                  foregroundColor: p.destructive,
                ),
                onPressed: hasUnlocked
                    ? widget.controller.deleteSelectedLayers
                    : null,
                icon: const Icon(Icons.delete_outline, size: 17),
                label: const Text('Delete'),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: p.studioBackdrop,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: p.border),
            ),
            child: Text(
              _aiRePromptDisabledReason(selected),
              style: TextStyle(
                color: p.secondaryInk,
                fontSize: 12,
                height: 1.4,
              ),
            ),
          ),
        ],
        ),
      );
    }

    if (selected == null) {
      return SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
          Text(
            'Canvas Background',
            style: TextStyle(
              color: p.primaryInk,
              fontSize: 14,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 10),
          _buildColorSwatches(
            selectedColor: project.backgroundColor,
            onSelect: widget.controller.setCanvasBackgroundColor,
          ),
          const SizedBox(height: 10),
          _HexColorInput(
            fieldKey: const Key('inspector-canvas-bg-hex'),
            color: project.backgroundColor,
            label: 'Background Hex',
            onColorSubmitted: widget.controller.setCanvasBackgroundColor,
          ),
          const SizedBox(height: 16),
          Text(
            'Tap any layer on the canvas or in the Layers list to edit its text, colors, crop, geometry, or opacity.',
            style: TextStyle(
              color: p.secondaryInk,
              fontSize: 13,
              height: 1.4,
            ),
          ),
        ],
        ),
      );
    }

    final bool locked = selected.locked;
    final bool isBold = selected.fontWeight.value >= FontWeight.w600.value;
    final String selectedFontFamily = _fontFamilies.contains(selected.fontFamily)
        ? selected.fontFamily
        : _fontFamilies.first;

    return SingleChildScrollView(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                selected.name,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: p.primaryInk,
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                ),
              ),
            ),
            IconButton(
              key: const Key('inspector-rename-button'),
              tooltip: 'Rename layer',
              onPressed: locked ? null : () => _openRenameLayerDialog(selected),
              icon: const Icon(Icons.edit_outlined, size: 19),
            ),
            IconButton(
              key: const Key('inspector-delete-button'),
              tooltip: 'Delete layer',
              onPressed: locked ? null : widget.controller.deleteSelectedLayers,
              icon: Icon(
                Icons.delete_outline,
                color: locked ? p.mutedSlate : p.destructive,
              ),
            ),
          ],
        ),
        if (locked) ...<Widget>[
          const SizedBox(height: 6),
          Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: p.goldSoft,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: p.peelGold),
            ),
            child: Row(
              children: <Widget>[
                Icon(Icons.lock_outline, size: 16, color: p.primaryInk),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Layer is locked. Unlock it in the Layers list to edit.',
                    style: TextStyle(
                      color: p.primaryInk,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
        if (!widget.hideAiAndQuota) ...<Widget>[
          const SizedBox(height: 10),
          OutlinedButton.icon(
            key: const Key('editor-open-layer-reprompt-button'),
            onPressed: () => _openSingleLayerAiSheet(selected),
            icon: Icon(
              Icons.auto_awesome_outlined,
              size: 17,
              color: widget.controller.canAiRePromptSelectedLayer
                  ? p.studioIndigo
                  : p.mutedSlate,
            ),
            label: const Text('AI Re-Prompt Layer'),
          ),
          if (!widget.controller.canAiRePromptSelectedLayer) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              _aiRePromptDisabledReason(selected),
              key: const Key('inspector-ai-reprompt-hint'),
              style: TextStyle(
                color: p.secondaryInk,
                fontSize: 12,
                height: 1.35,
              ),
            ),
          ],
        ],
        const SizedBox(height: 12),

        // TEXT INSPECTOR
        if (selected.type == LayerType.text) ...<Widget>[
          Text(
            'Live Text Copy',
            style: TextStyle(
              color: p.primaryInk,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          TextField(
            key: const Key('inspector-text-field'),
            controller: _textEditController,
            enabled: !locked,
            maxLines: 3,
            onChanged: (String value) {
              widget.controller.updateTextLayer(selected.id, text: value);
            },
          ),
          if (widget.controller.canSplitSelectedTextLines) ...<Widget>[
            const SizedBox(height: 8),
            OutlinedButton.icon(
              key: const Key('editor-split-text-lines-button'),
              onPressed: () {
                final bool didSplit =
                    widget.controller.splitSelectedMultilineTextLayer();
                if (didSplit) {
                  _showSnack(
                    'Split text lines into separate layers (0 credits).',
                  );
                }
              },
              icon: const Icon(Icons.wrap_text_outlined, size: 17),
              label: const Text('Split Lines (0 credits)'),
            ),
          ],
          const SizedBox(height: 12),
          Text(
            'Font Family',
            style: TextStyle(
              color: p.primaryInk,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          InputDecorator(
            decoration: const InputDecoration(
              isDense: true,
              contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                key: const Key('inspector-font-family'),
                isExpanded: true,
                value: selectedFontFamily,
                items: _fontFamilies
                    .map(
                      (String family) => DropdownMenuItem<String>(
                        value: family,
                        child: Text(family),
                      ),
                    )
                    .toList(),
                onChanged: locked
                    ? null
                    : (String? value) {
                        if (value != null) {
                          widget.controller.updateLayerTextStyle(
                            selected.id,
                            fontFamily: value,
                          );
                        }
                      },
              ),
            ),
          ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  'Font Size: ${selected.fontSize.round()} px',
                  style: TextStyle(
                    color: p.primaryInk,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              IconButton(
                key: const Key('inspector-font-size-dec'),
                tooltip: 'Decrease font size',
                onPressed: locked
                    ? null
                    : () => widget.controller.updateLayerTextStyle(
                          selected.id,
                          fontSize: (selected.fontSize - 4).clamp(12.0, 180.0),
                        ),
                icon: const Icon(Icons.remove, size: 18),
              ),
              IconButton(
                key: const Key('inspector-font-size-inc'),
                tooltip: 'Increase font size',
                onPressed: locked
                    ? null
                    : () => widget.controller.updateLayerTextStyle(
                          selected.id,
                          fontSize: (selected.fontSize + 4).clamp(12.0, 180.0),
                        ),
                icon: const Icon(Icons.add, size: 18),
              ),
            ],
          ),
          Slider(
            key: const Key('inspector-font-size-slider'),
            value: selected.fontSize.clamp(12.0, 180.0),
            min: 12,
            max: 180,
            activeColor: p.studioIndigo,
            onChangeStart: locked
                ? null
                : (_) => widget.controller.beginTransformGesture(),
            onChangeEnd: locked
                ? null
                : (_) => widget.controller.endTransformGesture(),
            onChanged: locked
                ? null
                : (double value) {
                    widget.controller.updateLayerTextStyle(
                      selected.id,
                      fontSize: value,
                    );
                  },
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              FilterChip(
                key: const Key('inspector-text-bold'),
                label: const Text('Bold'),
                selected: isBold,
                onSelected: locked
                    ? null
                    : (bool next) => widget.controller.updateLayerTextStyle(
                          selected.id,
                          fontWeight: next ? FontWeight.w700 : FontWeight.w400,
                        ),
              ),
              FilterChip(
                key: const Key('inspector-text-italic'),
                label: const Text('Italic'),
                selected: selected.isItalic,
                onSelected: locked
                    ? null
                    : (bool next) => widget.controller.updateLayerTextStyle(
                          selected.id,
                          isItalic: next,
                        ),
              ),
              FilterChip(
                key: const Key('inspector-text-underline'),
                label: const Text('Underline'),
                selected: selected.isUnderline,
                onSelected: locked
                    ? null
                    : (bool next) => widget.controller.updateLayerTextStyle(
                          selected.id,
                          isUnderline: next,
                        ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          SegmentedButton<LayerTextAlign>(
            segments: const <ButtonSegment<LayerTextAlign>>[
              ButtonSegment<LayerTextAlign>(
                value: LayerTextAlign.left,
                tooltip: 'Align left',
                icon: Icon(
                  Icons.format_align_left,
                  size: 16,
                  semanticLabel: 'Align left',
                ),
              ),
              ButtonSegment<LayerTextAlign>(
                value: LayerTextAlign.center,
                tooltip: 'Align center',
                icon: Icon(
                  Icons.format_align_center,
                  size: 16,
                  semanticLabel: 'Align center',
                ),
              ),
              ButtonSegment<LayerTextAlign>(
                value: LayerTextAlign.right,
                tooltip: 'Align right',
                icon: Icon(
                  Icons.format_align_right,
                  size: 16,
                  semanticLabel: 'Align right',
                ),
              ),
            ],
            selected: <LayerTextAlign>{selected.textAlign},
            onSelectionChanged: locked
                ? null
                : (Set<LayerTextAlign> next) {
                    widget.controller.updateLayerTextStyle(
                      selected.id,
                      textAlign: next.first,
                    );
                  },
          ),
          const SizedBox(height: 12),
          Text(
            'Line Height: ${selected.lineHeight.toStringAsFixed(2)}',
            style: TextStyle(
              color: p.primaryInk,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          Slider(
            key: const Key('inspector-line-height-slider'),
            value: selected.lineHeight.clamp(0.8, 2.5),
            min: 0.8,
            max: 2.5,
            activeColor: p.studioIndigo,
            onChangeStart: locked
                ? null
                : (_) => widget.controller.beginTransformGesture(),
            onChangeEnd: locked
                ? null
                : (_) => widget.controller.endTransformGesture(),
            onChanged: locked
                ? null
                : (double value) => widget.controller.updateLayerTextStyle(
                      selected.id,
                      lineHeight: value,
                    ),
          ),
          Text(
            'Letter Spacing: ${selected.letterSpacing.toStringAsFixed(1)} px',
            style: TextStyle(
              color: p.primaryInk,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          Slider(
            key: const Key('inspector-letter-spacing-slider'),
            value: selected.letterSpacing.clamp(-2.0, 12.0),
            min: -2.0,
            max: 12.0,
            activeColor: p.studioIndigo,
            onChangeStart: locked
                ? null
                : (_) => widget.controller.beginTransformGesture(),
            onChangeEnd: locked
                ? null
                : (_) => widget.controller.endTransformGesture(),
            onChanged: locked
                ? null
                : (double value) => widget.controller.updateLayerTextStyle(
                      selected.id,
                      letterSpacing: value,
                    ),
          ),
          const SizedBox(height: 8),
          Text(
            'Text Color',
            style: TextStyle(
              color: p.primaryInk,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          _buildColorSwatches(
            selectedColor: selected.fillColor,
            enabled: !locked,
            onSelect: (Color c) => widget.controller.updateLayerTextStyle(
              selected.id,
              color: c,
            ),
          ),
          const SizedBox(height: 8),
          _HexColorInput(
            fieldKey: const Key('inspector-text-color-hex'),
            color: selected.fillColor,
            label: 'Text Hex (#RRGGBB)',
            enabled: !locked,
            onColorSubmitted: (Color c) =>
                widget.controller.updateLayerTextStyle(selected.id, color: c),
          ),
          const SizedBox(height: 16),
        ],

        // SHAPE INSPECTOR
        if (selected.type == LayerType.shape) ...<Widget>[
          Text(
            'Shape Kind',
            style: TextStyle(
              color: p.primaryInk,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 6),
          InputDecorator(
            decoration: const InputDecoration(
              isDense: true,
              contentPadding: EdgeInsets.symmetric(horizontal: 12, vertical: 4),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<ShapeKind>(
                key: const Key('inspector-shape-kind'),
                isExpanded: true,
                value: selected.shapeKind,
                items: const <DropdownMenuItem<ShapeKind>>[
                  DropdownMenuItem<ShapeKind>(
                    value: ShapeKind.rectangle,
                    child: Text('Rectangle'),
                  ),
                  DropdownMenuItem<ShapeKind>(
                    value: ShapeKind.roundedCard,
                    child: Text('Rounded Card'),
                  ),
                  DropdownMenuItem<ShapeKind>(
                    value: ShapeKind.circle,
                    child: Text('Circle'),
                  ),
                  DropdownMenuItem<ShapeKind>(
                    value: ShapeKind.pillBadge,
                    child: Text('Pill Badge'),
                  ),
                ],
                onChanged: locked
                    ? null
                    : (ShapeKind? kind) {
                        if (kind != null) {
                          widget.controller.updateLayerShapeStyle(
                            selected.id,
                            shapeKind: kind,
                          );
                        }
                      },
              ),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            'Fill Color',
            style: TextStyle(
              color: p.primaryInk,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          _buildColorSwatches(
            selectedColor: selected.fillColor,
            enabled: !locked,
            onSelect: (Color c) => widget.controller.updateLayerShapeStyle(
              selected.id,
              fillColor: c,
            ),
          ),
          const SizedBox(height: 8),
          _HexColorInput(
            fieldKey: const Key('inspector-fill-color-hex'),
            color: selected.fillColor,
            label: 'Fill Hex (#RRGGBB)',
            enabled: !locked,
            onColorSubmitted: (Color c) => widget.controller
                .updateLayerShapeStyle(selected.id, fillColor: c),
          ),
          const SizedBox(height: 14),
          Text(
            'Stroke Width: ${selected.strokeWidth.round()} px',
            style: TextStyle(
              color: p.primaryInk,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          Slider(
            key: const Key('inspector-stroke-width-slider'),
            value: selected.strokeWidth.clamp(0.0, 24.0),
            min: 0,
            max: 24,
            activeColor: p.studioIndigo,
            onChangeStart: locked
                ? null
                : (_) => widget.controller.beginTransformGesture(),
            onChangeEnd: locked
                ? null
                : (_) => widget.controller.endTransformGesture(),
            onChanged: locked
                ? null
                : (double value) => widget.controller.updateLayerShapeStyle(
                      selected.id,
                      strokeWidth: value,
                    ),
          ),
          Text(
            'Stroke Color',
            style: TextStyle(
              color: p.primaryInk,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          _buildColorSwatches(
            selectedColor: selected.strokeColor,
            enabled: !locked,
            onSelect: (Color c) => widget.controller.updateLayerShapeStyle(
              selected.id,
              strokeColor: c,
            ),
          ),
          const SizedBox(height: 8),
          _HexColorInput(
            fieldKey: const Key('inspector-stroke-color-hex'),
            color: selected.strokeColor,
            label: 'Stroke Hex (#RRGGBB)',
            enabled: !locked,
            onColorSubmitted: (Color c) => widget.controller
                .updateLayerShapeStyle(selected.id, strokeColor: c),
          ),
          const SizedBox(height: 12),
          Text(
            'Corner Radius: ${selected.cornerRadius.round()} px',
            style: TextStyle(
              color: p.primaryInk,
              fontSize: 13,
              fontWeight: FontWeight.w700,
            ),
          ),
          Slider(
            key: const Key('inspector-corner-radius-slider'),
            value: selected.cornerRadius.clamp(0.0, 120.0),
            min: 0,
            max: 120,
            activeColor: p.studioIndigo,
            onChangeStart: locked
                ? null
                : (_) => widget.controller.beginTransformGesture(),
            onChangeEnd: locked
                ? null
                : (_) => widget.controller.endTransformGesture(),
            onChanged: locked
                ? null
                : (double value) => widget.controller.updateLayerShapeStyle(
                      selected.id,
                      cornerRadius: value,
                    ),
          ),
          const SizedBox(height: 12),
        ],

        // IMAGE INSPECTOR
        if (selected.type == LayerType.image) ...<Widget>[
          Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: p.studioBackdrop,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: p.border),
            ),
            child: Row(
              children: <Widget>[
                Icon(
                  Icons.image_outlined,
                  size: 18,
                  color: p.studioIndigo,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'PNG Raster Layer • ${selected.width.round()} × ${selected.height.round()} px',
                    style: TextStyle(
                      color: p.primaryInk,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 10),
          Tooltip(
            message: _splitLayerDisabledReason(selected),
            child: FilledButton.icon(
              key: const Key('inspector-split-layer-button'),
              onPressed: widget.controller.canSplitSelectedLayer
                  ? _openLayerSplitSheet
                  : null,
              icon: const Icon(Icons.content_cut_outlined, size: 17),
              label: const Text('Split Layer (0 credits)'),
            ),
          ),
          if (!widget.controller.canSplitSelectedLayer) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              _splitLayerDisabledReason(selected),
              style: TextStyle(
                color: p.secondaryInk,
                fontSize: 12,
                height: 1.35,
              ),
            ),
          ],
          const SizedBox(height: 10),
          OutlinedButton.icon(
            key: const Key('inspector-replace-image-button'),
            onPressed: locked ? null : () => _handleReplaceLayerImage(selected),
            icon: const Icon(Icons.photo_library_outlined, size: 17),
            label: const Text('Replace Image (PNG)'),
          ),
          const SizedBox(height: 14),
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  'Nondestructive Crop',
                  style: TextStyle(
                    color: p.primaryInk,
                    fontSize: 13,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              TextButton(
                key: const Key('inspector-reset-crop-button'),
                onPressed: (!locked && selected.hasCrop)
                    ? () => widget.controller.resetLayerImageCrop(selected.id)
                    : null,
                child: const Text('Reset Crop'),
              ),
            ],
          ),
          _buildCropSlider(
            sliderKey: const Key('inspector-crop-left-slider'),
            label: 'Crop Left',
            value: selected.cropLeft,
            enabled: !locked,
            onChanged: (double v) => widget.controller.setLayerImageCrop(
              selected.id,
              left: v,
            ),
          ),
          _buildCropSlider(
            sliderKey: const Key('inspector-crop-top-slider'),
            label: 'Crop Top',
            value: selected.cropTop,
            enabled: !locked,
            onChanged: (double v) => widget.controller.setLayerImageCrop(
              selected.id,
              top: v,
            ),
          ),
          _buildCropSlider(
            sliderKey: const Key('inspector-crop-right-slider'),
            label: 'Crop Right',
            value: selected.cropRight,
            enabled: !locked,
            onChanged: (double v) => widget.controller.setLayerImageCrop(
              selected.id,
              right: v,
            ),
          ),
          _buildCropSlider(
            sliderKey: const Key('inspector-crop-bottom-slider'),
            label: 'Crop Bottom',
            value: selected.cropBottom,
            enabled: !locked,
            onChanged: (double v) => widget.controller.setLayerImageCrop(
              selected.id,
              bottom: v,
            ),
          ),
          const SizedBox(height: 12),
        ],

        // COMMON CONTROLS: OPACITY, FLIP, ROTATION, GEOMETRY
        Text(
          'Opacity: ${(selected.opacity * 100).round()}%',
          key: const Key('inspector-opacity-label'),
          style: TextStyle(
            color: p.primaryInk,
            fontSize: 13,
            fontWeight: FontWeight.w700,
          ),
        ),
        Slider(
          key: const Key('inspector-opacity-slider'),
          value: selected.opacity.clamp(0.0, 1.0),
          min: 0.0,
          max: 1.0,
          activeColor: p.studioIndigo,
          onChangeStart: locked
              ? null
              : (_) => widget.controller.beginTransformGesture(),
          onChangeEnd: locked
              ? null
              : (_) => widget.controller.endTransformGesture(),
          onChanged: locked
              ? null
              : (double value) =>
                  widget.controller.setLayerOpacity(selected.id, value),
        ),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            OutlinedButton.icon(
              key: const Key('inspector-flip-h'),
              onPressed: locked
                  ? null
                  : widget.controller.flipSelectedLayersHorizontal,
              icon: const Icon(Icons.flip, size: 17),
              label: Text(
                selected.flipHorizontal ? 'Flipped H' : 'Flip H',
              ),
            ),
            OutlinedButton.icon(
              key: const Key('inspector-flip-v'),
              onPressed: locked
                  ? null
                  : widget.controller.flipSelectedLayersVertical,
              icon: const RotatedBox(
                quarterTurns: 1,
                child: Icon(Icons.flip, size: 17),
              ),
              label: Text(
                selected.flipVertical ? 'Flipped V' : 'Flip V',
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Text(
          'Rotation: ${selected.rotation.round()}°',
          style: TextStyle(
            color: p.primaryInk,
            fontSize: 13,
            fontWeight: FontWeight.w700,
          ),
        ),
        Slider(
          key: const Key('inspector-rotation-slider'),
          value: selected.rotation.clamp(0.0, 360.0),
          min: 0,
          max: 360,
          activeColor: p.studioIndigo,
          onChangeStart: locked
              ? null
              : (_) => widget.controller.beginTransformGesture(),
          onChangeEnd: locked
              ? null
              : (_) => widget.controller.endTransformGesture(),
          onChanged: locked
              ? null
              : (double value) => widget.controller.setLayerGeometry(
                    selected.id,
                    rotation: value,
                  ),
        ),
        const SizedBox(height: 12),
        _buildExactGeometrySection(selected),
      ],
      ),
    );
  }

  Widget _buildCropSlider({
    required Key sliderKey,
    required String label,
    required double value,
    required bool enabled,
    required ValueChanged<double> onChanged,
  }) {
    final PeelPalette p = context.peel;
    final double clamped = value.clamp(0.0, 0.45);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          '$label: ${(clamped * 100).round()}%',
          style: TextStyle(
            color: p.secondaryInk,
            fontSize: 12,
            fontWeight: FontWeight.w600,
          ),
        ),
        Slider(
          key: sliderKey,
          value: clamped,
          min: 0.0,
          max: 0.45,
          activeColor: p.studioIndigo,
          onChangeStart: enabled
              ? (_) => widget.controller.beginTransformGesture()
              : null,
          onChangeEnd: enabled
              ? (_) => widget.controller.endTransformGesture()
              : null,
          onChanged: enabled ? onChanged : null,
        ),
      ],
    );
  }

  Widget _buildColorSwatches({
    required Color selectedColor,
    required ValueChanged<Color> onSelect,
    bool enabled = true,
    String? swatchKeyPrefix,
  }) {
    final PeelPalette p = context.peel;
    return Wrap(
      spacing: 4,
      runSpacing: 4,
      children: PeelColors.studioPalette.map((Color swatch) {
        final bool active = swatch.toARGB32() == selectedColor.toARGB32();
        final String hex = colorToHex(swatch);
        return Semantics(
          button: true,
          selected: active,
          enabled: enabled,
          label: 'Select color $hex',
          child: InkWell(
            key: swatchKeyPrefix != null ? Key('$swatchKeyPrefix-$hex') : null,
            onTap: enabled ? () => onSelect(swatch) : null,
            borderRadius: BorderRadius.circular(999),
            child: SizedBox(
              width: PeelTheme.minTouchTarget,
              height: PeelTheme.minTouchTarget,
              child: Center(
                child: Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: swatch,
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: active ? p.studioIndigo : p.borderStrong,
                      width: active ? 3 : 1.5,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      }).toList(),
    );
  }
}

class _RenameLayerDialog extends StatefulWidget {
  const _RenameLayerDialog({required this.initialName});

  final String initialName;

  @override
  State<_RenameLayerDialog> createState() => _RenameLayerDialogState();
}

class _RenameLayerDialogState extends State<_RenameLayerDialog> {
  late final TextEditingController _controller;

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: widget.initialName);
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      key: const Key('editor-rename-layer-dialog'),
      title: const Text('Rename Layer'),
      content: TextField(
        key: const Key('editor-rename-layer-field'),
        controller: _controller,
        autofocus: true,
        maxLength: 60,
        decoration: const InputDecoration(
          labelText: 'Layer name',
          hintText: 'e.g. Hero Headline',
        ),
        onSubmitted: (String value) {
          Navigator.of(context).pop(value.trim());
        },
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          key: const Key('editor-rename-layer-save'),
          onPressed: () => Navigator.of(context).pop(_controller.text.trim()),
          child: const Text('Save'),
        ),
      ],
    );
  }
}

class _GeometryNumericRow extends StatefulWidget {
  const _GeometryNumericRow({
    required this.label,
    required this.unit,
    required this.value,
    required this.step,
    required this.enabled,
    required this.fieldKey,
    required this.decKey,
    required this.incKey,
    required this.onCommit,
    this.minValue,
  });

  final String label;
  final String unit;
  final double value;
  final double step;
  final bool enabled;
  final Key fieldKey;
  final Key decKey;
  final Key incKey;
  final ValueChanged<double> onCommit;
  final double? minValue;

  @override
  State<_GeometryNumericRow> createState() => _GeometryNumericRowState();
}

class _GeometryNumericRowState extends State<_GeometryNumericRow> {
  late final TextEditingController _controller;
  final FocusNode _focusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: _format(widget.value));
    _focusNode.addListener(_onFocusChange);
  }

  @override
  void didUpdateWidget(covariant _GeometryNumericRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_focusNode.hasFocus) {
      final String formatted = _format(widget.value);
      if (_controller.text != formatted) {
        _controller.text = formatted;
      }
    }
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChange);
    _focusNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  String _format(double v) => v.round().toString();

  void _onFocusChange() {
    if (!_focusNode.hasFocus) {
      _submitText(_controller.text);
    }
  }

  void _submitText(String raw) {
    if (!widget.enabled) return;
    final double? parsed = double.tryParse(raw.trim());
    if (parsed == null) {
      _controller.text = _format(widget.value);
      return;
    }
    final double clamped =
        widget.minValue != null && parsed < widget.minValue!
            ? widget.minValue!
            : parsed;
    widget.onCommit(clamped);
  }

  @override
  Widget build(BuildContext context) {
    final PeelPalette p = context.peel;
    return Row(
      children: <Widget>[
        SizedBox(
          width: 34,
          child: Text(
            widget.label,
            style: TextStyle(
              color: p.secondaryInk,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        IconButton(
          key: widget.decKey,
          tooltip: 'Decrease ${widget.label}',
          onPressed: widget.enabled
              ? () {
                  double next = widget.value - widget.step;
                  if (widget.minValue != null && next < widget.minValue!) {
                    next = widget.minValue!;
                  }
                  widget.onCommit(next);
                }
              : null,
          icon: const Icon(Icons.remove, size: 17),
        ),
        Expanded(
          child: TextField(
            key: widget.fieldKey,
            controller: _controller,
            focusNode: _focusNode,
            enabled: widget.enabled,
            keyboardType: const TextInputType.numberWithOptions(
              signed: true,
              decimal: true,
            ),
            textAlign: TextAlign.center,
            decoration: InputDecoration(
              isDense: true,
              suffixText: widget.unit,
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 8,
                vertical: 10,
              ),
            ),
            onSubmitted: _submitText,
          ),
        ),
        IconButton(
          key: widget.incKey,
          tooltip: 'Increase ${widget.label}',
          onPressed: widget.enabled
              ? () => widget.onCommit(widget.value + widget.step)
              : null,
          icon: const Icon(Icons.add, size: 17),
        ),
      ],
    );
  }
}

class _HexColorInput extends StatefulWidget {
  const _HexColorInput({
    required this.fieldKey,
    required this.color,
    required this.label,
    required this.onColorSubmitted,
    this.enabled = true,
  });

  final Key fieldKey;
  final Color color;
  final String label;
  final ValueChanged<Color> onColorSubmitted;
  final bool enabled;

  @override
  State<_HexColorInput> createState() => _HexColorInputState();
}

class _HexColorInputState extends State<_HexColorInput> {
  late final TextEditingController _controller;
  final FocusNode _focusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    _controller = TextEditingController(text: colorToHex(widget.color));
    _focusNode.addListener(_onFocusChange);
  }

  @override
  void didUpdateWidget(covariant _HexColorInput oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!_focusNode.hasFocus) {
      final String hex = colorToHex(widget.color);
      if (_controller.text.toUpperCase() != hex) {
        _controller.text = hex;
      }
    }
  }

  @override
  void dispose() {
    _focusNode.removeListener(_onFocusChange);
    _focusNode.dispose();
    _controller.dispose();
    super.dispose();
  }

  void _onFocusChange() {
    if (!_focusNode.hasFocus) {
      _applyHex(_controller.text);
    }
  }

  void _applyHex(String raw) {
    if (!widget.enabled) return;
    final String cleaned = raw.trim().replaceFirst('#', '');
    if (cleaned.length == 6 && int.tryParse(cleaned, radix: 16) != null) {
      widget.onColorSubmitted(hexToColor('#$cleaned', fallback: widget.color));
    } else {
      _controller.text = colorToHex(widget.color);
    }
  }

  @override
  Widget build(BuildContext context) {
    final PeelPalette p = context.peel;
    return TextField(
      key: widget.fieldKey,
      controller: _controller,
      focusNode: _focusNode,
      enabled: widget.enabled,
      maxLength: 7,
      decoration: InputDecoration(
        isDense: true,
        counterText: '',
        labelText: widget.label,
        hintText: '#111827',
        prefixIcon: Padding(
          padding: const EdgeInsets.all(10),
          child: Container(
            width: 18,
            height: 18,
            decoration: BoxDecoration(
              color: widget.color,
              shape: BoxShape.circle,
              border: Border.all(color: p.borderStrong),
            ),
          ),
        ),
      ),
      onSubmitted: _applyHex,
    );
  }
}

class _SingleLayerAiRepromptSheet extends StatefulWidget {
  const _SingleLayerAiRepromptSheet({
    required this.controller,
    required this.generateService,
    required this.projectId,
    required this.initialLayerId,
    required this.sessionPromptsByJobId,
    required this.onApplied,
    this.initialJobId,
  });

  final StudioController controller;
  final GenerateService? generateService;
  final String projectId;
  final String? initialLayerId;
  final String? initialJobId;
  final Map<String, String> sessionPromptsByJobId;
  final ValueChanged<String> onApplied;

  @override
  State<_SingleLayerAiRepromptSheet> createState() =>
      _SingleLayerAiRepromptSheetState();
}

class _SingleLayerAiRepromptSheetState
    extends State<_SingleLayerAiRepromptSheet> {
  final TextEditingController _promptController = TextEditingController();

  String? _trackedJobId;
  bool _isSubmitting = false;
  bool _isCheckingStatus = false;
  bool _isLoadingPreview = false;
  bool _showPostDiscardState = false;
  String? _submitError;
  String? _previewError;
  String? _previewJobId;
  String? _editedPngBase64;
  Uint8List? _editedPngBytes;

  @override
  void initState() {
    super.initState();
    _trackedJobId = widget.initialJobId;
    _promptController.addListener(_onPromptChanged);
  }

  @override
  void dispose() {
    _promptController.removeListener(_onPromptChanged);
    _promptController.dispose();
    super.dispose();
  }

  void _onPromptChanged() {
    if (!mounted) return;
    setState(() {});
  }

  CanvasLayer? _resolveTargetLayer() {
    final String? targetId =
        widget.initialLayerId ?? widget.controller.selectedLayerId;
    if (targetId == null) return null;
    for (final StudioProject p in widget.controller.projects) {
      if (p.id != widget.projectId) continue;
      for (final CanvasLayer layer in p.layers) {
        if (layer.id == targetId) return layer;
      }
    }
    return null;
  }

  GenerateJobSummary? _resolveJob(CanvasLayer? layer) {
    if (_showPostDiscardState) return null;
    if (_trackedJobId != null) {
      final GenerateJobSummary? tracked =
          widget.controller.jobById(_trackedJobId!);
      if (tracked != null &&
          !widget.controller.isLayerEditJobApplied(tracked.jobId) &&
          !widget.controller.dismissedJobIds.contains(tracked.jobId)) {
        return tracked;
      }
    }
    if (layer == null) return null;
    return widget.controller.activeOrReadyLayerEditJobForLayer(
      projectId: widget.projectId,
      layerId: layer.id,
    );
  }

  Future<void> _ensurePreviewLoaded(GenerateJobSummary job) async {
    final GenerateService? service = widget.generateService;
    if (!mounted || _isLoadingPreview) return;
    if (_previewJobId == job.jobId && _editedPngBytes != null) return;
    setState(() {
      _isLoadingPreview = true;
      _previewError = null;
      _previewJobId = job.jobId;
    });

    String? base64Png;
    final GenerateResponse? cached =
        widget.controller.cachedJobResults[job.jobId];
    if (cached != null) {
      for (final CanvasLayer l in cached.layers) {
        if (l.type == LayerType.image &&
            l.imagePngBase64 != null &&
            l.imagePngBase64!.trim().isNotEmpty) {
          base64Png = l.imagePngBase64;
          break;
        }
      }
      base64Png ??= cached.previewPngBase64;
    } else if (service != null) {
      base64Png = await widget.controller.fetchLayerEditResultPngBase64(
        service,
        job.jobId,
      );
    }

    if (!mounted) return;
    final Uint8List? bytes = GenerateService.tryDecodeBase64Png(base64Png);
    if (base64Png != null &&
        bytes != null &&
        GenerateService.detectImageMimeType(bytes) == 'image/png') {
      setState(() {
        _isLoadingPreview = false;
        _editedPngBase64 = base64Png;
        _editedPngBytes = bytes;
        _previewError = null;
      });
    } else {
      setState(() {
        _isLoadingPreview = false;
        _previewError = widget.controller.jobsError ??
            'We couldn\u2019t load the edited layer preview yet. Tap Retry to try again.';
      });
    }
  }

  bool _isTruncatedPromptPreview(String preview) {
    final String trimmed = preview.trim();
    return trimmed.endsWith('...') || trimmed.endsWith('\u2026');
  }

  /// Resolves the full untruncated prompt for [job].
  ///
  /// Uses the strictly in-memory active-session prompt map when present.
  /// Never returns a truncated backend `promptPreview` ending in `'...'` or
  /// `'\u2026'` so a paid regeneration never submits an incomplete prompt.
  String? _resolveFullPromptForJob(GenerateJobSummary job) {
    final String? cached = widget.sessionPromptsByJobId[job.jobId]?.trim();
    if (cached != null && cached.isNotEmpty) {
      return cached;
    }
    final String preview = job.promptPreview.trim();
    if (preview.isEmpty || _isTruncatedPromptPreview(preview)) {
      return null;
    }
    return preview;
  }

  Future<void> _handleSubmit(CanvasLayer layer) async {
    final GenerateService? service = widget.generateService;
    final String prompt = _promptController.text.trim();
    if (service == null || _isSubmitting || prompt.isEmpty) return;
    if (!widget.controller.canAiRePromptSelectedLayer ||
        widget.controller.quotaUiState != QuotaUiState.ready ||
        widget.controller.dailyAiRemaining <= 0 ||
        widget.controller.monthlyAiRemaining <= 0) {
      return;
    }

    setState(() {
      _isSubmitting = true;
      _submitError = null;
      _showPostDiscardState = false;
    });

    final GenerateJobResult result = await widget.controller.submitLayerEditJob(
      service,
      projectId: widget.projectId,
      layerId: layer.id,
      prompt: prompt,
      idempotencyKey: GenerateService.generateIdempotencyKey(),
    );

    if (!mounted) return;
    if (result.isSuccess && result.job != null) {
      widget.sessionPromptsByJobId[result.job!.jobId] = prompt;
      setState(() {
        _isSubmitting = false;
        _submitError = null;
        _trackedJobId = result.job!.jobId;
        _previewJobId = null;
        _editedPngBase64 = null;
        _editedPngBytes = null;
        _previewError = null;
      });
    } else {
      setState(() {
        _isSubmitting = false;
        _submitError = result.message;
      });
    }
  }

  Future<void> _handleRegenerate(
    CanvasLayer layer,
    GenerateJobSummary job,
  ) async {
    final GenerateService? service = widget.generateService;
    if (service == null || !service.isConfigured || _isSubmitting) return;
    if (!widget.controller.canAiRePromptSelectedLayer) return;
    if (widget.controller.quotaUiState != QuotaUiState.ready ||
        widget.controller.dailyAiRemaining <= 0 ||
        widget.controller.monthlyAiRemaining <= 0) {
      return;
    }

    final String? prompt = _resolveFullPromptForJob(job);
    if (prompt == null || prompt.isEmpty) return;

    setState(() {
      _isSubmitting = true;
      _submitError = null;
      _previewError = null;
      _showPostDiscardState = false;
    });

    final GenerateJobResult result = await widget.controller.submitLayerEditJob(
      service,
      projectId: widget.projectId,
      layerId: layer.id,
      prompt: prompt,
      idempotencyKey: GenerateService.generateIdempotencyKey(),
    );

    if (!mounted) return;
    if (result.isSuccess && result.job != null) {
      widget.sessionPromptsByJobId[result.job!.jobId] = prompt;
      if (result.job!.jobId != job.jobId) {
        widget.controller.dismissBackgroundJob(job.jobId);
      }
      setState(() {
        _isSubmitting = false;
        _submitError = null;
        _trackedJobId = result.job!.jobId;
        _previewJobId = null;
        _editedPngBase64 = null;
        _editedPngBytes = null;
        _previewError = null;
      });
    } else {
      setState(() {
        _isSubmitting = false;
        _previewError = result.message;
      });
    }
  }

  Future<void> _handleCheckStatus(String jobId) async {
    final GenerateService? service = widget.generateService;
    if (service == null || _isCheckingStatus) return;
    setState(() => _isCheckingStatus = true);
    await widget.controller.pollBackgroundJob(service, jobId, manual: true);
    if (!mounted) return;
    setState(() => _isCheckingStatus = false);
  }

  void _handleApply(CanvasLayer layer, GenerateJobSummary job) {
    final String? editedBase64 = _editedPngBase64;
    if (editedBase64 == null) return;
    final bool applied = widget.controller.applyLayerEditToProject(
      projectId: widget.projectId,
      layerId: layer.id,
      editedPngBase64: editedBase64,
      jobId: job.jobId,
    );
    if (!mounted) return;
    if (applied) {
      Navigator.of(context).pop();
      widget.onApplied(layer.name);
    } else {
      setState(() {
        _previewError = layer.locked
            ? 'This layer is locked. Unlock it in the Layers list to apply this edit.'
            : 'Unable to apply this edit to the selected layer.';
      });
    }
  }

  void _handleDiscard(GenerateJobSummary job) {
    widget.controller.dismissBackgroundJob(job.jobId);
    if (!mounted) return;
    setState(() {
      _showPostDiscardState = true;
      _trackedJobId = null;
      _previewJobId = null;
      _editedPngBase64 = null;
      _editedPngBytes = null;
      _previewError = null;
    });
  }

  void _handleStartNewPrompt({GenerateJobSummary? dismissJob}) {
    if (dismissJob != null) {
      widget.controller.dismissBackgroundJob(dismissJob.jobId);
    }
    _promptController.clear();
    setState(() {
      _showPostDiscardState = false;
      _trackedJobId = null;
      _previewJobId = null;
      _editedPngBase64 = null;
      _editedPngBytes = null;
      _submitError = null;
      _previewError = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.controller,
      builder: (BuildContext context, _) {
        final bool isMultiSelected = widget.controller.hasMultiSelection;
        final CanvasLayer? selected = _resolveTargetLayer();
        final GenerateJobSummary? job = _resolveJob(selected);

        if (job != null &&
            job.status == GenerateJobStatus.succeeded &&
            _previewJobId != job.jobId &&
            !_isLoadingPreview) {
          Future<void>.microtask(() => _ensurePreviewLoaded(job));
        }

        final PeelPalette p = context.peel;
        return SingleChildScrollView(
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
                    color: p.borderStrong,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: <Widget>[
                  Icon(
                    Icons.auto_awesome_outlined,
                    color: p.primaryInk,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      selected != null && !isMultiSelected
                          ? 'AI Re-Prompt: ${selected.name}'
                          : 'AI Re-Prompt Layer',
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: p.primaryInk,
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: 'Close AI Re-Prompt sheet',
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              if (isMultiSelected) ...<Widget>[
                _buildInfoCard(
                  key: const Key('editor-layer-reprompt-multi-selection'),
                  icon: Icons.workspaces_outline,
                  message:
                      'Select a single unlocked PNG image layer to use AI Re-Prompt. Multi-layer selections and groups cannot be re-prompted together.',
                ),
                const SizedBox(height: 14),
                const FilledButton(
                  key: Key('editor-layer-reprompt-submit'),
                  onPressed: null,
                  child: Text('Select Single PNG Layer'),
                ),
              ] else if (selected == null)
                _buildInfoCard(
                  key: const Key('editor-layer-reprompt-no-selection'),
                  icon: Icons.layers_outlined,
                  message:
                      'Select an unlocked PNG image layer on the canvas or in the Layers list to use AI Re-Prompt.',
                )
              else if (selected.locked) ...<Widget>[
                _buildInfoCard(
                  key: const Key('editor-layer-reprompt-locked-banner'),
                  icon: Icons.lock_outline,
                  message:
                      'This layer is locked. Unlock it in the Layers list to edit or use AI Re-Prompt.',
                  isWarning: true,
                ),
                const SizedBox(height: 14),
                const FilledButton(
                  key: Key('editor-layer-reprompt-submit'),
                  onPressed: null,
                  child: Text('Unlock Layer to Re-Prompt'),
                ),
              ] else if (selected.type == LayerType.text)
                _buildInfoCard(
                  key: const Key('editor-layer-reprompt-text-guidance'),
                  icon: Icons.text_fields,
                  message:
                      'Edit text copy, font size, alignment, and color directly in the inspector. AI Re-Prompt is for PNG image layers.',
                )
              else if (selected.type == LayerType.shape)
                _buildInfoCard(
                  key: const Key('editor-layer-reprompt-shape-guidance'),
                  icon: Icons.interests_outlined,
                  message:
                      'Adjust fill, stroke, size, and rotation directly in the inspector. AI Re-Prompt is for PNG image layers.',
                )
              else
                _buildImageLayerBody(selected, job),
            ],
          ),
        );
      },
    );
  }

  Widget _buildImageLayerBody(CanvasLayer layer, GenerateJobSummary? job) {
    final Uint8List? originalBytes = layer.imageBytes ??
        GenerateService.tryDecodeBase64Png(layer.imagePngBase64);
    if (originalBytes == null ||
        GenerateService.detectImageMimeType(originalBytes) != 'image/png') {
      return _buildInfoCard(
        key: const Key('editor-layer-reprompt-invalid-png'),
        icon: Icons.broken_image_outlined,
        message:
            'This image layer does not contain valid PNG data for AI Re-Prompt.',
        isWarning: true,
      );
    }

    if (_showPostDiscardState) {
      return _buildPostDiscardState();
    }

    if (job != null && job.status == GenerateJobStatus.succeeded) {
      return _buildPreviewAndApplyState(layer, originalBytes, job);
    }

    if (job != null && job.status.isActive) {
      return _buildInProgressState(job);
    }

    return _buildComposeState(layer, failedJob: job);
  }

  Widget _buildPostDiscardState() {
    return Semantics(
      liveRegion: true,
      child: Column(
        key: const Key('editor-layer-reprompt-discarded-state'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          _buildInfoCard(
            icon: Icons.check_circle_outline,
            message:
                'Preview discarded — your original layer was not changed. Local effects, applying, discarding, and undoing use 0 credits (free).',
          ),
          const SizedBox(height: 14),
          FilledButton.icon(
            key: const Key('editor-layer-reprompt-edit-again'),
            onPressed: () => _handleStartNewPrompt(),
            icon: const Icon(Icons.auto_awesome_outlined, size: 18),
            label: const Text('Edit Again with New Prompt (1 generation)'),
          ),
          const SizedBox(height: 8),
          OutlinedButton(
            key: const Key('editor-layer-reprompt-done-after-discard'),
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }

  Widget _buildInProgressState(GenerateJobSummary job) {
    final PeelPalette p = context.peel;
    final String? pausedNotice = widget.controller.jobsError;
    return Semantics(
      liveRegion: true,
      child: Column(
        key: const Key('editor-layer-reprompt-progress'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: p.studioIndigoSoft,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: p.studioIndigo),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Text(
                  job.status == GenerateJobStatus.queued
                      ? 'Queued for AI edit\u2026'
                      : 'Editing layer with AI\u2026',
                  style: TextStyle(
                    color: p.primaryInk,
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 8),
                const LinearProgressIndicator(),
                const SizedBox(height: 10),
                Text(
                  'Working in the background \u2014 you can close this sheet, switch apps, or return to Projects. Completed edits stay available for 24 hours.',
                  style: TextStyle(
                    color: p.primaryInk,
                    fontSize: 13,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  'Live allowance: ${widget.controller.dailyAiRemaining}/${widget.controller.dailyAiLimit} today \u2022 ${widget.controller.monthlyAiRemaining} shared left \u2022 Refreshing status uses 0 credits (free).',
                  key: const Key('editor-layer-reprompt-live-quota'),
                  style: TextStyle(
                    color: p.primaryInk,
                    fontSize: 12,
                    fontWeight: FontWeight.w700,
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
              ],
            ),
          ),
          const SizedBox(height: 14),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: <Widget>[
              FilledButton(
                key: const Key('editor-layer-reprompt-keep-working'),
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('Keep Working in Editor'),
              ),
              OutlinedButton.icon(
                key: const Key('editor-layer-reprompt-check-status'),
                onPressed: _isCheckingStatus
                    ? null
                    : () => _handleCheckStatus(job.jobId),
                icon: const Icon(Icons.refresh, size: 18),
                label: Text(_isCheckingStatus ? 'Checking\u2026' : 'Check status'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildPreviewAndApplyState(
    CanvasLayer layer,
    Uint8List originalBytes,
    GenerateJobSummary job,
  ) {
    final PeelPalette p = context.peel;
    final Uint8List? editedBytes = _editedPngBytes;
    final String? fullPromptForRegen = _resolveFullPromptForJob(job);
    final bool isTruncatedWithoutFullPrompt = fullPromptForRegen == null &&
        _isTruncatedPromptPreview(job.promptPreview);
    final bool canRegenerate = widget.generateService != null &&
        widget.generateService!.isConfigured &&
        !_isSubmitting &&
        widget.controller.canAiRePromptSelectedLayer &&
        widget.controller.quotaUiState == QuotaUiState.ready &&
        widget.controller.dailyAiRemaining > 0 &&
        widget.controller.monthlyAiRemaining > 0 &&
        fullPromptForRegen != null;

    return Semantics(
      liveRegion: true,
      child: Column(
        key: const Key('editor-layer-reprompt-preview'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            'Review Before & After',
            style: TextStyle(
              color: p.primaryInk,
              fontSize: 14,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'Prompt: ${job.promptPreview}',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: p.secondaryInk,
              fontSize: 12,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            'Local effects, apply, discard, undo, and status refresh use 0 credits (free). Regenerating uses 1 credit (1 daily + 1 shared pool). Remaining: ${widget.controller.dailyAiRemaining}/${widget.controller.dailyAiLimit} today \u2022 ${widget.controller.monthlyAiRemaining} shared left.',
            key: const Key('editor-layer-reprompt-preview-credit-note'),
            style: TextStyle(
              color: p.secondaryInk,
              fontSize: 12,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 12),
          if (_isLoadingPreview)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 24),
              child: Center(child: CircularProgressIndicator()),
            )
          else if (editedBytes != null)
            Row(
              children: <Widget>[
                Expanded(
                  child: _buildPreviewTile(
                    label: 'Before',
                    bytes: originalBytes,
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: _buildPreviewTile(
                    label: 'After',
                    bytes: editedBytes,
                    highlighted: true,
                  ),
                ),
              ],
            )
          else
            _buildInfoCard(
              key: const Key('editor-layer-reprompt-preview-error'),
              icon: Icons.error_outline,
              message: _previewError ??
                  'We couldn\u2019t load the edited layer preview yet.',
              isWarning: true,
              actionLabel: 'Retry',
              onAction: () => _ensurePreviewLoaded(job),
            ),
          if (_previewError != null && editedBytes != null) ...<Widget>[
            const SizedBox(height: 10),
            Text(
              _previewError!,
              style: TextStyle(
                color: p.destructive,
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
          const SizedBox(height: 16),
          Row(
            children: <Widget>[
              Expanded(
                child: OutlinedButton(
                  key: const Key('editor-layer-reprompt-discard'),
                  onPressed: () => _handleDiscard(job),
                  child: const Text('Discard'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  key: const Key('editor-layer-reprompt-apply'),
                  onPressed: editedBytes != null && !layer.locked
                      ? () => _handleApply(layer, job)
                      : null,
                  child: const Text('Apply to Layer'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            key: const Key('layer-reprompt-regenerate-button'),
            onPressed:
                canRegenerate ? () => _handleRegenerate(layer, job) : null,
            icon: const Icon(Icons.refresh, size: 18),
            label: Text(
              _isSubmitting ? 'Regenerating\u2026' : 'Regenerate (1 credit)',
            ),
          ),
          if (isTruncatedWithoutFullPrompt) ...<Widget>[
            const SizedBox(height: 6),
            Text(
              'This restored job only has a truncated prompt preview. Tap "Edit Again with New Prompt" to re-enter your full prompt before regenerating.',
              key: const Key('layer-reprompt-truncated-prompt-notice'),
              style: TextStyle(
                color: p.secondaryInk,
                fontSize: 12,
                height: 1.35,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
          const SizedBox(height: 8),
          OutlinedButton.icon(
            key: const Key('editor-layer-reprompt-edit-again'),
            onPressed: () => _handleStartNewPrompt(dismissJob: job),
            icon: const Icon(Icons.edit_note_outlined, size: 18),
            label: const Text('Edit Again with New Prompt (1 generation)'),
          ),
        ],
      ),
    );
  }

  Widget _buildPreviewTile({
    required String label,
    required Uint8List bytes,
    bool highlighted = false,
  }) {
    final PeelPalette p = context.peel;
    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: p.studioBackdrop,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: highlighted ? p.studioIndigo : p.border,
          width: highlighted ? 2 : 1,
        ),
      ),
      child: Column(
        children: <Widget>[
          Text(
            label,
            style: TextStyle(
              color: highlighted ? p.studioIndigo : p.secondaryInk,
              fontSize: 12,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 128,
            child: Center(
              child: Image.memory(
                bytes,
                fit: BoxFit.contain,
                gaplessPlayback: true,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildComposeState(
    CanvasLayer layer, {
    GenerateJobSummary? failedJob,
  }) {
    final PeelPalette p = context.peel;
    final QuotaUiState quotaState = widget.controller.quotaUiState;
    final GenerateService? service = widget.generateService;
    final bool serviceConfigured = service != null && service.isConfigured;
    final bool isQuotaReady =
        serviceConfigured && quotaState == QuotaUiState.ready;
    final bool canSubmit = isQuotaReady &&
        !_isSubmitting &&
        widget.controller.canAiRePromptSelectedLayer &&
        _promptController.text.trim().isNotEmpty;

    final String? errorText = _submitError ??
        (failedJob != null && failedJob.status == GenerateJobStatus.failed
            ? (failedJob.errorMessage ??
                'The previous layer edit did not finish. Try adjusting your prompt.')
            : null);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Container(
          key: const Key('editor-layer-reprompt-cost-banner'),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: p.goldSoft,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: p.peelGold),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                'Uses 1 generation — shared with your daily (${widget.controller.dailyAiRemaining}/${widget.controller.dailyAiLimit} left) and shared beta (${widget.controller.monthlyAiRemaining} left) AI generation allowance.',
                style: TextStyle(
                  color: p.primaryInk,
                  fontSize: 13,
                  fontWeight: FontWeight.w800,
                  height: 1.35,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Cost: 1 credit (1 daily credit + 1 shared pool credit). Local effects, apply, discard, undo, and status refreshes use 0 credits (free).',
                key: const Key('editor-layer-reprompt-credit-cost'),
                style: TextStyle(
                  color: p.primaryInk,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  height: 1.35,
                ),
              ),
              if (serviceConfigured &&
                  (quotaState == QuotaUiState.ready ||
                      quotaState == QuotaUiState.exhausted ||
                      quotaState == QuotaUiState.disabled)) ...<Widget>[
                const SizedBox(height: 6),
                Text(
                  '${widget.controller.dailyAiRemaining}/${widget.controller.dailyAiLimit} today \u2022 ${widget.controller.monthlyAiRemaining} shared left \u2022 Apply, discard, and undo are 0 credits (free).',
                  key: const Key('editor-layer-reprompt-quota-counter'),
                  style: TextStyle(
                    color: p.primaryInk,
                    fontSize: 12,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (!isQuotaReady) ...<Widget>[
          const SizedBox(height: 10),
          _buildBlockedQuotaBanner(quotaState, serviceConfigured),
        ],
        if (errorText != null) ...<Widget>[
          const SizedBox(height: 10),
          Semantics(
            liveRegion: true,
            child: Container(
              key: const Key('editor-layer-reprompt-error'),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: p.destructiveSoft,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: p.destructiveAccent),
              ),
              child: Text(
                errorText,
                style: TextStyle(
                  color: p.destructive,
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        ],
        const SizedBox(height: 12),
        TextField(
          key: const Key('editor-layer-reprompt-field'),
          controller: _promptController,
          enabled: isQuotaReady && !_isSubmitting,
          maxLines: 3,
          maxLength: GenerateService.maxPromptLength,
          decoration: const InputDecoration(
            labelText: 'Describe how to edit this layer',
            hintText: 'e.g. Recolor to matte midnight blue with soft shadows',
          ),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          key: const Key('editor-layer-reprompt-submit'),
          onPressed: canSubmit ? () => _handleSubmit(layer) : null,
          icon: const Icon(Icons.auto_awesome_outlined, size: 18),
          label: Text(
            _isSubmitting
                ? 'Starting Layer Edit\u2026'
                : 'Re-Prompt Layer (1 credit)',
          ),
        ),
      ],
    );
  }

  Widget _buildBlockedQuotaBanner(
    QuotaUiState state,
    bool serviceConfigured,
  ) {
    final GenerateService? service = widget.generateService;
    final bool canRefresh = serviceConfigured &&
        service != null &&
        widget.controller.isGoogleBetaSession &&
        !widget.controller.isLoadingQuota;

    final String message;
    if (state == QuotaUiState.standardEditor) {
      message =
          'Cloud AI Re-Prompt isn\u2019t enabled for this beta account yet. All layered vector, text, effects, and SVG/PNG export tools are ready to use.';
    } else if (!serviceConfigured) {
      message =
          'Cloud AI is not connected in this preview build. Local layer editing and exports remain available.';
    } else {
      switch (state) {
        case QuotaUiState.offline:
          message =
              'Cloud AI is currently unavailable. Layer editing and SVG/PNG export remain available for your signed-in workspace.';
        case QuotaUiState.reviewer:
          message =
              'AI Re-Prompt is unavailable in Reviewer Demo mode. Local editing and exports remain available.';
        case QuotaUiState.standardEditor:
          message =
              'Cloud AI Re-Prompt isn\u2019t enabled for this beta account yet. All layered vector, text, effects, and SVG/PNG export tools are ready to use.';
        case QuotaUiState.loading:
          message = 'Checking your live AI quota\u2026';
        case QuotaUiState.error:
          message = widget.controller.quotaStatusError ??
              'We couldn\u2019t check AI quota right now. Tap Retry to refresh.';
        case QuotaUiState.exhausted:
          final String? formattedReset = GenerateService.formatResetTimeUtc(
            widget.controller.quotaResetAt,
          );
          message = formattedReset != null
              ? 'Your AI generation limit has been reached. Resets at $formattedReset.'
              : 'Your AI generation limit has been reached. Local editing stays available.';
        case QuotaUiState.disabled:
          message = widget.controller.quotaFailClosedReason ??
              'AI generation is currently unavailable. Tap Refresh to check again.';
        case QuotaUiState.ready:
          message = '';
      }
    }

    final PeelPalette p = context.peel;
    return Semantics(
      liveRegion: true,
      child: Container(
        key: const Key('editor-layer-reprompt-blocked-banner'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: p.studioBackdrop,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: p.borderStrong),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              message,
              style: TextStyle(
                color: p.primaryInk,
                fontSize: 13,
                height: 1.4,
                fontWeight: FontWeight.w600,
              ),
            ),
            if (canRefresh) ...<Widget>[
              const SizedBox(height: 8),
              OutlinedButton.icon(
                key: const Key('editor-layer-reprompt-refresh-quota'),
                onPressed: () => widget.controller.syncQuotaStatus(service),
                icon: const Icon(Icons.refresh, size: 18),
                label: Text(state == QuotaUiState.error ? 'Retry' : 'Refresh'),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildInfoCard({
    Key? key,
    required IconData icon,
    required String message,
    bool isWarning = false,
    String? actionLabel,
    VoidCallback? onAction,
  }) {
    final PeelPalette p = context.peel;
    return Semantics(
      liveRegion: isWarning,
      child: Container(
        key: key,
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: isWarning ? p.destructiveSoft : p.studioBackdrop,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: isWarning ? p.destructiveAccent : p.border,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(
                  icon,
                  size: 20,
                  color: isWarning ? p.destructive : p.studioIndigo,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    message,
                    style: TextStyle(
                      color: isWarning ? p.destructive : p.primaryInk,
                      fontSize: 13,
                      height: 1.4,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            if (actionLabel != null && onAction != null) ...<Widget>[
              const SizedBox(height: 10),
              OutlinedButton(
                onPressed: onAction,
                child: Text(actionLabel),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
