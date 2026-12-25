import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../models/layer_effects.dart';
import '../models/layer_model.dart';
import '../models/project_model.dart';
import '../theme/peel_theme.dart';

/// Pure Dart standalone SVG exporter for [StudioProject].
///
/// Guarantees:
/// - Produces valid standalone `<svg>` with `style="isolation: isolate"` and
///   `<g id="...">` per visible layer.
/// - Preserves live `<text>` nodes (`<tspan>` per line or `<textPath>` for
///   curved text) for downstream editors.
/// - Exports nondestructive per-layer effects (`<feColorMatrix>`,
///   `<feGaussianBlur>`, `<feDropShadow>`, `<linearGradient>`,
///   `<radialGradient>`, `mix-blend-mode`, and all 7 live text effects).
/// - Exports opacity, flip H/V, rotation, typography, group metadata, and
///   nondestructive image `<clipPath>` definitions with zero selection chrome.
/// - Strictly escapes all XML text content and attribute values to prevent XSS/injection.
class SvgExporter {
  const SvgExporter();

  static final RegExp _safeBase64Pattern = RegExp(r'^[A-Za-z0-9+/]*={0,2}$');

  /// Escapes XML special characters for safe attribute and text serialization.
  static String escapeXml(String raw) {
    return raw
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;')
        .replaceAll("'", '&apos;');
  }

  /// Sanitizes a layer ID so it is a safe XML `id` token.
  static String sanitizeId(String raw) {
    final String cleaned = raw
        .replaceAll(RegExp(r'[^A-Za-z0-9_\-]'), '-')
        .replaceAll(RegExp(r'-+'), '-');
    if (cleaned.isEmpty || RegExp(r'^[0-9\-]').hasMatch(cleaned)) {
      return 'layer-$cleaned';
    }
    return cleaned;
  }

  String? _validatedBase64(String? raw) {
    if (raw == null) return null;
    final String cleaned = raw.replaceAll(RegExp(r'\s+'), '');
    if (cleaned.isEmpty ||
        cleaned.length % 4 != 0 ||
        !_safeBase64Pattern.hasMatch(cleaned)) {
      return null;
    }
    return cleaned;
  }

  String _allocateDefId(String prefix, String layerId, Set<String> usedIds) {
    final String base = '$prefix-${sanitizeId(layerId)}';
    String candidate = base;
    int suffix = 2;
    while (usedIds.contains(candidate)) {
      candidate = '$base-$suffix';
      suffix++;
    }
    usedIds.add(candidate);
    return candidate;
  }

