import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../models/layer_effects.dart';
import '../models/layer_model.dart';
import '../models/project_model.dart';
import '../theme/peel_theme.dart';

/// Interactive layered artboard canvas supporting:
/// - Real `RepaintBoundary` capture for 1x/2x PNG export
/// - Direct tap-to-select, shift-click additive multi-select, & drag-to-move
/// - Touch-friendly (>= 44x44 logical px) corner resize & rotate handles
/// - Center snapping guides (within <= 6 canvas px) in interactive mode
/// - Clean export mode (`exportMode: true`) with zero selection/guide chrome
/// - Instant before/after preview (`compareOriginal: true`) on selected layers
/// - Nondestructive per-layer effects compositing (presets, color adjustments,
///   blur, vignette, drop shadow, glow, blend modes, shape gradients, text FX)
class LayeredCanvas extends StatefulWidget {
  const LayeredCanvas({
    super.key,
    required this.project,
    required this.selectedLayerId,
    required this.repaintKey,
    required this.onSelectLayer,
    required this.onBeginGesture,
    required this.onMoveLayer,
    required this.onResizeLayer,
    required this.onRotateLayer,
    this.interactive = true,
    this.exportMode = false,
    this.compareOriginal = false,
    this.selectedLayerIds = const <String>{},
    this.onSelectLayerWithOptions,
    this.onMoveSelectedLayers,
    this.onTransformStart,
    this.onTransformEnd,
    this.snapToCenterGuides = true,
  });

  final StudioProject project;
  final String? selectedLayerId;
  final GlobalKey? repaintKey;
  final ValueChanged<String?> onSelectLayer;
  final VoidCallback onBeginGesture;
  final void Function(String layerId, double dx, double dy) onMoveLayer;
  final void Function(String layerId, double width, double height) onResizeLayer;
  final void Function(String layerId, double rotationDegrees) onRotateLayer;
  final bool interactive;
  final bool exportMode;
  final bool compareOriginal;
  final Set<String> selectedLayerIds;
  final void Function(String? layerId, {bool additive})?
      onSelectLayerWithOptions;
  final void Function(double dx, double dy)? onMoveSelectedLayers;
  final VoidCallback? onTransformStart;
  final VoidCallback? onTransformEnd;
  final bool snapToCenterGuides;

  @override
  State<LayeredCanvas> createState() => _LayeredCanvasState();
}

class _LayeredCanvasState extends State<LayeredCanvas> {
  static const double _centerSnapThresholdPx = 6.0;

  final Map<String, Uint8List> _decodedImageCache = <String, Uint8List>{};
  double _resizeStartWidth = 0;
  double _resizeStartHeight = 0;
  double _resizeAccumDx = 0;
  double _resizeAccumDy = 0;
  double _rotateStartDegrees = 0;
  double _rotateAccumDx = 0;

  // Center snapping state for active drag gesture.
  double _dragUnsnappedCenterX = 0;
  double _dragUnsnappedCenterY = 0;
  double _dragAppliedCenterX = 0;
  double _dragAppliedCenterY = 0;
  bool _dragMoveMultiSelection = false;
  bool _showVerticalSnapGuide = false;
  bool _showHorizontalSnapGuide = false;

  bool get _isInteractive => widget.interactive && !widget.exportMode;

  Set<String> _effectiveSelectedIds() {
    if (widget.selectedLayerIds.isNotEmpty) {
      return widget.selectedLayerIds;
    }
    if (widget.selectedLayerId != null) {
      return <String>{widget.selectedLayerId!};
    }
    return const <String>{};
  }

  void _selectLayer(String? layerId, {bool additive = false}) {
    if (widget.onSelectLayerWithOptions != null) {
      widget.onSelectLayerWithOptions!(layerId, additive: additive);
    } else {
      widget.onSelectLayer(layerId);
    }
  }

  void _beginTransform() {
    if (widget.onTransformStart != null) {
      widget.onTransformStart!();
    } else {
      widget.onBeginGesture();
    }
  }

  void _endTransform() {
    _clearSnapGuides();
    widget.onTransformEnd?.call();
  }

  void _clearSnapGuides() {
    if (_showVerticalSnapGuide || _showHorizontalSnapGuide) {
      setState(() {
        _showVerticalSnapGuide = false;
        _showHorizontalSnapGuide = false;
      });
    }
  }

  Offset _selectionCenterForDrag(
    CanvasLayer draggedLayer,
    Set<String> selectedIds,
    bool moveMulti,
  ) {
    if (!moveMulti) {
      return Offset(
        draggedLayer.x + (draggedLayer.width / 2.0),
        draggedLayer.y + (draggedLayer.height / 2.0),
      );
    }
    double minX = double.infinity;
    double minY = double.infinity;
    double maxX = double.negativeInfinity;
    double maxY = double.negativeInfinity;
    for (final CanvasLayer layer in widget.project.layers) {
      if (!layer.visible || layer.locked || !selectedIds.contains(layer.id)) {
        continue;
      }
      if (layer.x < minX) minX = layer.x;
      if (layer.y < minY) minY = layer.y;
      if (layer.x + layer.width > maxX) maxX = layer.x + layer.width;
      if (layer.y + layer.height > maxY) maxY = layer.y + layer.height;
    }
    if (!minX.isFinite || !minY.isFinite) {
      return Offset(
        draggedLayer.x + (draggedLayer.width / 2.0),
        draggedLayer.y + (draggedLayer.height / 2.0),
      );
    }
    return Offset((minX + maxX) / 2.0, (minY + maxY) / 2.0);
  }

