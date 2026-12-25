import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../models/layer_model.dart';
import '../services/raster_layer_splitter.dart';
import '../state/studio_controller.dart';
import '../theme/peel_theme.dart';

enum _SplitMode {
  auto,
  manual,
}

enum _ManualCutoutTool {
  rect,
  lasso,
}

/// Local, 0-credit modal sheet for splitting a selected PNG image layer via
/// automatic disconnected-object separation or manual rectangle/polygon cutout.
class LayerSplitSheet extends StatefulWidget {
  const LayerSplitSheet({
    super.key,
    required this.controller,
  });

  final StudioController controller;

  @override
  State<LayerSplitSheet> createState() => _LayerSplitSheetState();
}

class _LayerSplitSheetState extends State<LayerSplitSheet> {
  _SplitMode _mode = _SplitMode.auto;
  _ManualCutoutTool _tool = _ManualCutoutTool.rect;

  bool _isRunning = false;
  int? _activePointerId;
  Offset? _pointerDownLocalPosition;
  bool _isFreehandDragging = false;
  String? _feedbackMessage;
  bool _feedbackSuggestsManual = false;
  bool _feedbackIsError = false;

  // Manual rectangle state in normalized [0..1] source-image coordinates.
  Offset? _rectStart;
  Offset? _rectCurrent;

  // Manual polygon / freehand lasso state in normalized [0..1] coordinates.
  final List<Offset> _lassoPoints = <Offset>[];
  bool _lastLassoInputWasDrag = false;

  // Cached decoded PNG bytes for smooth 60fps interactive preview painting.
  String? _cachedLayerId;
  String? _cachedBase64;
  Uint8List? _cachedPngBytes;

  static const double _minNormalizedRectDimension = 0.02;

  Rect? get _normalizedRect {
    final Offset? start = _rectStart;
    final Offset? current = _rectCurrent;
    if (start == null || current == null) return null;
    final double left = math.min(start.dx, current.dx).clamp(0.0, 1.0);
    final double top = math.min(start.dy, current.dy).clamp(0.0, 1.0);
    final double right = math.max(start.dx, current.dx).clamp(0.0, 1.0);
    final double bottom = math.max(start.dy, current.dy).clamp(0.0, 1.0);
    final double width = right - left;
    final double height = bottom - top;
    if (width < _minNormalizedRectDimension ||
        height < _minNormalizedRectDimension) {
      return null;
    }
    return Rect.fromLTRB(left, top, right, bottom);
  }

  bool get _hasAnyManualSelection =>
      _rectStart != null || _rectCurrent != null || _lassoPoints.isNotEmpty;

  bool get _hasValidManualSelection {
    switch (_tool) {
      case _ManualCutoutTool.rect:
        return _normalizedRect != null;
      case _ManualCutoutTool.lasso:
        return _lassoPoints.length >= 3;
    }
  }

  Uint8List? _resolveLayerPngBytes(CanvasLayer? layer) {
    if (layer == null) return null;
    if (layer.imageBytes != null && layer.imageBytes!.isNotEmpty) {
      return layer.imageBytes;
    }
    final String? b64 = layer.imagePngBase64?.trim();
    if (b64 == null || b64.isEmpty) return null;
    if (_cachedLayerId == layer.id &&
        _cachedBase64 == b64 &&
        _cachedPngBytes != null) {
      return _cachedPngBytes;
    }
    try {
      final Uint8List decoded = base64Decode(b64);
      if (decoded.isNotEmpty) {
        _cachedLayerId = layer.id;
        _cachedBase64 = b64;
        _cachedPngBytes = decoded;
        return decoded;
      }
    } catch (_) {
      return null;
    }
    return null;
  }

  Offset _normalizePoint(Offset localPosition, Size canvasSize) {
    if (canvasSize.width <= 0 || canvasSize.height <= 0) {
      return Offset.zero;
    }
    return Offset(
      (localPosition.dx / canvasSize.width).clamp(0.0, 1.0),
      (localPosition.dy / canvasSize.height).clamp(0.0, 1.0),
    );
  }