  String exportProject(StudioProject project) {
    final StringBuffer buffer = StringBuffer();
    final int w = project.width;
    final int h = project.height;
    final String safeTitle = escapeXml(project.title);
    final String bgHex = colorToHex(project.backgroundColor);

    buffer.writeln('<?xml version="1.0" encoding="UTF-8"?>');
    buffer.writeln(
      '<svg xmlns="http://www.w3.org/2000/svg" '
      'viewBox="0 0 $w $h" width="$w" height="$h" '
      'style="isolation: isolate" '
      'role="img" aria-label="$safeTitle">',
    );
    buffer.writeln('  <title>$safeTitle</title>');

    // Collect <defs> entries across all visible layers.
    final Set<String> usedDefIds = <String>{};
    final Map<String, String> cropClipIds = <String, String>{};
    final Map<String, String> filterIds = <String, String>{};
    final Map<String, String> shapeGradientIds = <String, String>{};
    final Map<String, String> curvePathIds = <String, String>{};
    final List<String> defEntries = <String>[];

    for (final CanvasLayer layer in project.layers) {
      if (!layer.visible) continue;
      final LayerEffects effects = layer.effects;

      // 1. Nondestructive image crop clipPath
      if (layer.type == LayerType.image &&
          layer.hasCrop &&
          _validatedBase64(layer.imagePngBase64) != null) {
        final String clipId = _allocateDefId('crop', layer.id, usedDefIds);
        cropClipIds[layer.id] = clipId;
        defEntries.add(
          '    <clipPath id="$clipId">\n'
          '      <rect x="${_fmt(layer.x)}" y="${_fmt(layer.y)}" '
          'width="${_fmt(layer.width)}" height="${_fmt(layer.height)}" />\n'
          '    </clipPath>',
        );
      }

      // 2. Shape linear gradient fill
      if (layer.type == LayerType.shape && effects.shapeGradient.enabled) {
        final String gradId = _allocateDefId('grad', layer.id, usedDefIds);
        shapeGradientIds[layer.id] = gradId;
        defEntries.add(
          _buildShapeGradientDef(gradId, effects.shapeGradient),
        );
      }

      // 3. Alpha-masked vignette radial gradient + defs source rect (composited via feComposite atop)
      String? vignetteRectId;
      if (effects.adjustments.vignette > 0.001) {
        final String vigId = _allocateDefId('vignette', layer.id, usedDefIds);
        vignetteRectId = _allocateDefId('vignette-rect', layer.id, usedDefIds);
        final double edgeAlpha =
            (effects.adjustments.vignette.clamp(0.0, 1.0) * 0.72)
                .clamp(0.0, 0.85);
        defEntries.add(
          '    <radialGradient id="$vigId" cx="50%" cy="50%" r="65%">\n'
          '      <stop offset="38%" stop-color="#000000" stop-opacity="0" />\n'
          '      <stop offset="100%" stop-color="#000000" stop-opacity="${_fmt(edgeAlpha)}" />\n'
          '    </radialGradient>\n'
          '    <rect id="$vignetteRectId" x="${_fmt(layer.x)}" y="${_fmt(layer.y)}" '
          'width="${_fmt(layer.width)}" height="${_fmt(layer.height)}" '
          'fill="url(#$vigId)" />',
        );
      }

      // 4. Curved text path
      if (layer.type == LayerType.text &&
          effects.textEffect.style == TextEffectStyle.curve) {
        final String pathId = _allocateDefId('curve', layer.id, usedDefIds);
        curvePathIds[layer.id] = pathId;
        defEntries.add(_buildCurvePathDef(pathId, layer, effects.textEffect));
      }

      // 5. Layer filter (<feColorMatrix>, <feGaussianBlur>, alpha-masked vignette, <feDropShadow>)
      final String? filterPrimitives = _buildFilterPrimitives(
        layer,
        effects,
        vignetteRectId: vignetteRectId,
      );
      if (filterPrimitives != null) {
        final String filterId = _allocateDefId('fx', layer.id, usedDefIds);
        filterIds[layer.id] = filterId;
        defEntries.add(
          '    <filter id="$filterId" x="-30%" y="-30%" width="160%" height="160%">\n'
          '$filterPrimitives'
          '    </filter>',
        );
      }
    }

    if (defEntries.isNotEmpty) {
      buffer.writeln('  <defs>');
      for (final String entry in defEntries) {
        buffer.writeln(entry);
      }
      buffer.writeln('  </defs>');
    }

    buffer.writeln(
      '  <rect id="canvas-background" x="0" y="0" width="$w" height="$h" fill="$bgHex" />',
    );

    for (final CanvasLayer layer in project.layers) {
      if (!layer.visible) continue;
      _writeLayer(
        buffer,
        layer,
        cropClipId: cropClipIds[layer.id],
        filterId: filterIds[layer.id],
        shapeGradientId: shapeGradientIds[layer.id],
        curvePathId: curvePathIds[layer.id],
      );
    }

    buffer.writeln('</svg>');
    return buffer.toString();
  }

  String _buildShapeGradientDef(String gradId, ShapeGradientFill gradient) {
    final double rad = (gradient.angleDegrees - 90.0) * math.pi / 180.0;
    final double dx = math.cos(rad);
    final double dy = math.sin(rad);
    final double x1 = (0.5 - dx * 0.5) * 100.0;
    final double y1 = (0.5 - dy * 0.5) * 100.0;
    final double x2 = (0.5 + dx * 0.5) * 100.0;
    final double y2 = (0.5 + dy * 0.5) * 100.0;

    return '    <linearGradient id="$gradId" '
        'x1="${_fmt(x1)}%" y1="${_fmt(y1)}%" '
        'x2="${_fmt(x2)}%" y2="${_fmt(y2)}%">\n'
        '      <stop offset="0%" stop-color="${colorToHex(gradient.startColor)}" />\n'
        '      <stop offset="100%" stop-color="${colorToHex(gradient.endColor)}" />\n'
        '    </linearGradient>';
  }