  @override
  Widget build(BuildContext context) {
    final StudioProject project = widget.project;
    final bool interactive = _isInteractive;
    final Set<String> activeSelectedIds =
        widget.exportMode ? const <String>{} : _effectiveSelectedIds();
    final Set<String> selectedIds =
        interactive ? activeSelectedIds : const <String>{};

    return AspectRatio(
      aspectRatio: project.preset.aspectRatio,
      child: LayoutBuilder(
        builder: (BuildContext context, BoxConstraints constraints) {
          final double displayWidth = constraints.maxWidth;
          final double displayHeight = constraints.maxHeight;
          final double scale = displayWidth / project.width;

          final Widget artboard = ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: Container(
              width: displayWidth,
              height: displayHeight,
              color: project.backgroundColor,
              child: Stack(
                clipBehavior: Clip.hardEdge,
                children: <Widget>[
                  if (interactive)
                    Positioned.fill(
                      child: GestureDetector(
                        behavior: HitTestBehavior.translucent,
                        onTap: () => _selectLayer(null),
                      ),
                    ),
                  for (final CanvasLayer layer in project.layers)
                    if (layer.visible)
                      _buildLayerWidget(
                        layer,
                        scale,
                        interactive: interactive,
                        selectedIds: selectedIds,
                        compareSelectedIds: activeSelectedIds,
                      ),
                ],
              ),
            ),
          );

          final Widget exportableArtboard = widget.repaintKey != null
              ? RepaintBoundary(
                  key: widget.repaintKey,
                  child: artboard,
                )
              : artboard;

          final List<CanvasLayer> selectedVisibleLayers = <CanvasLayer>[];
          if (interactive && selectedIds.isNotEmpty) {
            for (final CanvasLayer layer in project.layers) {
              if (layer.visible && selectedIds.contains(layer.id)) {
                selectedVisibleLayers.add(layer);
              }
            }
          }

          final bool showGuides = interactive &&
              widget.snapToCenterGuides &&
              (_showVerticalSnapGuide || _showHorizontalSnapGuide);

          final PeelPalette p = context.peel;
          final Color snapGuideColor = p.studioIndigo.withValues(alpha: 0.75);

          return Container(
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(6),
              boxShadow: <BoxShadow>[
                BoxShadow(
                  color: p.isDark
                      ? const Color(0x66000000)
                      : const Color(0x1A111827),
                  blurRadius: 24,
                  offset: const Offset(0, 8),
                ),
              ],
            ),
            child: Stack(
              clipBehavior: Clip.none,
              children: <Widget>[
                exportableArtboard,
                if (showGuides && _showVerticalSnapGuide)
                  Positioned(
                    left: (displayWidth / 2.0) - 0.5,
                    top: 0,
                    bottom: 0,
                    width: 1,
                    child: IgnorePointer(
                      child: ColoredBox(
                        key: const ValueKey<String>('snap-guide-vertical'),
                        color: snapGuideColor,
                      ),
                    ),
                  ),
                if (showGuides && _showHorizontalSnapGuide)
                  Positioned(
                    top: (displayHeight / 2.0) - 0.5,
                    left: 0,
                    right: 0,
                    height: 1,
                    child: IgnorePointer(
                      child: ColoredBox(
                        key: const ValueKey<String>('snap-guide-horizontal'),
                        color: snapGuideColor,
                      ),
                    ),
                  ),
                if (interactive && selectedVisibleLayers.length == 1)
                  _buildSelectionOverlay(
                    p,
                    selectedVisibleLayers.first,
                    scale,
                    showHandles: !selectedVisibleLayers.first.locked,
                    isPrimary: true,
                  )
                else if (interactive && selectedVisibleLayers.length > 1)
                  for (final CanvasLayer layer in selectedVisibleLayers)
                    _buildSelectionOverlay(
                      p,
                      layer,
                      scale,
                      showHandles: false,
                      isPrimary: layer.id == widget.selectedLayerId,
                    ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildLayerWidget(
    CanvasLayer layer,
    double scale, {
    required bool interactive,
    required Set<String> selectedIds,
    required Set<String> compareSelectedIds,
  }) {
    final double left = layer.x * scale;
    final double top = layer.y * scale;
    final double width = layer.width * scale;
    final double height = layer.height * scale;

    final bool suppressEffects = widget.compareOriginal &&
        !widget.exportMode &&
        compareSelectedIds.contains(layer.id);
    final LayerEffects effects =
        suppressEffects ? LayerEffects.none : layer.effects;

    final Widget rawContent = _buildRawLayerContent(
      layer,
      scale,
      effects,
      isDecorativeSilhouette: false,
    );

    final double clampedOpacity = layer.opacity.clamp(0.0, 1.0);
    final Widget content;

    if (effects.blendMode != LayerBlendMode.normal) {
      // Non-normal blend modes run in a single RenderProxyBox canvas pass so
      // color matrix, blur, vignette, shadow, and glow never force child
      // compositing layers that would bypass saveLayer(blendMode).
      final Widget flippedRaw = (layer.flipHorizontal || layer.flipVertical)
          ? Transform.flip(
              flipX: layer.flipHorizontal,
              flipY: layer.flipVertical,
              child: rawContent,
            )
          : rawContent;

      List<double>? colorMatrix;
      if (effects.hasColorMatrix) {
        final List<double> composed =
            EffectColorMatrix.composeForEffects(effects);
        if (!EffectColorMatrix.isIdentityMatrix(composed)) {
          colorMatrix = composed;
        }
      }

      final double blurSigma = effects.adjustments.blur > 0.001
          ? (effects.adjustments.blur * scale).clamp(0.1, 48.0)
          : 0.0;

      content = _BlendModeLayer(
        key: ValueKey<String>('blend-layer-${layer.id}'),
        blendMode: effects.blendMode.flutterBlendMode,
        opacity: clampedOpacity,
        colorMatrix: colorMatrix,
        blurSigma: blurSigma,
        vignette: effects.adjustments.vignette.clamp(0.0, 1.0),
        shadow: effects.shadow,
        glow: effects.glow,
        scale: scale,
        child: flippedRaw,
      );
    } else {
      Widget composited = _applyColorAndLensEffects(
        layer,
        scale,
        effects,
        rawContent,
      );

      if (layer.flipHorizontal || layer.flipVertical) {
        composited = Transform.flip(
          flipX: layer.flipHorizontal,
          flipY: layer.flipVertical,
          child: composited,
        );
      }

      composited = _applyShadowAndGlow(
        layer,
        scale,
        width,
        height,
        effects,
        composited,
      );

      content = Opacity(
        opacity: clampedOpacity,
        child: composited,
      );
    }

    final Widget rotated = Transform.rotate(
      angle: layer.rotation * math.pi / 180.0,
      child: SizedBox(
        width: width,
        height: height,
        child: content,
      ),
    );

    if (!interactive) {
      return Positioned(left: left, top: top, child: rotated);
    }

    final bool isSelected = selectedIds.contains(layer.id);

    return Positioned(
      left: left,
      top: top,
      child: Semantics(
        label: '${layer.name} layer${layer.locked ? ', locked' : ''}',
        selected: isSelected,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          dragStartBehavior: DragStartBehavior.down,
          onTap: () {
            final bool isShift = HardwareKeyboard.instance.isShiftPressed;
            _selectLayer(layer.id, additive: isShift);
          },
          onPanStart: layer.locked
              ? null
              : (_) {
                  final Set<String> currentSelection = _effectiveSelectedIds();
                  final bool alreadySelected =
                      currentSelection.contains(layer.id);
                  if (!alreadySelected) {
                    _selectLayer(
                      layer.id,
                      additive: HardwareKeyboard.instance.isShiftPressed,
                    );
                  }
                  final Set<String> activeSelection = alreadySelected
                      ? currentSelection
                      : <String>{layer.id};
                  _dragMoveMultiSelection = activeSelection.length > 1 &&
                      activeSelection.contains(layer.id) &&
                      widget.onMoveSelectedLayers != null;
                  final Offset startCenter = _selectionCenterForDrag(
                    layer,
                    activeSelection,
                    _dragMoveMultiSelection,
                  );
                  _dragUnsnappedCenterX = startCenter.dx;
                  _dragUnsnappedCenterY = startCenter.dy;
                  _dragAppliedCenterX = startCenter.dx;
                  _dragAppliedCenterY = startCenter.dy;
                  _beginTransform();
                },
          onPanUpdate: layer.locked
              ? null
              : (DragUpdateDetails details) {
                  final double rawDx = details.delta.dx / scale;
                  final double rawDy = details.delta.dy / scale;
                  double effectiveDx = rawDx;
                  double effectiveDy = rawDy;

                  if (widget.snapToCenterGuides && _isInteractive) {
                    _dragUnsnappedCenterX += rawDx;
                    _dragUnsnappedCenterY += rawDy;
                    final double canvasCenterX = widget.project.width / 2.0;
                    final double canvasCenterY = widget.project.height / 2.0;
                    final bool snapX =
                        (_dragUnsnappedCenterX - canvasCenterX).abs() <=
                            _centerSnapThresholdPx;
                    final bool snapY =
                        (_dragUnsnappedCenterY - canvasCenterY).abs() <=
                            _centerSnapThresholdPx;
                    final double targetCenterX =
                        snapX ? canvasCenterX : _dragUnsnappedCenterX;
                    final double targetCenterY =
                        snapY ? canvasCenterY : _dragUnsnappedCenterY;
                    effectiveDx = targetCenterX - _dragAppliedCenterX;
                    effectiveDy = targetCenterY - _dragAppliedCenterY;
                    _dragAppliedCenterX = targetCenterX;
                    _dragAppliedCenterY = targetCenterY;

                    if (snapX != _showVerticalSnapGuide ||
                        snapY != _showHorizontalSnapGuide) {
                      setState(() {
                        _showVerticalSnapGuide = snapX;
                        _showHorizontalSnapGuide = snapY;
                      });
                    }
                  }

                  if (_dragMoveMultiSelection &&
                      widget.onMoveSelectedLayers != null) {
                    widget.onMoveSelectedLayers!(effectiveDx, effectiveDy);
                  } else {
                    widget.onMoveLayer(layer.id, effectiveDx, effectiveDy);
                  }
                },
          onPanEnd: layer.locked ? null : (_) => _endTransform(),
          onPanCancel: layer.locked ? null : _endTransform,
          child: rotated,
        ),
      ),
    );
  }

  Widget _buildRawLayerContent(
    CanvasLayer layer,
    double scale,
    LayerEffects effects, {
    required bool isDecorativeSilhouette,
  }) {
    return switch (layer.type) {
      LayerType.shape => _buildShape(layer, scale, effects.shapeGradient),
      LayerType.text => _buildText(
          layer,
          scale,
          effects.textEffect,
          isDecorativeSilhouette: isDecorativeSilhouette,
        ),
      LayerType.image => _buildImage(layer),
    };
  }

  Widget _applyColorAndLensEffects(
    CanvasLayer layer,
    double scale,
    LayerEffects effects,
    Widget child,
  ) {
    Widget result = child;

    if (effects.hasColorMatrix) {
      final List<double> matrix = EffectColorMatrix.composeForEffects(effects);
      if (!EffectColorMatrix.isIdentityMatrix(matrix)) {
        result = ColorFiltered(
          key: ValueKey<String>('color-filter-${layer.id}'),
          colorFilter: ColorFilter.matrix(matrix),
          child: result,
        );
      }
    }

    final double blurRadius = effects.adjustments.blur;
    if (blurRadius > 0.001) {
      final double sigma = (blurRadius * scale).clamp(0.1, 48.0);
      result = ImageFiltered(
        key: ValueKey<String>('blur-filter-${layer.id}'),
        imageFilter: ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
        child: result,
      );
    }

    final double vignette = effects.adjustments.vignette;
    if (vignette > 0.001) {
      final double edgeAlpha =
          (vignette.clamp(0.0, 1.0) * 0.72).clamp(0.0, 0.85);
      result = ShaderMask(
        key: ValueKey<String>('vignette-overlay-${layer.id}'),
        blendMode: BlendMode.srcATop,
        shaderCallback: (Rect bounds) {
          return RadialGradient(
            center: Alignment.center,
            radius: 0.65,
            colors: <Color>[
              const Color(0x00000000),
              const Color(0xFF000000).withValues(alpha: edgeAlpha),
            ],
            stops: const <double>[0.38, 1.0],
          ).createShader(bounds);
        },
        child: result,
      );
    }

    return result;
  }

  Widget _applyShadowAndGlow(
    CanvasLayer layer,
    double scale,
    double width,
    double height,
    LayerEffects effects,
    Widget foreground,
  ) {
    final LayerShadow shadow = effects.shadow;
    final LayerGlow glow = effects.glow;
    final bool hasShadow = shadow.enabled && shadow.opacity > 0.001;
    final bool hasGlow = glow.enabled && glow.opacity > 0.001;

    if (!hasShadow && !hasGlow) {
      return foreground;
    }

    Widget buildAlphaSilhouette() {
      Widget silhouette = _buildRawLayerContent(
        layer,
        scale,
        effects,
        isDecorativeSilhouette: true,
      );
      if (layer.flipHorizontal || layer.flipVertical) {
        silhouette = Transform.flip(
          flipX: layer.flipHorizontal,
          flipY: layer.flipVertical,
          child: silhouette,
        );
      }
      return silhouette;
    }

    final List<Widget> stackChildren = <Widget>[];

    if (hasGlow) {
      final Color glowColor =
          glow.color.withValues(alpha: glow.opacity.clamp(0.0, 1.0));
      final double sigma =
          ((glow.blur + glow.spread) * scale * 0.5).clamp(0.0, 60.0);
      final double maxDim = math.max(math.max(width, height), 1.0);
      final double spreadScale = glow.spread > 0.001
          ? (1.0 + ((glow.spread * scale * 2.0) / maxDim)).clamp(1.0, 1.35)
          : 1.0;

      Widget glowWidget = ColorFiltered(
        colorFilter: ColorFilter.mode(glowColor, BlendMode.srcIn),
        child: buildAlphaSilhouette(),
      );
      if (spreadScale > 1.001) {
        glowWidget = Transform.scale(
          scale: spreadScale,
          child: glowWidget,
        );
      }
      if (sigma > 0.05) {
        glowWidget = ImageFiltered(
          imageFilter: ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
          child: glowWidget,
        );
      }
      stackChildren.add(
        Positioned.fill(
          child: IgnorePointer(
            child: ExcludeSemantics(
              child: KeyedSubtree(
                key: ValueKey<String>('layer-glow-${layer.id}'),
                child: glowWidget,
              ),
            ),
          ),
        ),
      );
    }

    if (hasShadow) {
      final Color shadowColor =
          shadow.color.withValues(alpha: shadow.opacity.clamp(0.0, 1.0));
      final double sigma = (shadow.blur * scale * 0.5).clamp(0.0, 60.0);

      Widget shadowWidget = ColorFiltered(
        colorFilter: ColorFilter.mode(shadowColor, BlendMode.srcIn),
        child: buildAlphaSilhouette(),
      );
      if (sigma > 0.05) {
        shadowWidget = ImageFiltered(
          imageFilter: ui.ImageFilter.blur(sigmaX: sigma, sigmaY: sigma),
          child: shadowWidget,
        );
      }
      shadowWidget = Transform.translate(
        offset: Offset(shadow.offsetX * scale, shadow.offsetY * scale),
        child: shadowWidget,
      );
      stackChildren.add(
        Positioned.fill(
          child: IgnorePointer(
            child: ExcludeSemantics(
              child: KeyedSubtree(
                key: ValueKey<String>('layer-shadow-${layer.id}'),
                child: shadowWidget,
              ),
            ),
          ),
        ),
      );
    }

    stackChildren.add(foreground);

    return Stack(
      clipBehavior: Clip.none,
      fit: StackFit.expand,
      children: stackChildren,
    );
  }

  LinearGradient? _buildShapeGradient(ShapeGradientFill gradient) {
    if (!gradient.enabled) return null;
    final double rad = (gradient.angleDegrees - 90.0) * math.pi / 180.0;
    final double dx = math.cos(rad);
    final double dy = math.sin(rad);
    return LinearGradient(
      begin: Alignment(-dx, -dy),
      end: Alignment(dx, dy),
      colors: <Color>[gradient.startColor, gradient.endColor],
    );
  }

  Widget _buildShape(
    CanvasLayer layer,
    double scale,
    ShapeGradientFill shapeGradient,
  ) {
    final double strokeWidth = layer.strokeWidth * scale;
    final Border? border = strokeWidth > 0
        ? Border.all(color: layer.strokeColor, width: strokeWidth)
        : null;
    final LinearGradient? gradient = _buildShapeGradient(shapeGradient);
    final Color? fillColor = gradient == null ? layer.fillColor : null;

    switch (layer.shapeKind) {
      case ShapeKind.circle:
        return Container(
          decoration: BoxDecoration(
            color: fillColor,
            gradient: gradient,
            shape: BoxShape.circle,
            border: border,
          ),
        );
      case ShapeKind.rectangle:
        return Container(
          decoration: BoxDecoration(
            color: fillColor,
            gradient: gradient,
            border: border,
          ),
        );
      case ShapeKind.roundedCard:
        return Container(
          decoration: BoxDecoration(
            color: fillColor,
            gradient: gradient,
            borderRadius: BorderRadius.circular(layer.cornerRadius * scale),
            border: border,
          ),
        );
      case ShapeKind.pillBadge:
        return Container(
          decoration: BoxDecoration(
            color: fillColor,
            gradient: gradient,
            borderRadius: BorderRadius.circular(9999),
            border: border,
          ),
        );
    }
  }

  TextStyle _baseTextStyle(CanvasLayer layer, double scale) {
    final String? fontFamily =
        layer.fontFamily.trim().isEmpty ? null : layer.fontFamily.trim();
    return TextStyle(
      color: layer.fillColor,
      fontFamily: fontFamily,
      fontSize: (layer.fontSize * scale).clamp(6.0, 220.0),
      fontWeight: layer.fontWeight,
      fontStyle: layer.isItalic ? FontStyle.italic : FontStyle.normal,
      decoration:
          layer.isUnderline ? TextDecoration.underline : TextDecoration.none,
      decorationColor: layer.fillColor,
      height: layer.lineHeight,
      letterSpacing: layer.letterSpacing * scale,
    );
  }

  Widget _buildLiveTextNode(
    CanvasLayer layer,
    TextStyle style, {
    required bool isDecorativeSilhouette,
  }) {
    if (isDecorativeSilhouette) {
      return RichText(
        textAlign: layer.flutterTextAlign,
        softWrap: true,
        text: TextSpan(text: layer.text, style: style),
      );
    }
    return Text(
      layer.text,
      textAlign: layer.flutterTextAlign,
      softWrap: true,
      style: style,
    );
  }

  Widget _buildText(
    CanvasLayer layer,
    double scale,
    LayerTextEffect textEffect, {
    required bool isDecorativeSilhouette,
  }) {
    final Alignment alignment = switch (layer.textAlign) {
      LayerTextAlign.left => Alignment.topLeft,
      LayerTextAlign.center => Alignment.topCenter,
      LayerTextAlign.right => Alignment.topRight,
    };
    final TextStyle baseStyle = _baseTextStyle(layer, scale);
    final double intensity = textEffect.intensity.clamp(0.0, 1.0);

    switch (textEffect.style) {
      case TextEffectStyle.none:
        return Align(
          alignment: alignment,
          child: _buildLiveTextNode(
            layer,
            baseStyle,
            isDecorativeSilhouette: isDecorativeSilhouette,
          ),
        );

      case TextEffectStyle.lift:
        final TextStyle liftStyle = baseStyle.copyWith(
          shadows: <Shadow>[
            Shadow(
              color: const Color(0xFF111827).withValues(
                alpha: (0.45 * intensity).clamp(0.05, 0.85),
              ),
              offset: Offset(
                0.0,
                (textEffect.offset * 0.6 * scale).clamp(1.0, 24.0),
              ),
              blurRadius: ((8.0 + 18.0 * intensity) * scale).clamp(2.0, 42.0),
            ),
          ],
        );
        return Align(
          alignment: alignment,
          child: _buildLiveTextNode(
            layer,
            liftStyle,
            isDecorativeSilhouette: isDecorativeSilhouette,
          ),
        );

      case TextEffectStyle.hollow:
        final Paint strokePaint = Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = (textEffect.thickness * scale).clamp(0.5, 24.0)
          ..strokeJoin = StrokeJoin.round
          ..color = layer.fillColor;
        final TextStyle hollowStyle = TextStyle(
          foreground: strokePaint,
          fontFamily: baseStyle.fontFamily,
          fontSize: baseStyle.fontSize,
          fontWeight: baseStyle.fontWeight,
          fontStyle: baseStyle.fontStyle,
          decoration: baseStyle.decoration,
          decorationColor: baseStyle.decorationColor,
          height: baseStyle.height,
          letterSpacing: baseStyle.letterSpacing,
        );
        return Align(
          alignment: alignment,
          child: _buildLiveTextNode(
            layer,
            hollowStyle,
            isDecorativeSilhouette: isDecorativeSilhouette,
          ),
        );

      case TextEffectStyle.outline:
        final Paint outlinePaint = Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = (textEffect.thickness * 2.0 * scale).clamp(1.0, 32.0)
          ..strokeJoin = StrokeJoin.round
          ..color = textEffect.color;
        final TextStyle outlineStyle = TextStyle(
          foreground: outlinePaint,
          fontFamily: baseStyle.fontFamily,
          fontSize: baseStyle.fontSize,
          fontWeight: baseStyle.fontWeight,
          fontStyle: baseStyle.fontStyle,
          decoration: baseStyle.decoration,
          decorationColor: baseStyle.decorationColor,
          height: baseStyle.height,
          letterSpacing: baseStyle.letterSpacing,
        );
        return Align(
          alignment: alignment,
          child: Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              ExcludeSemantics(
                child: RichText(
                  textAlign: layer.flutterTextAlign,
                  softWrap: true,
                  text: TextSpan(text: layer.text, style: outlineStyle),
                ),
              ),
              _buildLiveTextNode(
                layer,
                baseStyle,
                isDecorativeSilhouette: isDecorativeSilhouette,
              ),
            ],
          ),
        );

      case TextEffectStyle.echo:
        final double step = (textEffect.offset * scale).clamp(1.0, 36.0);
        final TextStyle echoBackStyle = baseStyle.copyWith(
          color: textEffect.secondaryColor.withValues(
            alpha: (0.35 * intensity).clamp(0.08, 0.75),
          ),
        );
        final TextStyle echoMidStyle = baseStyle.copyWith(
          color: textEffect.color.withValues(
            alpha: (0.60 * intensity).clamp(0.15, 0.90),
          ),
        );
        return Align(
          alignment: alignment,
          child: Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              Transform.translate(
                offset: Offset(step * 2.0, step * 2.0),
                child: ExcludeSemantics(
                  child: RichText(
                    textAlign: layer.flutterTextAlign,
                    softWrap: true,
                    text: TextSpan(text: layer.text, style: echoBackStyle),
                  ),
                ),
              ),
              Transform.translate(
                offset: Offset(step, step),
                child: ExcludeSemantics(
                  child: RichText(
                    textAlign: layer.flutterTextAlign,
                    softWrap: true,
                    text: TextSpan(text: layer.text, style: echoMidStyle),
                  ),
                ),
              ),
              _buildLiveTextNode(
                layer,
                baseStyle,
                isDecorativeSilhouette: isDecorativeSilhouette,
              ),
            ],
          ),
        );

      case TextEffectStyle.neon:
        final TextStyle neonStyle = baseStyle.copyWith(
          shadows: <Shadow>[
            Shadow(
              color: textEffect.color.withValues(
                alpha: (0.90 * intensity).clamp(0.25, 1.0),
              ),
              blurRadius: ((6.0 + 10.0 * intensity) * scale).clamp(2.0, 30.0),
            ),
            Shadow(
              color: textEffect.secondaryColor.withValues(
                alpha: (0.70 * intensity).clamp(0.20, 0.95),
              ),
              blurRadius: ((16.0 + 22.0 * intensity) * scale).clamp(4.0, 56.0),
            ),
          ],
        );
        return Align(
          alignment: alignment,
          child: _buildLiveTextNode(
            layer,
            neonStyle,
            isDecorativeSilhouette: isDecorativeSilhouette,
          ),
        );

      case TextEffectStyle.background:
        final double padX = (12.0 * scale).clamp(4.0, 28.0);
        final double padY = (6.0 * scale).clamp(2.0, 18.0);
        final double radius =
            (textEffect.backgroundRadius * scale).clamp(0.0, 48.0);
        final double bgAlpha = (0.25 + 0.75 * intensity).clamp(0.15, 1.0);
        return Align(
          alignment: alignment,
          child: Container(
            key: isDecorativeSilhouette
                ? null
                : ValueKey<String>('text-bg-pill-${layer.id}'),
            padding: EdgeInsets.symmetric(horizontal: padX, vertical: padY),
            decoration: BoxDecoration(
              color: textEffect.color.withValues(alpha: bgAlpha),
              borderRadius: BorderRadius.circular(radius),
            ),
            child: _buildLiveTextNode(
              layer,
              baseStyle,
              isDecorativeSilhouette: isDecorativeSilhouette,
            ),
          ),
        );

      case TextEffectStyle.curve:
        final Widget curved = CustomPaint(
          key: isDecorativeSilhouette
              ? null
              : ValueKey<String>('curved-text-${layer.id}'),
          painter: _CurvedTextPainter(
            text: layer.text.replaceAll('\n', ' '),
            style: baseStyle,
            curveAmount: textEffect.curveAmount.clamp(-1.0, 1.0),
            textDirection: TextDirection.ltr,
          ),
          size: Size(layer.width * scale, layer.height * scale),
        );
        if (isDecorativeSilhouette) {
          return curved;
        }
        return Semantics(
          label: layer.text,
          child: curved,
        );
    }
  }

  Widget _buildImage(CanvasLayer layer) {
    Uint8List? bytes = layer.imageBytes;
    if (bytes == null && layer.imagePngBase64 != null) {
      final String key = layer.imagePngBase64!;
      bytes = _decodedImageCache[key];
      if (bytes == null) {
        try {
          final Uint8List decoded = base64Decode(key);
          if (decoded.isNotEmpty) {
            _decodedImageCache[key] = decoded;
            bytes = decoded;
          }
        } catch (_) {
          bytes = null;
        }
      }
    }

    if (bytes == null || bytes.isEmpty) {
      return Container(
        decoration: BoxDecoration(
          color: PeelColors.studioBackdrop,
          border: Border.all(color: PeelColors.borderStrong),
        ),
        child: const Center(
          child: Icon(
            Icons.broken_image_outlined,
            color: PeelColors.mutedSlate,
          ),
        ),
      );
    }

    final Widget imageWidget = Image.memory(
      bytes,
      fit: BoxFit.fill,
      gaplessPlayback: true,
      filterQuality: FilterQuality.medium,
      errorBuilder: (
        BuildContext context,
        Object error,
        StackTrace? stackTrace,
      ) {
        return Container(
          decoration: BoxDecoration(
            color: PeelColors.studioBackdrop,
            border: Border.all(color: PeelColors.borderStrong),
          ),
          child: const Center(
            child: Icon(
              Icons.broken_image_outlined,
              color: PeelColors.mutedSlate,
            ),
          ),
        );
      },
    );

    if (!layer.hasCrop) {
      return imageWidget;
    }

    final double cropLeft = layer.cropLeft.clamp(0.0, 0.95);
    final double cropTop = layer.cropTop.clamp(0.0, 0.95);
    final double cropRight = layer.cropRight.clamp(0.0, 0.95);
    final double cropBottom = layer.cropBottom.clamp(0.0, 0.95);
    final double visibleWidth = (1.0 - cropLeft - cropRight).clamp(0.05, 1.0);
    final double visibleHeight = (1.0 - cropTop - cropBottom).clamp(0.05, 1.0);
    final double horizCrop = cropLeft + cropRight;
    final double vertCrop = cropTop + cropBottom;
    final double alignX = horizCrop > 0.0
        ? ((cropLeft - cropRight) / horizCrop).clamp(-1.0, 1.0)
        : 0.0;
    final double alignY = vertCrop > 0.0
        ? ((cropTop - cropBottom) / vertCrop).clamp(-1.0, 1.0)
        : 0.0;

    return ClipRect(
      child: FractionallySizedBox(
        alignment: Alignment(alignX, alignY),
        widthFactor: 1.0 / visibleWidth,
        heightFactor: 1.0 / visibleHeight,
        child: imageWidget,
      ),
    );
  }

  Widget _buildSelectionOverlay(
    PeelPalette p,
    CanvasLayer layer,
    double scale, {
    required bool showHandles,
    required bool isPrimary,
  }) {
    final double left = layer.x * scale;
    final double top = layer.y * scale;
    final double width = layer.width * scale;
    final double height = layer.height * scale;

    return Positioned(
      left: left,
      top: top,
      child: Transform.rotate(
        angle: layer.rotation * math.pi / 180.0,
        child: SizedBox(
          width: width,
          height: height,
          child: Stack(
            clipBehavior: Clip.none,
            children: <Widget>[
              // Studio Indigo selection bounding box
              IgnorePointer(
                child: Container(
                  key: ValueKey<String>('selection-outline-${layer.id}'),
                  decoration: BoxDecoration(
                    border: Border.all(
                      color: layer.locked ? p.mutedSlate : p.studioIndigo,
                      width: isPrimary ? 2.0 : 1.5,
                    ),
                  ),
                ),
              ),
              if (showHandles && !layer.locked) ...<Widget>[
                // Bottom-right touch-friendly resize handle (44x44 hit target)
                Positioned(
                  right: -22,
                  bottom: -22,
                  child: Semantics(
                    label: 'Resize ${layer.name}',
                    child: GestureDetector(
                      key: ValueKey<String>('resize-handle-${layer.id}'),
                      behavior: HitTestBehavior.opaque,
                      onPanStart: (_) {
                        _beginTransform();
                        _resizeStartWidth = layer.width;
                        _resizeStartHeight = layer.height;
                        _resizeAccumDx = 0;
                        _resizeAccumDy = 0;
                      },
                      onPanUpdate: (DragUpdateDetails details) {
                        _resizeAccumDx += details.delta.dx / scale;
                        _resizeAccumDy += details.delta.dy / scale;
                        widget.onResizeLayer(
                          layer.id,
                          _resizeStartWidth + _resizeAccumDx,
                          _resizeStartHeight + _resizeAccumDy,
                        );
                      },
                      onPanEnd: (_) => _endTransform(),
                      onPanCancel: _endTransform,
                      child: SizedBox(
                        width: 44,
                        height: 44,
                        child: Center(
                          child: Container(
                            width: 16,
                            height: 16,
                            decoration: BoxDecoration(
                              color: p.studioSurface,
                              border: Border.all(
                                color: p.studioIndigo,
                                width: 2.5,
                              ),
                              borderRadius: BorderRadius.circular(4),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                // Top-center touch-friendly rotate handle (44x44 hit target)
                Positioned(
                  left: (width / 2) - 22,
                  top: -40,
                  child: Semantics(
                    label: 'Rotate ${layer.name}',
                    child: GestureDetector(
                      key: ValueKey<String>('rotate-handle-${layer.id}'),
                      behavior: HitTestBehavior.opaque,
                      onPanStart: (_) {
                        _beginTransform();
                        _rotateStartDegrees = layer.rotation;
                        _rotateAccumDx = 0;
                      },
                      onPanUpdate: (DragUpdateDetails details) {
                        _rotateAccumDx += details.delta.dx;
                        widget.onRotateLayer(
                          layer.id,
                          _rotateStartDegrees + (_rotateAccumDx * 0.7),
                        );
                      },
                      onPanEnd: (_) => _endTransform(),
                      onPanCancel: _endTransform,
                      child: SizedBox(
                        width: 44,
                        height: 44,
                        child: Center(
                          child: Container(
                            width: 24,
                            height: 24,
                            decoration: BoxDecoration(
                              color: p.studioIndigo,
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: p.studioSurface,
                                width: 2,
                              ),
                            ),
                            child: Icon(
                              Icons.rotate_right,
                              size: 14,
                              color: p.onStudioIndigo,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// Single-pass per-layer blend-mode compositing widget using `Canvas.saveLayer`
/// with `Paint` color/image filters for color matrix, blur, alpha-masked
/// vignette, drop shadow, and glow.
///
/// Instantiated ONLY when `effects.blendMode != LayerBlendMode.normal`.
class _BlendModeLayer extends SingleChildRenderObjectWidget {
  const _BlendModeLayer({
    super.key,
    required this.blendMode,
    this.opacity = 1.0,
    this.colorMatrix,
    this.blurSigma = 0.0,
    this.vignette = 0.0,
    this.shadow = LayerShadow.none,
    this.glow = LayerGlow.none,
    this.scale = 1.0,
    required super.child,
  });

  final BlendMode blendMode;
  final double opacity;
  final List<double>? colorMatrix;
  final double blurSigma;
  final double vignette;
  final LayerShadow shadow;
  final LayerGlow glow;
  final double scale;

  @override
  RenderObject createRenderObject(BuildContext context) {
    return _RenderBlendModeLayer(
      blendMode: blendMode,
      opacity: opacity,
      colorMatrix: colorMatrix,
      blurSigma: blurSigma,
      vignette: vignette,
      shadow: shadow,
      glow: glow,
      scale: scale,
    );
  }

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderBlendModeLayer renderObject,
  ) {
    renderObject.updateEffects(
      blendMode: blendMode,
      opacity: opacity,
      colorMatrix: colorMatrix,
      blurSigma: blurSigma,
      vignette: vignette,
      shadow: shadow,
      glow: glow,
      scale: scale,
    );
  }
}

class _RenderBlendModeLayer extends RenderProxyBox {
  _RenderBlendModeLayer({
    required BlendMode blendMode,
    required double opacity,
    required List<double>? colorMatrix,
    required double blurSigma,
    required double vignette,
    required LayerShadow shadow,
    required LayerGlow glow,
    required double scale,
  })  : _blendMode = blendMode,
        _opacity = opacity.clamp(0.0, 1.0),
        _colorMatrix = colorMatrix,
        _blurSigma = blurSigma,
        _vignette = vignette.clamp(0.0, 1.0),
        _shadow = shadow,
        _glow = glow,
        _scale = scale;

  BlendMode _blendMode;
  double _opacity;
  List<double>? _colorMatrix;
  double _blurSigma;
  double _vignette;
  LayerShadow _shadow;
  LayerGlow _glow;
  double _scale;

  static bool _matricesEqual(List<double>? a, List<double>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null || a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  void updateEffects({
    required BlendMode blendMode,
    required double opacity,
    required List<double>? colorMatrix,
    required double blurSigma,
    required double vignette,
    required LayerShadow shadow,
    required LayerGlow glow,
    required double scale,
  }) {
    final double clampedOpacity = opacity.clamp(0.0, 1.0);
    final double clampedVignette = vignette.clamp(0.0, 1.0);
    if (_blendMode == blendMode &&
        _opacity == clampedOpacity &&
        _matricesEqual(_colorMatrix, colorMatrix) &&
        _blurSigma == blurSigma &&
        _vignette == clampedVignette &&
        _shadow == shadow &&
        _glow == glow &&
        _scale == scale) {
      return;
    }
    _blendMode = blendMode;
    _opacity = clampedOpacity;
    _colorMatrix = colorMatrix;
    _blurSigma = blurSigma;
    _vignette = clampedVignette;
    _shadow = shadow;
    _glow = glow;
    _scale = scale;
    markNeedsPaint();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child == null) return;

    // Guard unusual compositing children so saveLayer/restore can never be unbalanced.
    if (child!.needsCompositing) {
      if (_opacity < 0.999) {
        context.pushOpacity(
          offset,
          (_opacity * 255.0).round().clamp(0, 255),
          (PaintingContext innerContext, Offset innerOffset) {
            innerContext.paintChild(child!, innerOffset);
          },
        );
      } else {
        context.paintChild(child!, offset);
      }
      return;
    }

    final Canvas canvas = context.canvas;
    final Rect layerBounds = offset & size;

    final bool hasShadow = _shadow.enabled && _shadow.opacity > 0.001;
    final bool hasGlow = _glow.enabled && _glow.opacity > 0.001;
    final double shadowSigma =
        hasShadow ? (_shadow.blur * _scale * 0.5).clamp(0.0, 60.0) : 0.0;
    final double glowSigma = hasGlow
        ? ((_glow.blur + _glow.spread) * _scale * 0.5).clamp(0.0, 60.0)
        : 0.0;
    final double maxBlur =
        math.max(_blurSigma, math.max(shadowSigma, glowSigma));
    final double maxOffset = hasShadow
        ? math.max(_shadow.offsetX.abs(), _shadow.offsetY.abs()) * _scale
        : 0.0;
    final double spreadPx = hasGlow ? _glow.spread * _scale : 0.0;
    final double pad = (maxBlur * 3.0) + maxOffset + spreadPx + 16.0;
    final Rect expandedBounds = layerBounds.inflate(pad);

    final Paint outerPaint = Paint()
      ..blendMode = _blendMode
      ..color = Color.fromRGBO(0, 0, 0, _opacity);
    canvas.saveLayer(expandedBounds, outerPaint);
    try {
      // 1. Alpha-aware Glow behind main content
      if (hasGlow) {
        final Color glowColor =
            _glow.color.withValues(alpha: _glow.opacity.clamp(0.0, 1.0));
        final Paint glowPaint = Paint()
          ..colorFilter = ColorFilter.mode(glowColor, BlendMode.srcIn);
        if (glowSigma > 0.05) {
          glowPaint.imageFilter = ui.ImageFilter.blur(
            sigmaX: glowSigma,
            sigmaY: glowSigma,
          );
        }
        final double maxDim = math.max(math.max(size.width, size.height), 1.0);
        final double spreadScale = _glow.spread > 0.001
            ? (1.0 + ((spreadPx * 2.0) / maxDim)).clamp(1.0, 1.35)
            : 1.0;

        canvas.saveLayer(expandedBounds, glowPaint);
        try {
          if (spreadScale > 1.001) {
            final Offset center = layerBounds.center;
            canvas.save();
            try {
              canvas.translate(center.dx, center.dy);
              canvas.scale(spreadScale, spreadScale);
              canvas.translate(-center.dx, -center.dy);
              context.paintChild(child!, offset);
            } finally {
              canvas.restore();
            }
          } else {
            context.paintChild(child!, offset);
          }
        } finally {
          canvas.restore();
        }
      }

      // 2. Alpha-aware Drop Shadow behind main content
      if (hasShadow) {
        final Color shadowColor =
            _shadow.color.withValues(alpha: _shadow.opacity.clamp(0.0, 1.0));
        final Paint shadowPaint = Paint()
          ..colorFilter = ColorFilter.mode(shadowColor, BlendMode.srcIn);
        if (shadowSigma > 0.05) {
          shadowPaint.imageFilter = ui.ImageFilter.blur(
            sigmaX: shadowSigma,
            sigmaY: shadowSigma,
          );
        }
        final double dx = _shadow.offsetX * _scale;
        final double dy = _shadow.offsetY * _scale;

        canvas.saveLayer(expandedBounds, shadowPaint);
        try {
          canvas.save();
          try {
            canvas.translate(dx, dy);
            context.paintChild(child!, offset);
          } finally {
            canvas.restore();
          }
        } finally {
          canvas.restore();
        }
      }

      // 3. Main content (color matrix, blur, and alpha-masked vignette)
      final bool hasColorMatrix =
          _colorMatrix != null && _colorMatrix!.length == 20;
      final bool hasBlur = _blurSigma > 0.05;
      final bool hasVignette = _vignette > 0.001;

      void paintFilteredContent() {
        if (hasColorMatrix || hasBlur) {
          final Paint contentPaint = Paint();
          if (hasColorMatrix) {
            contentPaint.colorFilter = ColorFilter.matrix(_colorMatrix!);
          }
          if (hasBlur) {
            contentPaint.imageFilter = ui.ImageFilter.blur(
              sigmaX: _blurSigma,
              sigmaY: _blurSigma,
            );
          }
          canvas.saveLayer(expandedBounds, contentPaint);
          try {
            context.paintChild(child!, offset);
          } finally {
            canvas.restore();
          }
        } else {
          context.paintChild(child!, offset);
        }
      }

      if (hasVignette) {
        canvas.saveLayer(expandedBounds, Paint());
        try {
          paintFilteredContent();
          final double edgeAlpha = (_vignette * 0.72).clamp(0.0, 0.85);
          final Paint vignettePaint = Paint()
            ..blendMode = BlendMode.srcATop
            ..shader = RadialGradient(
              center: Alignment.center,
              radius: 0.65,
              colors: <Color>[
                const Color(0x00000000),
                const Color(0xFF000000).withValues(alpha: edgeAlpha),
              ],
              stops: const <double>[0.38, 1.0],
            ).createShader(layerBounds);
          canvas.drawRect(layerBounds, vignettePaint);
        } finally {
          canvas.restore();
        }
      } else {
        paintFilteredContent();
      }
    } finally {
      canvas.restore();
    }
  }
}

/// Paints live text characters along a smooth circular arc using [TextPainter].
class _CurvedTextPainter extends CustomPainter {
  const _CurvedTextPainter({
    required this.text,
    required this.style,
    required this.curveAmount,
    required this.textDirection,
  });

  final String text;
  final TextStyle style;
  final double curveAmount;
  final TextDirection textDirection;

  @override
  void paint(Canvas canvas, Size size) {
    if (text.isEmpty || size.width <= 0 || size.height <= 0) return;

    final List<String> chars = text.runes
        .map((int rune) => String.fromCharCode(rune))
        .toList(growable: false);
    if (chars.isEmpty) return;

    final List<TextPainter> painters = <TextPainter>[];
    double totalWidth = 0.0;
    double maxCharHeight = 0.0;

    for (final String ch in chars) {
      final TextPainter tp = TextPainter(
        text: TextSpan(text: ch, style: style),
        textDirection: textDirection,
      )..layout();
      painters.add(tp);
      totalWidth += tp.width;
      if (tp.height > maxCharHeight) {
        maxCharHeight = tp.height;
      }
    }

    if (totalWidth <= 0.0) return;

    if (curveAmount.abs() < 0.01) {
      double cursorX = (size.width - totalWidth) / 2.0;
      final double topY = (size.height - maxCharHeight) / 2.0;
      for (final TextPainter tp in painters) {
        tp.paint(canvas, Offset(cursorX, topY));
        cursorX += tp.width;
      }
      return;
    }

    final double absCurve = curveAmount.abs().clamp(0.01, 1.0);
    final double sweepAngle = (absCurve * math.pi * 1.15).clamp(0.05, math.pi * 1.5);
    final double radius = math.max(totalWidth / sweepAngle, size.width * 0.25);
    final double sign = curveAmount >= 0.0 ? 1.0 : -1.0;

    final double centerX = size.width / 2.0;
    final double centerY = sign > 0
        ? (size.height / 2.0) + radius
        : (size.height / 2.0) - radius;

    final double totalArcAngle = totalWidth / radius;
    double currentAngle = -totalArcAngle / 2.0;

    for (final TextPainter tp in painters) {
      final double charHalfAngle = (tp.width / 2.0) / radius;
      final double midAngle = currentAngle + charHalfAngle;
      final double theta = sign > 0 ? (-math.pi / 2.0 + midAngle) : (math.pi / 2.0 - midAngle);

      final double px = centerX + radius * math.cos(theta);
      final double py = centerY + radius * math.sin(theta);

      canvas.save();
      canvas.translate(px, py);
      canvas.rotate(sign > 0 ? midAngle : -midAngle);
      tp.paint(canvas, Offset(-tp.width / 2.0, -tp.height / 2.0));
      canvas.restore();

      currentAngle += tp.width / radius;
    }
  }

  @override
  bool shouldRepaint(covariant _CurvedTextPainter oldDelegate) {
    return oldDelegate.text != text ||
        oldDelegate.style != style ||
        oldDelegate.curveAmount != curveAmount ||
        oldDelegate.textDirection != textDirection;
  }
}