  void _clearManualSelection() {
    setState(() {
      _activePointerId = null;
      _pointerDownLocalPosition = null;
      _isFreehandDragging = false;
      _rectStart = null;
      _rectCurrent = null;
      _lassoPoints.clear();
      _lastLassoInputWasDrag = false;
      _feedbackMessage = null;
      _feedbackSuggestsManual = false;
      _feedbackIsError = false;
    });
  }

  void _undoLassoPoint() {
    if (_lassoPoints.isEmpty || _isRunning) return;
    setState(() {
      _lassoPoints.removeLast();
      _feedbackMessage = null;
    });
  }

  void _switchMode(_SplitMode nextMode) {
    if (_isRunning || _mode == nextMode) return;
    setState(() {
      _mode = nextMode;
      _feedbackMessage = null;
      _feedbackSuggestsManual = false;
      _feedbackIsError = false;
    });
  }

  void _switchManualTool(_ManualCutoutTool nextTool) {
    if (_isRunning || _tool == nextTool) return;
    setState(() {
      _tool = nextTool;
      _feedbackMessage = null;
      _feedbackSuggestsManual = false;
      _feedbackIsError = false;
    });
  }

  Future<void> _runAutoSeparate() async {
    if (_isRunning || !widget.controller.canSplitSelectedLayer) return;
    setState(() {
      _isRunning = true;
      _feedbackMessage = null;
      _feedbackSuggestsManual = false;
      _feedbackIsError = false;
    });

    try {
      final RasterSplitResult result =
          await widget.controller.splitSelectedImageLayerAuto();
      if (!mounted) return;
      if (result.didSplit) {
        final String successMessage = result.message.trim().isNotEmpty
            ? result.message.trim()
            : 'Split into ${result.parts.length} editable layers (0 credits).';
        Navigator.of(context).pop(successMessage);
        return;
      }

      final String feedback = _formatAutoFailureMessage(result);
      setState(() {
        _isRunning = false;
        _feedbackMessage = feedback;
        _feedbackSuggestsManual =
            result.outcome == SplitOutcome.singleSolidSubject ||
                result.outcome == SplitOutcome.tooManyComponents;
        _feedbackIsError = result.outcome == SplitOutcome.invalidImage ||
            result.outcome == SplitOutcome.oversizedImage;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _isRunning = false;
        _feedbackMessage =
            'Could not auto-separate this layer. Try Manual Cutout instead.';
        _feedbackSuggestsManual = true;
        _feedbackIsError = true;
      });
    }
  }

  String _formatAutoFailureMessage(RasterSplitResult result) {
    final String base = result.message.trim();
    switch (result.outcome) {
      case SplitOutcome.singleSolidSubject:
        return base.isNotEmpty
            ? '$base Switch to Manual Cutout to lift a specific region into its own layer.'
            : 'This layer appears to be a single connected subject. Switch to Manual Cutout to lift any region into its own layer.';
      case SplitOutcome.tooManyComponents:
        return base.isNotEmpty
            ? '$base Switch to Manual Cutout to select just the object you want.'
            : 'Too many small fragments were detected. Switch to Manual Cutout to trace the exact object you want.';
      case SplitOutcome.oversizedImage:
        return base.isNotEmpty
            ? '$base Try a smaller image or use Manual Cutout on a cropped layer.'
            : 'This image exceeds the local 2048 × 2048 px split limit.';
      case SplitOutcome.invalidImage:
        return base.isNotEmpty
            ? base
            : 'This layer does not contain valid PNG pixel data to split.';
      case SplitOutcome.emptySelection:
        return base.isNotEmpty
            ? base
            : 'No visible pixels were found to separate.';
      case SplitOutcome.split:
        return base;
    }
  }