  String _buildCurvePathDef(
    String pathId,
    CanvasLayer layer,
    LayerTextEffect textEffect,
  ) {
    final double x1 = layer.x;
    final double x2 = layer.x + layer.width;
    final double cx = layer.x + (layer.width / 2.0);
    final double baseY = layer.y + (layer.height / 2.0);
    final double bend =
        textEffect.curveAmount.clamp(-1.0, 1.0) * (layer.height * 0.65);
    final double controlY = baseY - bend;
    final double endY = baseY + (bend * 0.25);
    return '    <path id="$pathId" '
        'd="M ${_fmt(x1)} ${_fmt(endY)} Q ${_fmt(cx)} ${_fmt(controlY)} ${_fmt(x2)} ${_fmt(endY)}" '
        'fill="none" />';
  }

  String? _buildFilterPrimitives(
    CanvasLayer layer,
    LayerEffects effects, {
    String? vignetteRectId,
  }) {
    final StringBuffer sb = StringBuffer();
    String currentIn = 'SourceGraphic';
    int step = 0;

    String nextResult(String label) {
      step++;
      return '${label}_$step';
    }

    if (effects.hasColorMatrix) {
      final List<double> matrix = EffectColorMatrix.composeForEffects(effects);
      if (!EffectColorMatrix.isIdentityMatrix(matrix)) {
        final String values =
            EffectColorMatrix.toSvgFeColorMatrixValues(matrix);
        final String res = nextResult('cm');
        sb.writeln(
          '      <feColorMatrix in="$currentIn" type="matrix" '
          'values="$values" result="$res" />',
        );
        currentIn = res;
      }
    }

    if (effects.adjustments.blur > 0.001) {
      final String res = nextResult('blur');
      sb.writeln(
        '      <feGaussianBlur in="$currentIn" '
        'stdDeviation="${_fmt(effects.adjustments.blur)}" result="$res" />',
      );
      currentIn = res;
    }

    if (vignetteRectId != null && effects.adjustments.vignette > 0.001) {
      final String vigImg = nextResult('vig_img');
      final String vigAtop = nextResult('vig_atop');
      sb.writeln(
        '      <feImage href="#$vignetteRectId" '
        'x="${_fmt(layer.x)}" y="${_fmt(layer.y)}" '
        'width="${_fmt(layer.width)}" height="${_fmt(layer.height)}" '
        'preserveAspectRatio="none" result="$vigImg" />',
      );
      sb.writeln(
        '      <feComposite in="$vigImg" in2="$currentIn" '
        'operator="atop" result="$vigAtop" />',
      );
      currentIn = vigAtop;
    }

    if (effects.glow.enabled && effects.glow.opacity > 0.001) {
      final double stdDev =
          ((effects.glow.blur + effects.glow.spread) * 0.5).clamp(0.5, 60.0);
      final String res = nextResult('glow');
      sb.writeln(
        '      <feDropShadow in="$currentIn" dx="0" dy="0" '
        'stdDeviation="${_fmt(stdDev)}" '
        'flood-color="${colorToHex(effects.glow.color)}" '
        'flood-opacity="${_fmt(effects.glow.opacity.clamp(0.0, 1.0))}" '
        'result="$res" />',
      );
      currentIn = res;
    }

    if (effects.shadow.enabled && effects.shadow.opacity > 0.001) {
      final double stdDev = (effects.shadow.blur * 0.5).clamp(0.0, 60.0);
      final String res = nextResult('shadow');
      sb.writeln(
        '      <feDropShadow in="$currentIn" '
        'dx="${_fmt(effects.shadow.offsetX)}" '
        'dy="${_fmt(effects.shadow.offsetY)}" '
        'stdDeviation="${_fmt(stdDev)}" '
        'flood-color="${colorToHex(effects.shadow.color)}" '
        'flood-opacity="${_fmt(effects.shadow.opacity.clamp(0.0, 1.0))}" '
        'result="$res" />',
      );
      currentIn = res;
    }

    if (layer.type == LayerType.text) {
      final LayerTextEffect textFx = effects.textEffect;
      final double intensity = textFx.intensity.clamp(0.0, 1.0);
      if (textFx.style == TextEffectStyle.lift) {
        final double dy = (textFx.offset * 0.6).clamp(1.0, 24.0);
        final double stdDev = (4.0 + 9.0 * intensity).clamp(1.0, 24.0);
        final double alpha = (0.45 * intensity).clamp(0.05, 0.85);
        final String res = nextResult('lift');
        sb.writeln(
          '      <feDropShadow in="$currentIn" dx="0" dy="${_fmt(dy)}" '
          'stdDeviation="${_fmt(stdDev)}" flood-color="#111827" '
          'flood-opacity="${_fmt(alpha)}" result="$res" />',
        );
        currentIn = res;
      } else if (textFx.style == TextEffectStyle.neon) {
        final double innerStd = (3.0 + 5.0 * intensity).clamp(1.0, 18.0);
        final double outerStd = (8.0 + 11.0 * intensity).clamp(2.0, 32.0);
        final double innerAlpha = (0.90 * intensity).clamp(0.25, 1.0);
        final double outerAlpha = (0.70 * intensity).clamp(0.20, 0.95);
        final String res1 = nextResult('neon_in');
        sb.writeln(
          '      <feDropShadow in="$currentIn" dx="0" dy="0" '
          'stdDeviation="${_fmt(innerStd)}" '
          'flood-color="${colorToHex(textFx.color)}" '
          'flood-opacity="${_fmt(innerAlpha)}" result="$res1" />',
        );
        final String res2 = nextResult('neon_out');
        sb.writeln(
          '      <feDropShadow in="$res1" dx="0" dy="0" '
          'stdDeviation="${_fmt(outerStd)}" '
          'flood-color="${colorToHex(textFx.secondaryColor)}" '
          'flood-opacity="${_fmt(outerAlpha)}" result="$res2" />',
        );
        currentIn = res2;
      }
    }

    return step > 0 ? sb.toString() : null;
  }