  Future<void> _applyManualCutout() async {
    if (_isRunning ||
        !widget.controller.canSplitSelectedLayer ||
        !_hasValidManualSelection) {
      return;
    }
    setState(() {
      _isRunning = true;
      _feedbackMessage = null;
      _feedbackSuggestsManual = false;
      _feedbackIsError = false;
    });

    try {
      final ManualCutoutResult result;
      if (_tool == _ManualCutoutTool.rect) {
        final Rect? rect = _normalizedRect;
        if (rect == null) {
          setState(() => _isRunning = false);
          return;
        }
        result = await widget.controller.cutoutSelectedImageLayerRect(rect);
      } else {
        result = await widget.controller.cutoutSelectedImageLayerLasso(
          List<Offset>.unmodifiable(_lassoPoints),
        );
      }

      if (!mounted) return;
      if (result.didCutout) {
        final String successMessage = result.message.trim().isNotEmpty
            ? result.message.trim()
            : 'Lifted selection into a new editable layer (0 credits).';
        Navigator.of(context).pop(successMessage);
        return;
      }

      setState(() {
        _isRunning = false;
        _feedbackMessage = result.message.trim().isNotEmpty
            ? result.message.trim()
            : 'No opaque pixels were inside that selection. Draw over the object and try again.';
        _feedbackSuggestsManual = false;
        _feedbackIsError = result.outcome == SplitOutcome.invalidImage ||
            result.outcome == SplitOutcome.oversizedImage;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _isRunning = false;
        _feedbackMessage =
            'Could not apply that cutout. Clear and draw a fresh selection.';
        _feedbackSuggestsManual = false;
        _feedbackIsError = true;
      });
    }
  }

  void _handleCanvasPointerDown(PointerDownEvent event, Size canvasSize) {
    if (_isRunning || _activePointerId != null) return;
    _activePointerId = event.pointer;
    _pointerDownLocalPosition = event.localPosition;
    _isFreehandDragging = false;

    if (_tool == _ManualCutoutTool.rect) {
      final Offset normalized =
          _normalizePoint(event.localPosition, canvasSize);
      setState(() {
        _feedbackMessage = null;
        _rectStart = normalized;
        _rectCurrent = normalized;
      });
    }
  }

  void _handleCanvasPointerMove(PointerMoveEvent event, Size canvasSize) {
    if (_isRunning || _activePointerId != event.pointer) return;
    final Offset normalized = _normalizePoint(event.localPosition, canvasSize);

    if (_tool == _ManualCutoutTool.rect) {
      setState(() {
        _rectCurrent = normalized;
      });
      return;
    }

    final Offset? downPosition = _pointerDownLocalPosition;
    if (!_isFreehandDragging &&
        downPosition != null &&
        (event.localPosition - downPosition).distance >= 10.0) {
      setState(() {
        _isFreehandDragging = true;
        _feedbackMessage = null;
        if (_lastLassoInputWasDrag) {
          _lassoPoints.clear();
        }
        _lastLassoInputWasDrag = true;
        _lassoPoints.add(_normalizePoint(downPosition, canvasSize));
        _lassoPoints.add(normalized);
      });
      return;
    }

    if (_isFreehandDragging) {
      if (_lassoPoints.isEmpty ||
          (normalized - _lassoPoints.last).distance >= 0.015) {
        setState(() {
          _lassoPoints.add(normalized);
        });
      }
    }
  }

  void _handleCanvasPointerUp(PointerUpEvent event, Size canvasSize) {
    if (_activePointerId != event.pointer) return;
    final bool wasFreehand = _isFreehandDragging;
    _activePointerId = null;
    _pointerDownLocalPosition = null;
    _isFreehandDragging = false;
    if (_isRunning) return;

    final Offset normalized = _normalizePoint(event.localPosition, canvasSize);
    if (_tool == _ManualCutoutTool.rect) {
      setState(() {
        _rectCurrent = normalized;
        if (_normalizedRect == null) {
          _rectStart = null;
          _rectCurrent = null;
          _feedbackMessage =
              'Selection is too small. Drag a larger rectangle over the PNG object to lift it into a new layer.';
          _feedbackSuggestsManual = false;
          _feedbackIsError = false;
        }
      });
      return;
    }

    if (!wasFreehand) {
      setState(() {
        _lastLassoInputWasDrag = false;
        _lassoPoints.add(normalized);
        _feedbackMessage = null;
      });
    }
  }

  void _handleCanvasPointerCancel(PointerCancelEvent event) {
    if (_activePointerId != event.pointer) return;
    _activePointerId = null;
    _pointerDownLocalPosition = null;
    _isFreehandDragging = false;
  }

  @override
  Widget build(BuildContext context) {
    final PeelPalette p = context.peel;
    final CanvasLayer? selected = widget.controller.selectedLayer;
    final bool canSplit = widget.controller.canSplitSelectedLayer;
    final double maxSheetHeight = MediaQuery.sizeOf(context).height * 0.88;

    return DecoratedBox(
      decoration: BoxDecoration(
        color: p.studioSurface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
      ),
      child: SafeArea(
        key: const Key('layer-split-sheet'),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: maxSheetHeight),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _buildHeader(p, selected),
              const Divider(height: 1),
              Flexible(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(16, 14, 16, 16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      _buildModeToggle(p),
                      const SizedBox(height: 14),
                      if (!canSplit) ...<Widget>[
                        _buildFeedbackBanner(
                          palette: p,
                          message: _unavailableReason(selected),
                          isError: false,
                          showManualSwitch: false,
                        ),
                        const SizedBox(height: 12),
                      ],
                      if (_mode == _SplitMode.auto)
                        _buildAutoSeparateSection(
                          palette: p,
                          canSplit: canSplit,
                        )
                      else
                        _buildManualCutoutSection(
                          palette: p,
                          selected: selected,
                          canSplit: canSplit,
                        ),
                      if (_feedbackMessage != null) ...<Widget>[
                        const SizedBox(height: 12),
                        _buildFeedbackBanner(
                          palette: p,
                          message: _feedbackMessage!,
                          isError: _feedbackIsError,
                          showManualSwitch: _feedbackSuggestsManual &&
                              _mode == _SplitMode.auto,
                        ),
                      ],
                      const SizedBox(height: 16),
                      OutlinedButton(
                        key: const Key('split-cancel-button'),
                        onPressed: _isRunning
                            ? null
                            : () => Navigator.of(context).maybePop(),
                        child: const Text('Cancel'),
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

  String _unavailableReason(CanvasLayer? selected) {
    if (widget.controller.hasMultiSelection) {
      return 'Select a single unlocked PNG image layer to split.';
    }
    if (selected == null || selected.type != LayerType.image) {
      return 'Select an unlocked PNG image layer to split.';
    }
    if (selected.locked) {
      return '"${selected.name}" is locked. Unlock it in the Layers list to split.';
    }
    final String? projectId = widget.controller.activeProject?.id;
    if (projectId != null &&
        widget.controller.isLayerEditInFlightForLayer(projectId, selected.id)) {
      return 'An AI edit is currently running on "${selected.name}". Wait for it to finish before splitting.';
    }
    return 'This layer cannot be split right now.';
  }

  Widget _buildHeader(PeelPalette p, CanvasLayer? selected) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 8, 10),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: <Widget>[
                    Text(
                      'Split Layer',
                      style: TextStyle(
                        color: p.primaryInk,
                        fontSize: 17,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 3,
                      ),
                      decoration: BoxDecoration(
                        color: p.goldSoft,
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(color: p.peelGold),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: <Widget>[
                          Icon(
                            Icons.offline_bolt_outlined,
                            size: 13,
                            color: p.primaryInk,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '0 credits (local)',
                            style: TextStyle(
                              color: p.primaryInk,
                              fontSize: 11,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (selected != null) ...<Widget>[
                  const SizedBox(height: 2),
                  Text(
                    selected.name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: p.secondaryInk,
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ],
              ],
            ),
          ),
          IconButton(
            tooltip: 'Close Split Layer',
            onPressed:
                _isRunning ? null : () => Navigator.of(context).maybePop(),
            icon: const Icon(Icons.close),
          ),
        ],
      ),
    );
  }

  Widget _buildModeToggle(PeelPalette p) {
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: p.studioBackdrop,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: p.border),
      ),
      child: Row(
        children: <Widget>[
          Expanded(
            child: _modeTabButton(
              palette: p,
              buttonKey: const Key('split-mode-auto'),
              label: 'Auto Separate',
              icon: Icons.auto_awesome_mosaic_outlined,
              selected: _mode == _SplitMode.auto,
              onTap: () => _switchMode(_SplitMode.auto),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: _modeTabButton(
              palette: p,
              buttonKey: const Key('split-mode-manual'),
              label: 'Manual Cutout',
              icon: Icons.crop_free_outlined,
              selected: _mode == _SplitMode.manual,
              onTap: () => _switchMode(_SplitMode.manual),
            ),
          ),
        ],
      ),
    );
  }

  Widget _modeTabButton({
    required PeelPalette palette,
    required Key buttonKey,
    required String label,
    required IconData icon,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: Material(
        color: selected ? palette.studioIndigo : Colors.transparent,
        borderRadius: BorderRadius.circular(9),
        child: InkWell(
          key: buttonKey,
          onTap: _isRunning ? null : onTap,
          borderRadius: BorderRadius.circular(9),
          child: ConstrainedBox(
            constraints: const BoxConstraints(
              minHeight: PeelTheme.minTouchTarget,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: <Widget>[
                  Icon(
                    icon,
                    size: 16,
                    color: selected
                        ? palette.onStudioIndigo
                        : palette.primaryInk,
                  ),
                  const SizedBox(width: 6),
                  Flexible(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: selected
                            ? palette.onStudioIndigo
                            : palette.primaryInk,
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                      ),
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

  Widget _buildAutoSeparateSection({
    required PeelPalette palette,
    required bool canSplit,
  }) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: palette.studioBackdrop,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: palette.border),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            'Separate disconnected objects automatically',
            style: TextStyle(
              color: palette.primaryInk,
              fontSize: 14,
              fontWeight: FontWeight.w800,
            ),
          ),
          const SizedBox(height: 6),
          Text(
            'Detects distinct transparent-separated objects in this PNG and places each on its own movable layer. Runs locally on your device for 0 credits, and Undo restores the original layer in one step.',
            style: TextStyle(
              color: palette.secondaryInk,
              fontSize: 13,
              height: 1.4,
            ),
          ),
          const SizedBox(height: 14),
          FilledButton.icon(
            key: const Key('split-run-auto-button'),
            onPressed: (_isRunning || !canSplit) ? null : _runAutoSeparate,
            icon: _isRunning
                ? SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: palette.onPeelGold,
                    ),
                  )
                : const Icon(Icons.auto_awesome_mosaic_outlined, size: 18),
            label: Text(
              _isRunning
                  ? 'Separating Objects...'
                  : 'Separate Objects (0 credits)',
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildManualCutoutSection({
    required PeelPalette palette,
    required CanvasLayer? selected,
    required bool canSplit,
  }) {
    final Uint8List? pngBytes = _resolveLayerPngBytes(selected);
    final double aspectRatio =
        (selected != null && selected.width > 0 && selected.height > 0)
            ? (selected.width / selected.height).clamp(0.6, 2.0)
            : 1.0;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            _toolChip(
              palette: palette,
              chipKey: const Key('split-tool-rect'),
              label: 'Rectangle',
              icon: Icons.crop_square_outlined,
              selected: _tool == _ManualCutoutTool.rect,
              onTap: () => _switchManualTool(_ManualCutoutTool.rect),
            ),
            _toolChip(
              palette: palette,
              chipKey: const Key('split-tool-lasso'),
              label: 'Polygon / Lasso',
              icon: Icons.polyline_outlined,
              selected: _tool == _ManualCutoutTool.lasso,
              onTap: () => _switchManualTool(_ManualCutoutTool.lasso),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Text(
          _tool == _ManualCutoutTool.rect
              ? 'Drag across the preview to box the pixels you want to lift into a new layer.'
              : 'Tap point-by-point around touching objects or drag freehand. Place at least 3 points (${_lassoPoints.length} placed).',
          style: TextStyle(
            color: palette.secondaryInk,
            fontSize: 12,
            height: 1.35,
          ),
        ),
        const SizedBox(height: 10),
        LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final double maxWidth = constraints.maxWidth.isFinite
                ? constraints.maxWidth
                : 280.0;
            final double maxHeight = math.min(maxWidth, 240.0);
            double boxWidth = maxWidth;
            double boxHeight = boxWidth / aspectRatio;
            if (boxHeight > maxHeight) {
              boxHeight = maxHeight;
              boxWidth = boxHeight * aspectRatio;
            }
            final Size previewSize = Size(
              math.max(120.0, boxWidth),
              math.max(120.0, boxHeight),
            );

            return Center(
              child: Container(
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: palette.studioIndigo,
                    width: 1.5,
                  ),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(10.5),
                  child: SizedBox(
                    key: const Key('split-cutout-canvas'),
                    width: previewSize.width,
                    height: previewSize.height,
                    child: RawGestureDetector(
                      behavior: HitTestBehavior.opaque,
                      gestures: <Type, GestureRecognizerFactory>{
                        EagerGestureRecognizer:
                            GestureRecognizerFactoryWithHandlers<
                                EagerGestureRecognizer>(
                          () => EagerGestureRecognizer(),
                          (EagerGestureRecognizer instance) {},
                        ),
                      },
                      child: Listener(
                        behavior: HitTestBehavior.opaque,
                        onPointerDown: (PointerDownEvent event) =>
                            _handleCanvasPointerDown(event, previewSize),
                        onPointerMove: (PointerMoveEvent event) =>
                            _handleCanvasPointerMove(event, previewSize),
                        onPointerUp: (PointerUpEvent event) =>
                            _handleCanvasPointerUp(event, previewSize),
                        onPointerCancel: _handleCanvasPointerCancel,
                        child: Stack(
                          fit: StackFit.expand,
                          children: <Widget>[
                            const CustomPaint(
                              painter: _CheckerboardPainter(),
                            ),
                            if (pngBytes != null)
                              Image.memory(
                                pngBytes,
                                fit: BoxFit.fill,
                                gaplessPlayback: true,
                                errorBuilder: (_, __, ___) => Center(
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 10,
                                      vertical: 6,
                                    ),
                                    decoration: BoxDecoration(
                                      color: palette.studioSurface
                                          .withValues(alpha: 0.92),
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: Text(
                                      'Preview unavailable',
                                      style: TextStyle(
                                        color: palette.secondaryInk,
                                        fontSize: 12,
                                      ),
                                    ),
                                  ),
                                ),
                              )
                            else
                              Center(
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 6,
                                  ),
                                  decoration: BoxDecoration(
                                    color: palette.studioSurface
                                        .withValues(alpha: 0.92),
                                    borderRadius: BorderRadius.circular(8),
                                  ),
                                  child: Text(
                                    'No PNG preview available',
                                    style: TextStyle(
                                      color: palette.secondaryInk,
                                      fontSize: 12,
                                    ),
                                  ),
                                ),
                              ),
                            CustomPaint(
                              painter: _CutoutOverlayPainter(
                                tool: _tool,
                                normalizedRect: _normalizedRect,
                                lassoPoints: List<Offset>.of(_lassoPoints),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            );
          },
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            OutlinedButton.icon(
              key: const Key('split-undo-point'),
              onPressed: (!_isRunning &&
                      _tool == _ManualCutoutTool.lasso &&
                      _lassoPoints.isNotEmpty)
                  ? _undoLassoPoint
                  : null,
              icon: const Icon(Icons.undo, size: 17),
              label: const Text('Undo Point'),
            ),
            OutlinedButton.icon(
              key: const Key('split-clear-selection'),
              onPressed: (!_isRunning && _hasAnyManualSelection)
                  ? _clearManualSelection
                  : null,
              icon: const Icon(Icons.clear, size: 17),
              label: const Text('Clear Selection'),
            ),
          ],
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          key: const Key('split-apply-cutout'),
          onPressed: (_isRunning || !canSplit || !_hasValidManualSelection)
              ? null
              : _applyManualCutout,
          icon: _isRunning
              ? SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: palette.onPeelGold,
                  ),
                )
              : const Icon(Icons.content_cut_outlined, size: 18),
          label: Text(
            _isRunning ? 'Lifting Selection...' : 'Lift into New Layer',
          ),
        ),
      ],
    );
  }

  Widget _toolChip({
    required PeelPalette palette,
    required Key chipKey,
    required String label,
    required IconData icon,
    required bool selected,
    required VoidCallback onTap,
  }) {
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      child: Material(
        color: selected ? palette.studioIndigoSoft : palette.studioSurface,
        borderRadius: BorderRadius.circular(10),
        child: InkWell(
          key: chipKey,
          onTap: _isRunning ? null : onTap,
          borderRadius: BorderRadius.circular(10),
          child: Container(
            constraints: const BoxConstraints(
              minHeight: PeelTheme.minTouchTarget,
            ),
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(10),
              border: Border.all(
                color: selected
                    ? palette.studioIndigo
                    : palette.borderStrong,
                width: selected ? 1.5 : 1.0,
              ),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Icon(
                  icon,
                  size: 16,
                  color: selected ? palette.studioIndigo : palette.primaryInk,
                ),
                const SizedBox(width: 6),
                Text(
                  label,
                  style: TextStyle(
                    color:
                        selected ? palette.studioIndigo : palette.primaryInk,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildFeedbackBanner({
    required PeelPalette palette,
    required String message,
    required bool isError,
    required bool showManualSwitch,
  }) {
    final Color bgColor =
        isError ? palette.destructiveSoft : palette.goldSoft;
    final Color borderColor =
        isError ? palette.destructive : palette.peelGold;
    final Color iconColor =
        isError ? palette.destructive : palette.primaryInk;

    return Semantics(
      liveRegion: true,
      child: Container(
        key: const Key('split-feedback-banner'),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: borderColor),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(
                  isError ? Icons.error_outline : Icons.info_outline,
                  size: 18,
                  color: iconColor,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    message,
                    style: TextStyle(
                      color: palette.primaryInk,
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                      height: 1.35,
                    ),
                  ),
                ),
              ],
            ),
            if (showManualSwitch) ...<Widget>[
              const SizedBox(height: 10),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  onPressed: () => _switchMode(_SplitMode.manual),
                  icon: const Icon(Icons.crop_free_outlined, size: 16),
                  label: const Text('Switch to Manual Cutout'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _CheckerboardPainter extends CustomPainter {
  const _CheckerboardPainter();

  @override
  void paint(Canvas canvas, Size size) {
    const double tileSize = 12.0;
    final Paint lightPaint = Paint()..color = PeelColors.studioSurface;
    final Paint darkPaint = Paint()..color = const Color(0xFFE5E7EB);

    canvas.drawRect(Offset.zero & size, lightPaint);
    final int cols = (size.width / tileSize).ceil();
    final int rows = (size.height / tileSize).ceil();
    for (int r = 0; r < rows; r++) {
      for (int c = 0; c < cols; c++) {
        if ((r + c).isOdd) {
          canvas.drawRect(
            Rect.fromLTWH(c * tileSize, r * tileSize, tileSize, tileSize),
            darkPaint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _CheckerboardPainter oldDelegate) => false;
}

class _CutoutOverlayPainter extends CustomPainter {
  const _CutoutOverlayPainter({
    required this.tool,
    required this.normalizedRect,
    required this.lassoPoints,
  });

  final _ManualCutoutTool tool;
  final Rect? normalizedRect;
  final List<Offset> lassoPoints;

  @override
  void paint(Canvas canvas, Size size) {
    final Paint fillPaint = Paint()
      ..color = PeelColors.studioIndigo.withValues(alpha: 0.18)
      ..style = PaintingStyle.fill;
    final Paint indigoStroke = Paint()
      ..color = PeelColors.studioIndigo
      ..strokeWidth = 2.5
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;
    final Paint goldStroke = Paint()
      ..color = PeelColors.peelGold
      ..strokeWidth = 1.4
      ..style = PaintingStyle.stroke
      ..strokeJoin = StrokeJoin.round
      ..strokeCap = StrokeCap.round;

    if (tool == _ManualCutoutTool.rect) {
      final Rect? rect = normalizedRect;
      if (rect == null) return;
      final Rect pixelRect = Rect.fromLTRB(
        rect.left * size.width,
        rect.top * size.height,
        rect.right * size.width,
        rect.bottom * size.height,
      );
      canvas.drawRect(pixelRect, fillPaint);
      canvas.drawRect(pixelRect, indigoStroke);
      canvas.drawRect(pixelRect.deflate(1.5), goldStroke);
      return;
    }

    if (lassoPoints.isEmpty) return;

    final List<Offset> pixelPoints = lassoPoints
        .map(
          (Offset p) => Offset(p.dx * size.width, p.dy * size.height),
        )
        .toList(growable: false);

    final Path path = Path()..moveTo(pixelPoints.first.dx, pixelPoints.first.dy);
    for (int i = 1; i < pixelPoints.length; i++) {
      path.lineTo(pixelPoints[i].dx, pixelPoints[i].dy);
    }
    if (pixelPoints.length >= 3) {
      path.close();
      canvas.drawPath(path, fillPaint);
    }
    canvas.drawPath(path, indigoStroke);
    canvas.drawPath(path, goldStroke);

    final bool showNumberedHandles = pixelPoints.length <= 20;
    final Paint vertexFill = Paint()..color = PeelColors.peelGold;
    final Paint vertexBorder = Paint()
      ..color = PeelColors.studioIndigo
      ..strokeWidth = 1.8
      ..style = PaintingStyle.stroke;

    for (int i = 0; i < pixelPoints.length; i++) {
      final Offset pt = pixelPoints[i];
      if (!showNumberedHandles && i > 0 && i < pixelPoints.length - 1) {
        continue;
      }
      final double radius = showNumberedHandles ? 8.0 : 5.0;
      canvas.drawCircle(pt, radius, vertexFill);
      canvas.drawCircle(pt, radius, vertexBorder);

      if (showNumberedHandles) {
        final TextPainter labelPainter = TextPainter(
          text: TextSpan(
            text: '${i + 1}',
            style: const TextStyle(
              color: PeelColors.primaryInk,
              fontSize: 9,
              fontWeight: FontWeight.w800,
            ),
          ),
          textDirection: TextDirection.ltr,
        )..layout();
        labelPainter.paint(
          canvas,
          pt - Offset(labelPainter.width / 2, labelPainter.height / 2),
        );
      }
    }
  }

  @override
  bool shouldRepaint(covariant _CutoutOverlayPainter oldDelegate) {
    return oldDelegate.tool != tool ||
        oldDelegate.normalizedRect != normalizedRect ||
        oldDelegate.lassoPoints.length != lassoPoints.length ||
        (lassoPoints.isNotEmpty &&
            oldDelegate.lassoPoints.isNotEmpty &&
            oldDelegate.lassoPoints.last != lassoPoints.last);
  }
}