  void _writeLayer(
    StringBuffer buffer,
    CanvasLayer layer, {
    String? cropClipId,
    String? filterId,
    String? shapeGradientId,
    String? curvePathId,
  }) {
    final String safeId = sanitizeId(layer.id);
    final String safeName = escapeXml(layer.name);
    final double cx = layer.x + (layer.width / 2.0);
    final double cy = layer.y + (layer.height / 2.0);

    final List<String> groupAttrs = <String>[
      'id="$safeId"',
      'data-layer-name="$safeName"',
    ];
    final String? groupId = layer.groupId;
    if (groupId != null && groupId.isNotEmpty) {
      groupAttrs.add('data-group-id="${escapeXml(groupId)}"');
    }
    if (layer.opacity < 0.999) {
      groupAttrs.add('opacity="${_fmt(layer.opacity.clamp(0.0, 1.0))}"');
    }
    if (layer.effects.blendMode != LayerBlendMode.normal) {
      groupAttrs.add(
        'style="mix-blend-mode: ${layer.effects.blendMode.svgBlendMode}"',
      );
    }
    if (filterId != null) {
      groupAttrs.add('filter="url(#$filterId)"');
    }

    final List<String> transforms = <String>[];
    if (layer.rotation.abs() > 0.001) {
      transforms.add('rotate(${_fmt(layer.rotation)} ${_fmt(cx)} ${_fmt(cy)})');
    }
    if (layer.flipHorizontal || layer.flipVertical) {
      final int sx = layer.flipHorizontal ? -1 : 1;
      final int sy = layer.flipVertical ? -1 : 1;
      transforms.add(
        'translate(${_fmt(cx)} ${_fmt(cy)}) scale($sx, $sy) translate(${_fmt(-cx)} ${_fmt(-cy)})',
      );
    }
    if (transforms.isNotEmpty) {
      groupAttrs.add('transform="${transforms.join(' ')}"');
    }

    buffer.writeln('  <g ${groupAttrs.join(' ')}>');

    switch (layer.type) {
      case LayerType.shape:
        _writeShape(
          buffer,
          layer,
          shapeGradientId: shapeGradientId,
        );
      case LayerType.text:
        _writeText(
          buffer,
          layer,
          curvePathId: curvePathId,
        );
      case LayerType.image:
        _writeImage(
          buffer,
          layer,
          cropClipId: cropClipId,
        );
    }

    buffer.writeln('  </g>');
  }

  void _writeShape(
    StringBuffer buffer,
    CanvasLayer layer, {
    String? shapeGradientId,
  }) {
    final String fillAttr = shapeGradientId != null
        ? 'url(#$shapeGradientId)'
        : colorToHex(layer.fillColor);
    final String strokeAttrs = layer.strokeWidth > 0
        ? ' stroke="${colorToHex(layer.strokeColor)}" stroke-width="${_fmt(layer.strokeWidth)}"'
        : '';

    _writeShapePrimitive(buffer, layer, fillAttr, strokeAttrs);
  }

  void _writeShapePrimitive(
    StringBuffer buffer,
    CanvasLayer layer,
    String fillValue,
    String strokeAttrs,
  ) {
    switch (layer.shapeKind) {
      case ShapeKind.circle:
        final double cx = layer.x + (layer.width / 2.0);
        final double cy = layer.y + (layer.height / 2.0);
        final double rx = layer.width / 2.0;
        final double ry = layer.height / 2.0;
        buffer.writeln(
          '    <ellipse cx="${_fmt(cx)}" cy="${_fmt(cy)}" '
          'rx="${_fmt(rx)}" ry="${_fmt(ry)}" fill="$fillValue"$strokeAttrs />',
        );
      case ShapeKind.rectangle:
        buffer.writeln(
          '    <rect x="${_fmt(layer.x)}" y="${_fmt(layer.y)}" '
          'width="${_fmt(layer.width)}" height="${_fmt(layer.height)}" '
          'fill="$fillValue"$strokeAttrs />',
        );
      case ShapeKind.roundedCard:
        final double rx = layer.cornerRadius.clamp(
          0.0,
          (layer.width < layer.height ? layer.width : layer.height) / 2.0,
        );
        buffer.writeln(
          '    <rect x="${_fmt(layer.x)}" y="${_fmt(layer.y)}" '
          'width="${_fmt(layer.width)}" height="${_fmt(layer.height)}" '
          'rx="${_fmt(rx)}" fill="$fillValue"$strokeAttrs />',
        );
      case ShapeKind.pillBadge:
        final double rx =
            (layer.width < layer.height ? layer.width : layer.height) / 2.0;
        buffer.writeln(
          '    <rect x="${_fmt(layer.x)}" y="${_fmt(layer.y)}" '
          'width="${_fmt(layer.width)}" height="${_fmt(layer.height)}" '
          'rx="${_fmt(rx)}" fill="$fillValue"$strokeAttrs />',
        );
    }
  }

  void _writeText(
    StringBuffer buffer,
    CanvasLayer layer, {
    String? curvePathId,
  }) {
    final LayerTextEffect textFx = layer.effects.textEffect;
    final double intensity = textFx.intensity.clamp(0.0, 1.0);
    final String fillHex = colorToHex(layer.fillColor);
    final int weight = _fontWeightValue(layer.fontWeight);
    final String anchor;
    final double anchorX;

    switch (layer.textAlign) {
      case LayerTextAlign.left:
        anchor = 'start';
        anchorX = layer.x;
      case LayerTextAlign.center:
        anchor = 'middle';
        anchorX = layer.x + (layer.width / 2.0);
      case LayerTextAlign.right:
        anchor = 'end';
        anchorX = layer.x + layer.width;
    }

    final String rawFamily =
        layer.fontFamily.trim().isEmpty ? 'Inter' : layer.fontFamily.trim();
    final String safeFontFamily = escapeXml(rawFamily);
    final List<String> lines = layer.text.split('\n');
    final double effectiveLineHeight =
        layer.fontSize * (layer.lineHeight > 0.0 ? layer.lineHeight : 1.2);
    final double firstBaselineY = layer.y + layer.fontSize;

    // 1. Highlight pill background behind live text
    if (textFx.style == TextEffectStyle.background) {
      final double bgAlpha = (0.25 + 0.75 * intensity).clamp(0.15, 1.0);
      buffer.writeln(
        '    <rect x="${_fmt(layer.x)}" y="${_fmt(layer.y)}" '
        'width="${_fmt(layer.width)}" height="${_fmt(layer.height)}" '
        'rx="${_fmt(textFx.backgroundRadius)}" '
        'fill="${colorToHex(textFx.color)}" '
        'fill-opacity="${_fmt(bgAlpha)}" />',
      );
    }

    // 2. Curved live text via <textPath>
    if (textFx.style == TextEffectStyle.curve && curvePathId != null) {
      final List<String> curveAttrs = <String>[
        'fill="$fillHex"',
        'font-family="$safeFontFamily, system-ui, sans-serif"',
        'font-size="${_fmt(layer.fontSize)}"',
        'font-weight="$weight"',
        if (layer.isItalic) 'font-style="italic"',
        if (layer.isUnderline) 'text-decoration="underline"',
        if (layer.letterSpacing.abs() > 0.001)
          'letter-spacing="${_fmt(layer.letterSpacing)}"',
      ];
      final String escapedInline = escapeXml(layer.text.replaceAll('\n', ' '));
      buffer.writeln('    <text ${curveAttrs.join(' ')}>');
      buffer.writeln(
        '      <textPath href="#$curvePathId" startOffset="50%" '
        'text-anchor="middle">$escapedInline</textPath>',
      );
      buffer.writeln('    </text>');
      return;
    }

    // 3. Echo offset copies behind primary live text
    if (textFx.style == TextEffectStyle.echo) {
      final double step = textFx.offset.clamp(1.0, 30.0);
      _writeTextElement(
        buffer,
        lines: lines,
        anchorX: anchorX + (step * 2.0),
        firstBaselineY: firstBaselineY + (step * 2.0),
        effectiveLineHeight: effectiveLineHeight,
        fillValue: colorToHex(textFx.secondaryColor),
        opacity: (0.35 * intensity).clamp(0.08, 0.75),
        safeFontFamily: safeFontFamily,
        fontSize: layer.fontSize,
        weight: weight,
        isItalic: layer.isItalic,
        isUnderline: layer.isUnderline,
        letterSpacing: layer.letterSpacing,
        anchor: anchor,
      );
      _writeTextElement(
        buffer,
        lines: lines,
        anchorX: anchorX + step,
        firstBaselineY: firstBaselineY + step,
        effectiveLineHeight: effectiveLineHeight,
        fillValue: colorToHex(textFx.color),
        opacity: (0.60 * intensity).clamp(0.15, 0.90),
        safeFontFamily: safeFontFamily,
        fontSize: layer.fontSize,
        weight: weight,
        isItalic: layer.isItalic,
        isUnderline: layer.isUnderline,
        letterSpacing: layer.letterSpacing,
        anchor: anchor,
      );
    }

    // 4. Primary live <text> (supports none, lift, neon, background, echo, hollow, outline)
    String primaryFill = fillHex;
    String? strokeColor;
    double? strokeWidth;
    String? paintOrder;

    if (textFx.style == TextEffectStyle.hollow) {
      primaryFill = 'none';
      strokeColor = fillHex;
      strokeWidth = textFx.thickness.clamp(0.5, 12.0);
    } else if (textFx.style == TextEffectStyle.outline) {
      primaryFill = fillHex;
      strokeColor = colorToHex(textFx.color);
      strokeWidth = (textFx.thickness * 2.0).clamp(1.0, 24.0);
      paintOrder = 'stroke fill';
    }

    _writeTextElement(
      buffer,
      lines: lines,
      anchorX: anchorX,
      firstBaselineY: firstBaselineY,
      effectiveLineHeight: effectiveLineHeight,
      fillValue: primaryFill,
      strokeColor: strokeColor,
      strokeWidth: strokeWidth,
      paintOrder: paintOrder,
      safeFontFamily: safeFontFamily,
      fontSize: layer.fontSize,
      weight: weight,
      isItalic: layer.isItalic,
      isUnderline: layer.isUnderline,
      letterSpacing: layer.letterSpacing,
      anchor: anchor,
    );
  }

  void _writeTextElement(
    StringBuffer buffer, {
    required List<String> lines,
    required double anchorX,
    required double firstBaselineY,
    required double effectiveLineHeight,
    required String fillValue,
    required String safeFontFamily,
    required double fontSize,
    required int weight,
    required bool isItalic,
    required bool isUnderline,
    required double letterSpacing,
    required String anchor,
    double? opacity,
    String? strokeColor,
    double? strokeWidth,
    String? paintOrder,
  }) {
    final List<String> textAttrs = <String>[
      'x="${_fmt(anchorX)}"',
      'y="${_fmt(firstBaselineY)}"',
      'fill="$fillValue"',
      if (opacity != null) 'opacity="${_fmt(opacity)}"',
      if (strokeColor != null) 'stroke="$strokeColor"',
      if (strokeWidth != null) 'stroke-width="${_fmt(strokeWidth)}"',
      if (strokeColor != null) 'stroke-linejoin="round"',
      if (paintOrder != null) 'paint-order="$paintOrder"',
      'font-family="$safeFontFamily, system-ui, sans-serif"',
      'font-size="${_fmt(fontSize)}"',
      'font-weight="$weight"',
      if (isItalic) 'font-style="italic"',
      if (isUnderline) 'text-decoration="underline"',
      if (letterSpacing.abs() > 0.001)
        'letter-spacing="${_fmt(letterSpacing)}"',
      'text-anchor="$anchor"',
    ];

    buffer.writeln('    <text ${textAttrs.join(' ')}>');
    for (int i = 0; i < lines.length; i++) {
      final String escapedLine = escapeXml(lines[i]);
      final double lineY = firstBaselineY + (i * effectiveLineHeight);
      buffer.writeln(
        '      <tspan x="${_fmt(anchorX)}" y="${_fmt(lineY)}">$escapedLine</tspan>',
      );
    }
    buffer.writeln('    </text>');
  }

  void _writeImage(
    StringBuffer buffer,
    CanvasLayer layer, {
    String? cropClipId,
  }) {
    final String? cleaned = _validatedBase64(layer.imagePngBase64);
    if (cleaned == null) return;

    if (layer.hasCrop && cropClipId != null) {
      final double cropLeft = layer.cropLeft.clamp(0.0, 0.95);
      final double cropTop = layer.cropTop.clamp(0.0, 0.95);
      final double cropRight = layer.cropRight.clamp(0.0, 0.95);
      final double cropBottom = layer.cropBottom.clamp(0.0, 0.95);
      final double visibleWidth = (1.0 - cropLeft - cropRight).clamp(0.05, 1.0);
      final double visibleHeight =
          (1.0 - cropTop - cropBottom).clamp(0.05, 1.0);
      final double fullW = layer.width / visibleWidth;
      final double fullH = layer.height / visibleHeight;
      final double imgX = layer.x - (cropLeft * fullW);
      final double imgY = layer.y - (cropTop * fullH);

      buffer.writeln(
        '    <image x="${_fmt(imgX)}" y="${_fmt(imgY)}" '
        'width="${_fmt(fullW)}" height="${_fmt(fullH)}" '
        'clip-path="url(#$cropClipId)" '
        'href="data:image/png;base64,$cleaned" '
        'preserveAspectRatio="none" />',
      );
    } else {
      buffer.writeln(
        '    <image x="${_fmt(layer.x)}" y="${_fmt(layer.y)}" '
        'width="${_fmt(layer.width)}" height="${_fmt(layer.height)}" '
        'href="data:image/png;base64,$cleaned" '
        'preserveAspectRatio="none" />',
      );
    }
  }

  int _fontWeightValue(FontWeight weight) {
    if (weight == FontWeight.w800 || weight == FontWeight.w900) return 800;
    if (weight == FontWeight.w700) return 700;
    if (weight == FontWeight.w600) return 600;
    if (weight == FontWeight.w500) return 500;
    return 400;
  }

  String _fmt(double value) {
    if (value == value.roundToDouble()) {
      return value.toInt().toString();
    }
    return value.toStringAsFixed(2);
  }
}
