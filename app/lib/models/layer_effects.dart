import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'layer_model.dart';

enum LayerFilterPreset {
  none('None'),
  vivid('Vivid'),
  cinema('Cinema'),
  warm('Warm'),
  cool('Cool'),
  vintage('Vintage'),
  mono('Mono'),
  noir('Noir'),
  sepia('Sepia'),
  duotone('Duotone');

  const LayerFilterPreset(this.label);
  final String label;
}

enum LayerBlendMode {
  normal('Normal', BlendMode.srcOver, 'normal'),
  multiply('Multiply', BlendMode.multiply, 'multiply'),
  screen('Screen', BlendMode.screen, 'screen'),
  overlay('Overlay', BlendMode.overlay, 'overlay'),
  darken('Darken', BlendMode.darken, 'darken'),
  lighten('Lighten', BlendMode.lighten, 'lighten'),
  softLight('Soft Light', BlendMode.softLight, 'soft-light'),
  difference('Difference', BlendMode.difference, 'difference');

  const LayerBlendMode(this.label, this.flutterBlendMode, this.svgBlendMode);
  final String label;
  final BlendMode flutterBlendMode;
  final String svgBlendMode;
}

enum TextEffectStyle {
  none('None'),
  lift('Lift'),
  hollow('Hollow'),
  outline('Outline'),
  echo('Echo'),
  neon('Neon'),
  background('Highlight'),
  curve('Curve');

  const TextEffectStyle(this.label);
  final String label;
}

double _readDouble(Map<String, dynamic> json, String key, double fallback) {
  final Object? raw = json[key];
  if (raw is num && raw.isFinite) {
    return raw.toDouble();
  }
  return fallback;
}

bool _readBool(Map<String, dynamic> json, String key, bool fallback) {
  final Object? raw = json[key];
  if (raw is bool) return raw;
  return fallback;
}

Color _readColor(Map<String, dynamic> json, String key, Color fallback) {
  final Object? raw = json[key];
  if (raw is int) {
    return Color(raw);
  }
  if (raw is String) {
    final String cleaned = raw.trim().replaceFirst('#', '');
    if (cleaned.length == 6) {
      final int? parsed = int.tryParse('FF$cleaned', radix: 16);
      if (parsed != null) return Color(parsed);
    } else if (cleaned.length == 8) {
      final int? parsed = int.tryParse(cleaned, radix: 16);
      if (parsed != null) return Color(parsed);
    }
  }
  return fallback;
}

T _readEnumByName<T extends Enum>(
  Map<String, dynamic> json,
  String key,
  List<T> values,
  T fallback,
) {
  final Object? raw = json[key];
  if (raw is String) {
    for (final T item in values) {
      if (item.name == raw) return item;
    }
  }
  return fallback;
}

FontWeight _fontWeightFromNumericValue(Object? raw, FontWeight fallback) {
  if (raw is int) {
    switch (raw) {
      case 100:
        return FontWeight.w100;
      case 200:
        return FontWeight.w200;
      case 300:
        return FontWeight.w300;
      case 400:
        return FontWeight.w400;
      case 500:
        return FontWeight.w500;
      case 600:
        return FontWeight.w600;
      case 700:
        return FontWeight.w700;
      case 800:
        return FontWeight.w800;
      case 900:
        return FontWeight.w900;
    }
  }
  return fallback;
}

/// Nondestructive color, blur, and vignette adjustments for a [CanvasLayer].
class LayerAdjustments {
  const LayerAdjustments({
    this.brightness = 0.0,
    this.contrast = 0.0,
    this.saturation = 0.0,
    this.vibrance = 0.0,
    this.warmth = 0.0,
    this.tint = 0.0,
    this.hue = 0.0,
    this.highlights = 0.0,
    this.shadows = 0.0,
    this.fade = 0.0,
    this.blur = 0.0,
    this.vignette = 0.0,
  });

  static const LayerAdjustments none = LayerAdjustments();

  final double brightness;
  final double contrast;
  final double saturation;
  final double vibrance;
  final double warmth;
  final double tint;
  final double hue;
  final double highlights;
  final double shadows;
  final double fade;
  final double blur;
  final double vignette;

  bool get isIdentity =>
      brightness == 0.0 &&
      contrast == 0.0 &&
      saturation == 0.0 &&
      vibrance == 0.0 &&
      warmth == 0.0 &&
      tint == 0.0 &&
      hue == 0.0 &&
      highlights == 0.0 &&
      shadows == 0.0 &&
      fade == 0.0 &&
      blur == 0.0 &&
      vignette == 0.0;

  bool get hasColorAdjustment =>
      brightness != 0.0 ||
      contrast != 0.0 ||
      saturation != 0.0 ||
      vibrance != 0.0 ||
      warmth != 0.0 ||
      tint != 0.0 ||
      hue != 0.0 ||
      highlights != 0.0 ||
      shadows != 0.0 ||
      fade != 0.0;

  LayerAdjustments copyWith({
    double? brightness,
    double? contrast,
    double? saturation,
    double? vibrance,
    double? warmth,
    double? tint,
    double? hue,
    double? highlights,
    double? shadows,
    double? fade,
    double? blur,
    double? vignette,
  }) {
    return LayerAdjustments(
      brightness: (brightness ?? this.brightness).clamp(-1.0, 1.0),
      contrast: (contrast ?? this.contrast).clamp(-1.0, 1.0),
      saturation: (saturation ?? this.saturation).clamp(-1.0, 1.0),
      vibrance: (vibrance ?? this.vibrance).clamp(-1.0, 1.0),
      warmth: (warmth ?? this.warmth).clamp(-1.0, 1.0),
      tint: (tint ?? this.tint).clamp(-1.0, 1.0),
      hue: (hue ?? this.hue).clamp(-180.0, 180.0),
      highlights: (highlights ?? this.highlights).clamp(-1.0, 1.0),
      shadows: (shadows ?? this.shadows).clamp(-1.0, 1.0),
      fade: (fade ?? this.fade).clamp(0.0, 1.0),
      blur: (blur ?? this.blur).clamp(0.0, 24.0),
      vignette: (vignette ?? this.vignette).clamp(0.0, 1.0),
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'brightness': brightness,
      'contrast': contrast,
      'saturation': saturation,
      'vibrance': vibrance,
      'warmth': warmth,
      'tint': tint,
      'hue': hue,
      'highlights': highlights,
      'shadows': shadows,
      'fade': fade,
      'blur': blur,
      'vignette': vignette,
    };
  }

  factory LayerAdjustments.fromJson(Map<String, dynamic> json) {
    return LayerAdjustments(
      brightness: _readDouble(json, 'brightness', 0.0).clamp(-1.0, 1.0),
      contrast: _readDouble(json, 'contrast', 0.0).clamp(-1.0, 1.0),
      saturation: _readDouble(json, 'saturation', 0.0).clamp(-1.0, 1.0),
      vibrance: _readDouble(json, 'vibrance', 0.0).clamp(-1.0, 1.0),
      warmth: _readDouble(json, 'warmth', 0.0).clamp(-1.0, 1.0),
      tint: _readDouble(json, 'tint', 0.0).clamp(-1.0, 1.0),
      hue: _readDouble(json, 'hue', 0.0).clamp(-180.0, 180.0),
      highlights: _readDouble(json, 'highlights', 0.0).clamp(-1.0, 1.0),
      shadows: _readDouble(json, 'shadows', 0.0).clamp(-1.0, 1.0),
      fade: _readDouble(json, 'fade', 0.0).clamp(0.0, 1.0),
      blur: _readDouble(json, 'blur', 0.0).clamp(0.0, 24.0),
      vignette: _readDouble(json, 'vignette', 0.0).clamp(0.0, 1.0),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is LayerAdjustments &&
        other.brightness == brightness &&
        other.contrast == contrast &&
        other.saturation == saturation &&
        other.vibrance == vibrance &&
        other.warmth == warmth &&
        other.tint == tint &&
        other.hue == hue &&
        other.highlights == highlights &&
        other.shadows == shadows &&
        other.fade == fade &&
        other.blur == blur &&
        other.vignette == vignette;
  }

  @override
  int get hashCode => Object.hash(
        brightness,
        contrast,
        saturation,
        vibrance,
        warmth,
        tint,
        hue,
        highlights,
        shadows,
        fade,
        blur,
        vignette,
      );
}

/// Nondestructive drop shadow configuration for a [CanvasLayer].
class LayerShadow {
  const LayerShadow({
    this.enabled = false,
    this.color = const Color(0xFF111827),
    this.opacity = 0.35,
    this.offsetX = 0.0,
    this.offsetY = 10.0,
    this.blur = 18.0,
  });

  static const LayerShadow none = LayerShadow();

  final bool enabled;
  final Color color;
  final double opacity;
  final double offsetX;
  final double offsetY;
  final double blur;

  LayerShadow copyWith({
    bool? enabled,
    Color? color,
    double? opacity,
    double? offsetX,
    double? offsetY,
    double? blur,
  }) {
    return LayerShadow(
      enabled: enabled ?? this.enabled,
      color: color ?? this.color,
      opacity: (opacity ?? this.opacity).clamp(0.0, 1.0),
      offsetX: (offsetX ?? this.offsetX).clamp(-60.0, 60.0),
      offsetY: (offsetY ?? this.offsetY).clamp(-60.0, 60.0),
      blur: (blur ?? this.blur).clamp(0.0, 60.0),
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'enabled': enabled,
      'color': color.toARGB32(),
      'opacity': opacity,
      'offsetX': offsetX,
      'offsetY': offsetY,
      'blur': blur,
    };
  }

  factory LayerShadow.fromJson(Map<String, dynamic> json) {
    return LayerShadow(
      enabled: _readBool(json, 'enabled', false),
      color: _readColor(json, 'color', const Color(0xFF111827)),
      opacity: _readDouble(json, 'opacity', 0.35).clamp(0.0, 1.0),
      offsetX: _readDouble(json, 'offsetX', 0.0).clamp(-60.0, 60.0),
      offsetY: _readDouble(json, 'offsetY', 10.0).clamp(-60.0, 60.0),
      blur: _readDouble(json, 'blur', 18.0).clamp(0.0, 60.0),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is LayerShadow &&
        other.enabled == enabled &&
        other.color == color &&
        other.opacity == opacity &&
        other.offsetX == offsetX &&
        other.offsetY == offsetY &&
        other.blur == blur;
  }

  @override
  int get hashCode => Object.hash(
        enabled,
        color,
        opacity,
        offsetX,
        offsetY,
        blur,
      );
}

/// Nondestructive outer glow configuration for a [CanvasLayer].
class LayerGlow {
  const LayerGlow({
    this.enabled = false,
    this.color = const Color(0xFFF5B800),
    this.opacity = 0.65,
    this.blur = 20.0,
    this.spread = 2.0,
  });

  static const LayerGlow none = LayerGlow();

  final bool enabled;
  final Color color;
  final double opacity;
  final double blur;
  final double spread;

  LayerGlow copyWith({
    bool? enabled,
    Color? color,
    double? opacity,
    double? blur,
    double? spread,
  }) {
    return LayerGlow(
      enabled: enabled ?? this.enabled,
      color: color ?? this.color,
      opacity: (opacity ?? this.opacity).clamp(0.0, 1.0),
      blur: (blur ?? this.blur).clamp(0.0, 60.0),
      spread: (spread ?? this.spread).clamp(0.0, 24.0),
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'enabled': enabled,
      'color': color.toARGB32(),
      'opacity': opacity,
      'blur': blur,
      'spread': spread,
    };
  }

  factory LayerGlow.fromJson(Map<String, dynamic> json) {
    return LayerGlow(
      enabled: _readBool(json, 'enabled', false),
      color: _readColor(json, 'color', const Color(0xFFF5B800)),
      opacity: _readDouble(json, 'opacity', 0.65).clamp(0.0, 1.0),
      blur: _readDouble(json, 'blur', 20.0).clamp(0.0, 60.0),
      spread: _readDouble(json, 'spread', 2.0).clamp(0.0, 24.0),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is LayerGlow &&
        other.enabled == enabled &&
        other.color == color &&
        other.opacity == opacity &&
        other.blur == blur &&
        other.spread == spread;
  }

  @override
  int get hashCode => Object.hash(enabled, color, opacity, blur, spread);
}

/// Nondestructive text styling effect for [LayerType.text] layers.
class LayerTextEffect {
  const LayerTextEffect({
    this.style = TextEffectStyle.none,
    this.intensity = 0.7,
    this.color = const Color(0xFF4F46E5),
    this.secondaryColor = const Color(0xFFF5B800),
    this.offset = 6.0,
    this.thickness = 2.0,
    this.backgroundRadius = 10.0,
    this.curveAmount = 0.0,
  });

  static const LayerTextEffect none = LayerTextEffect();

  final TextEffectStyle style;
  final double intensity;
  final Color color;
  final Color secondaryColor;
  final double offset;
  final double thickness;
  final double backgroundRadius;
  final double curveAmount;

  LayerTextEffect copyWith({
    TextEffectStyle? style,
    double? intensity,
    Color? color,
    Color? secondaryColor,
    double? offset,
    double? thickness,
    double? backgroundRadius,
    double? curveAmount,
  }) {
    return LayerTextEffect(
      style: style ?? this.style,
      intensity: (intensity ?? this.intensity).clamp(0.0, 1.0),
      color: color ?? this.color,
      secondaryColor: secondaryColor ?? this.secondaryColor,
      offset: (offset ?? this.offset).clamp(0.0, 30.0),
      thickness: (thickness ?? this.thickness).clamp(0.5, 12.0),
      backgroundRadius:
          (backgroundRadius ?? this.backgroundRadius).clamp(0.0, 32.0),
      curveAmount: (curveAmount ?? this.curveAmount).clamp(-1.0, 1.0),
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'style': style.name,
      'intensity': intensity,
      'color': color.toARGB32(),
      'secondaryColor': secondaryColor.toARGB32(),
      'offset': offset,
      'thickness': thickness,
      'backgroundRadius': backgroundRadius,
      'curveAmount': curveAmount,
    };
  }

  factory LayerTextEffect.fromJson(Map<String, dynamic> json) {
    return LayerTextEffect(
      style: _readEnumByName<TextEffectStyle>(
        json,
        'style',
        TextEffectStyle.values,
        TextEffectStyle.none,
      ),
      intensity: _readDouble(json, 'intensity', 0.7).clamp(0.0, 1.0),
      color: _readColor(json, 'color', const Color(0xFF4F46E5)),
      secondaryColor:
          _readColor(json, 'secondaryColor', const Color(0xFFF5B800)),
      offset: _readDouble(json, 'offset', 6.0).clamp(0.0, 30.0),
      thickness: _readDouble(json, 'thickness', 2.0).clamp(0.5, 12.0),
      backgroundRadius:
          _readDouble(json, 'backgroundRadius', 10.0).clamp(0.0, 32.0),
      curveAmount: _readDouble(json, 'curveAmount', 0.0).clamp(-1.0, 1.0),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is LayerTextEffect &&
        other.style == style &&
        other.intensity == intensity &&
        other.color == color &&
        other.secondaryColor == secondaryColor &&
        other.offset == offset &&
        other.thickness == thickness &&
        other.backgroundRadius == backgroundRadius &&
        other.curveAmount == curveAmount;
  }

  @override
  int get hashCode => Object.hash(
        style,
        intensity,
        color,
        secondaryColor,
        offset,
        thickness,
        backgroundRadius,
        curveAmount,
      );
}

/// Nondestructive linear gradient fill configuration for [LayerType.shape] layers.
class ShapeGradientFill {
  const ShapeGradientFill({
    this.enabled = false,
    this.startColor = const Color(0xFFF5B800),
    this.endColor = const Color(0xFF4F46E5),
    this.angleDegrees = 135.0,
  });

  static const ShapeGradientFill none = ShapeGradientFill();

  final bool enabled;
  final Color startColor;
  final Color endColor;
  final double angleDegrees;

  ShapeGradientFill copyWith({
    bool? enabled,
    Color? startColor,
    Color? endColor,
    double? angleDegrees,
  }) {
    final double rawAngle = angleDegrees ?? this.angleDegrees;
    final double normalizedAngle =
        rawAngle == 360.0 ? 360.0 : (((rawAngle % 360.0) + 360.0) % 360.0);
    return ShapeGradientFill(
      enabled: enabled ?? this.enabled,
      startColor: startColor ?? this.startColor,
      endColor: endColor ?? this.endColor,
      angleDegrees: normalizedAngle,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'enabled': enabled,
      'startColor': startColor.toARGB32(),
      'endColor': endColor.toARGB32(),
      'angleDegrees': angleDegrees,
    };
  }

  factory ShapeGradientFill.fromJson(Map<String, dynamic> json) {
    final double rawAngle = _readDouble(json, 'angleDegrees', 135.0);
    final double normalizedAngle =
        rawAngle == 360.0 ? 360.0 : (((rawAngle % 360.0) + 360.0) % 360.0);
    return ShapeGradientFill(
      enabled: _readBool(json, 'enabled', false),
      startColor: _readColor(json, 'startColor', const Color(0xFFF5B800)),
      endColor: _readColor(json, 'endColor', const Color(0xFF4F46E5)),
      angleDegrees: normalizedAngle,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is ShapeGradientFill &&
        other.enabled == enabled &&
        other.startColor == startColor &&
        other.endColor == endColor &&
        other.angleDegrees == angleDegrees;
  }

  @override
  int get hashCode => Object.hash(enabled, startColor, endColor, angleDegrees);
}

/// Complete nondestructive effects bundle attached to a [CanvasLayer].
class LayerEffects {
  const LayerEffects({
    this.preset = LayerFilterPreset.none,
    this.presetStrength = 1.0,
    this.duotoneDark = const Color(0xFF111827),
    this.duotoneLight = const Color(0xFFF5B800),
    this.adjustments = LayerAdjustments.none,
    this.shadow = LayerShadow.none,
    this.glow = LayerGlow.none,
    this.textEffect = LayerTextEffect.none,
    this.blendMode = LayerBlendMode.normal,
    this.shapeGradient = ShapeGradientFill.none,
  });

  static const LayerEffects none = LayerEffects();

  final LayerFilterPreset preset;
  final double presetStrength;
  final Color duotoneDark;
  final Color duotoneLight;
  final LayerAdjustments adjustments;
  final LayerShadow shadow;
  final LayerGlow glow;
  final LayerTextEffect textEffect;
  final LayerBlendMode blendMode;
  final ShapeGradientFill shapeGradient;

  bool get hasColorMatrix =>
      (preset != LayerFilterPreset.none && presetStrength > 0.0) ||
      adjustments.hasColorAdjustment;

  bool get hasAnyEffect =>
      hasColorMatrix ||
      adjustments.blur > 0.0 ||
      adjustments.vignette > 0.0 ||
      shadow.enabled ||
      glow.enabled ||
      textEffect.style != TextEffectStyle.none ||
      blendMode != LayerBlendMode.normal ||
      shapeGradient.enabled;

  LayerEffects copyWith({
    LayerFilterPreset? preset,
    double? presetStrength,
    Color? duotoneDark,
    Color? duotoneLight,
    LayerAdjustments? adjustments,
    LayerShadow? shadow,
    LayerGlow? glow,
    LayerTextEffect? textEffect,
    LayerBlendMode? blendMode,
    ShapeGradientFill? shapeGradient,
  }) {
    return LayerEffects(
      preset: preset ?? this.preset,
      presetStrength: (presetStrength ?? this.presetStrength).clamp(0.0, 1.0),
      duotoneDark: duotoneDark ?? this.duotoneDark,
      duotoneLight: duotoneLight ?? this.duotoneLight,
      adjustments: adjustments ?? this.adjustments,
      shadow: shadow ?? this.shadow,
      glow: glow ?? this.glow,
      textEffect: textEffect ?? this.textEffect,
      blendMode: blendMode ?? this.blendMode,
      shapeGradient: shapeGradient ?? this.shapeGradient,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'preset': preset.name,
      'presetStrength': presetStrength,
      'duotoneDark': duotoneDark.toARGB32(),
      'duotoneLight': duotoneLight.toARGB32(),
      'adjustments': adjustments.toJson(),
      'shadow': shadow.toJson(),
      'glow': glow.toJson(),
      'textEffect': textEffect.toJson(),
      'blendMode': blendMode.name,
      'shapeGradient': shapeGradient.toJson(),
    };
  }

  factory LayerEffects.fromJson(Map<String, dynamic> json) {
    final Object? rawAdjustments = json['adjustments'];
    final Object? rawShadow = json['shadow'];
    final Object? rawGlow = json['glow'];
    final Object? rawTextEffect = json['textEffect'];
    final Object? rawShapeGradient = json['shapeGradient'];

    return LayerEffects(
      preset: _readEnumByName<LayerFilterPreset>(
        json,
        'preset',
        LayerFilterPreset.values,
        LayerFilterPreset.none,
      ),
      presetStrength: _readDouble(json, 'presetStrength', 1.0).clamp(0.0, 1.0),
      duotoneDark: _readColor(json, 'duotoneDark', const Color(0xFF111827)),
      duotoneLight: _readColor(json, 'duotoneLight', const Color(0xFFF5B800)),
      adjustments: rawAdjustments is Map
          ? LayerAdjustments.fromJson(
              Map<String, dynamic>.from(rawAdjustments),
            )
          : LayerAdjustments.none,
      shadow: rawShadow is Map
          ? LayerShadow.fromJson(Map<String, dynamic>.from(rawShadow))
          : LayerShadow.none,
      glow: rawGlow is Map
          ? LayerGlow.fromJson(Map<String, dynamic>.from(rawGlow))
          : LayerGlow.none,
      textEffect: rawTextEffect is Map
          ? LayerTextEffect.fromJson(Map<String, dynamic>.from(rawTextEffect))
          : LayerTextEffect.none,
      blendMode: _readEnumByName<LayerBlendMode>(
        json,
        'blendMode',
        LayerBlendMode.values,
        LayerBlendMode.normal,
      ),
      shapeGradient: rawShapeGradient is Map
          ? ShapeGradientFill.fromJson(
              Map<String, dynamic>.from(rawShapeGradient),
            )
          : ShapeGradientFill.none,
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is LayerEffects &&
        other.preset == preset &&
        other.presetStrength == presetStrength &&
        other.duotoneDark == duotoneDark &&
        other.duotoneLight == duotoneLight &&
        other.adjustments == adjustments &&
        other.shadow == shadow &&
        other.glow == glow &&
        other.textEffect == textEffect &&
        other.blendMode == blendMode &&
        other.shapeGradient == shapeGradient;
  }

  @override
  int get hashCode => Object.hash(
        preset,
        presetStrength,
        duotoneDark,
        duotoneLight,
        adjustments,
        shadow,
        glow,
        textEffect,
        blendMode,
        shapeGradient,
      );
}

/// Snapshot of copyable visual style & effect properties from a [CanvasLayer].
class LayerStyleClipboard {
  const LayerStyleClipboard({
    required this.sourceType,
    required this.effects,
    required this.opacity,
    required this.fillColor,
    required this.strokeColor,
    required this.strokeWidth,
    required this.cornerRadius,
    required this.fontFamily,
    required this.fontSize,
    required this.fontWeight,
    required this.isItalic,
    required this.isUnderline,
    required this.lineHeight,
    required this.letterSpacing,
    required this.textAlign,
  });

  final LayerType sourceType;
  final LayerEffects effects;
  final double opacity;
  final Color fillColor;
  final Color strokeColor;
  final double strokeWidth;
  final double cornerRadius;
  final String fontFamily;
  final double fontSize;
  final FontWeight fontWeight;
  final bool isItalic;
  final bool isUnderline;
  final double lineHeight;
  final double letterSpacing;
  final LayerTextAlign textAlign;

  LayerStyleClipboard copyWith({
    LayerType? sourceType,
    LayerEffects? effects,
    double? opacity,
    Color? fillColor,
    Color? strokeColor,
    double? strokeWidth,
    double? cornerRadius,
    String? fontFamily,
    double? fontSize,
    FontWeight? fontWeight,
    bool? isItalic,
    bool? isUnderline,
    double? lineHeight,
    double? letterSpacing,
    LayerTextAlign? textAlign,
  }) {
    return LayerStyleClipboard(
      sourceType: sourceType ?? this.sourceType,
      effects: effects ?? this.effects,
      opacity: (opacity ?? this.opacity).clamp(0.0, 1.0),
      fillColor: fillColor ?? this.fillColor,
      strokeColor: strokeColor ?? this.strokeColor,
      strokeWidth: strokeWidth ?? this.strokeWidth,
      cornerRadius: cornerRadius ?? this.cornerRadius,
      fontFamily: fontFamily ?? this.fontFamily,
      fontSize: fontSize ?? this.fontSize,
      fontWeight: fontWeight ?? this.fontWeight,
      isItalic: isItalic ?? this.isItalic,
      isUnderline: isUnderline ?? this.isUnderline,
      lineHeight: lineHeight ?? this.lineHeight,
      letterSpacing: letterSpacing ?? this.letterSpacing,
      textAlign: textAlign ?? this.textAlign,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'sourceType': sourceType.name,
      'effects': effects.toJson(),
      'opacity': opacity,
      'fillColor': fillColor.toARGB32(),
      'strokeColor': strokeColor.toARGB32(),
      'strokeWidth': strokeWidth,
      'cornerRadius': cornerRadius,
      'fontFamily': fontFamily,
      'fontSize': fontSize,
      'fontWeight': fontWeight.value,
      'isItalic': isItalic,
      'isUnderline': isUnderline,
      'lineHeight': lineHeight,
      'letterSpacing': letterSpacing,
      'textAlign': textAlign.name,
    };
  }

  factory LayerStyleClipboard.fromJson(Map<String, dynamic> json) {
    final Object? rawEffects = json['effects'];
    final Object? rawFamily = json['fontFamily'];
    return LayerStyleClipboard(
      sourceType: _readEnumByName<LayerType>(
        json,
        'sourceType',
        LayerType.values,
        LayerType.shape,
      ),
      effects: rawEffects is Map
          ? LayerEffects.fromJson(Map<String, dynamic>.from(rawEffects))
          : LayerEffects.none,
      opacity: _readDouble(json, 'opacity', 1.0).clamp(0.0, 1.0),
      fillColor: _readColor(json, 'fillColor', const Color(0xFFF5B800)),
      strokeColor: _readColor(json, 'strokeColor', const Color(0xFF111827)),
      strokeWidth: _readDouble(json, 'strokeWidth', 0.0),
      cornerRadius: _readDouble(json, 'cornerRadius', 18.0),
      fontFamily:
          rawFamily is String && rawFamily.isNotEmpty ? rawFamily : 'Inter',
      fontSize: _readDouble(json, 'fontSize', 48.0),
      fontWeight:
          _fontWeightFromNumericValue(json['fontWeight'], FontWeight.w700),
      isItalic: _readBool(json, 'isItalic', false),
      isUnderline: _readBool(json, 'isUnderline', false),
      lineHeight: _readDouble(json, 'lineHeight', 1.2),
      letterSpacing: _readDouble(json, 'letterSpacing', 0.0),
      textAlign: _readEnumByName<LayerTextAlign>(
        json,
        'textAlign',
        LayerTextAlign.values,
        LayerTextAlign.left,
      ),
    );
  }

  @override
  bool operator ==(Object other) {
    if (identical(this, other)) return true;
    return other is LayerStyleClipboard &&
        other.sourceType == sourceType &&
        other.effects == effects &&
        other.opacity == opacity &&
        other.fillColor == fillColor &&
        other.strokeColor == strokeColor &&
        other.strokeWidth == strokeWidth &&
        other.cornerRadius == cornerRadius &&
        other.fontFamily == fontFamily &&
        other.fontSize == fontSize &&
        other.fontWeight == fontWeight &&
        other.isItalic == isItalic &&
        other.isUnderline == isUnderline &&
        other.lineHeight == lineHeight &&
        other.letterSpacing == letterSpacing &&
        other.textAlign == textAlign;
  }

  @override
  int get hashCode => Object.hash(
        sourceType,
        effects,
        opacity,
        fillColor,
        strokeColor,
        strokeWidth,
        cornerRadius,
        fontFamily,
        fontSize,
        fontWeight,
        isItalic,
        isUnderline,
        lineHeight,
        letterSpacing,
        textAlign,
      );
}

/// Pure Dart 4x5 color matrix math for Flutter [ColorFilter.matrix] and SVG
/// `<feColorMatrix type="matrix">`.
///
/// Translation entries at indices `4, 9, 14, 19` follow Flutter's `0..255`
/// channel scale. [toSvgFeColorMatrixValues] divides those four entries by
/// `255.0` to match SVG's normalized `0..1` range.
abstract final class EffectColorMatrix {
  static const double _lumR = 0.2126;
  static const double _lumG = 0.7152;
  static const double _lumB = 0.0722;

  static List<double> identity() {
    return <double>[
      1.0, 0.0, 0.0, 0.0, 0.0,
      0.0, 1.0, 0.0, 0.0, 0.0,
      0.0, 0.0, 1.0, 0.0, 0.0,
      0.0, 0.0, 0.0, 1.0, 0.0,
    ];
  }

  /// Composes two 4x5 matrices (`a * b`), applying [b] first and then [a].
  static List<double> multiply(List<double> a, List<double> b) {
    assert(a.length == 20 && b.length == 20);
    final List<double> out = List<double>.filled(20, 0.0);
    for (int row = 0; row < 4; row++) {
      final int r = row * 5;
      final double a0 = a[r];
      final double a1 = a[r + 1];
      final double a2 = a[r + 2];
      final double a3 = a[r + 3];
      final double a4 = a[r + 4];

      for (int col = 0; col < 4; col++) {
        out[r + col] = a0 * b[col] +
            a1 * b[5 + col] +
            a2 * b[10 + col] +
            a3 * b[15 + col];
      }
      out[r + 4] = a0 * b[4] + a1 * b[9] + a2 * b[14] + a3 * b[19] + a4;
    }
    return out;
  }

  static List<double> composeForEffects(LayerEffects effects) {
    if (!effects.hasColorMatrix) {
      return identity();
    }

    List<double> matrix = identity();

    // 1. Filter preset blended by presetStrength
    final double strength = effects.presetStrength.clamp(0.0, 1.0);
    if (effects.preset != LayerFilterPreset.none && strength > 0.0) {
      final List<double> presetMat = _presetMatrix(
        effects.preset,
        duotoneDark: effects.duotoneDark,
        duotoneLight: effects.duotoneLight,
      );
      matrix = strength >= 1.0
          ? presetMat
          : _lerpMatrix(identity(), presetMat, strength);
    }

    // 2. Nondestructive color adjustments
    final LayerAdjustments adj = effects.adjustments;
    if (adj.brightness != 0.0) {
      matrix = multiply(_brightnessMatrix(adj.brightness), matrix);
    }
    if (adj.contrast != 0.0) {
      matrix = multiply(_contrastMatrix(adj.contrast), matrix);
    }
    if (adj.highlights != 0.0) {
      matrix = multiply(_highlightsMatrix(adj.highlights), matrix);
    }
    if (adj.shadows != 0.0) {
      matrix = multiply(_shadowsMatrix(adj.shadows), matrix);
    }
    if (adj.saturation != 0.0) {
      matrix = multiply(_saturationMatrix(1.0 + adj.saturation), matrix);
    }
    if (adj.vibrance != 0.0) {
      matrix = multiply(_vibranceMatrix(adj.vibrance), matrix);
    }
    if (adj.warmth != 0.0) {
      matrix = multiply(_warmthMatrix(adj.warmth), matrix);
    }
    if (adj.tint != 0.0) {
      matrix = multiply(_tintMatrix(adj.tint), matrix);
    }
    if (adj.hue != 0.0) {
      matrix = multiply(_hueMatrix(adj.hue), matrix);
    }
    if (adj.fade != 0.0) {
      matrix = multiply(_fadeMatrix(adj.fade), matrix);
    }

    return matrix;
  }

  static bool isIdentityMatrix(List<double> matrix) {
    if (matrix.length != 20) return false;
    final List<double> id = identity();
    for (int i = 0; i < 20; i++) {
      if ((matrix[i] - id[i]).abs() > 1e-5) {
        return false;
      }
    }
    return true;
  }

  /// Formats a Flutter 4x5 color matrix for SVG `<feColorMatrix type="matrix">`,
  /// converting translation indices `4, 9, 14, 19` from `0..255` to `0..1`.
  static String toSvgFeColorMatrixValues(List<double> matrix) {
    assert(matrix.length == 20);
    final List<String> parts = List<String>.generate(20, (int i) {
      final bool isTranslation = i == 4 || i == 9 || i == 14 || i == 19;
      final double val = isTranslation ? matrix[i] / 255.0 : matrix[i];
      final double clean = val.abs() < 1e-7 ? 0.0 : val;
      return _formatSvgNumber(clean);
    });
    return parts.join(' ');
  }

  static String _formatSvgNumber(double value) {
    if (value == value.roundToDouble()) {
      return value.toInt().toString();
    }
    String text = value.toStringAsFixed(6);
    text = text.replaceFirst(RegExp(r'0+$'), '');
    if (text.endsWith('.')) {
      text = text.substring(0, text.length - 1);
    }
    return text == '-0' ? '0' : text;
  }

  static List<double> _lerpMatrix(
    List<double> a,
    List<double> b,
    double t,
  ) {
    return List<double>.generate(
      20,
      (int i) => a[i] + (b[i] - a[i]) * t,
    );
  }

  static List<double> _presetMatrix(
    LayerFilterPreset preset, {
    required Color duotoneDark,
    required Color duotoneLight,
  }) {
    switch (preset) {
      case LayerFilterPreset.none:
        return identity();
      case LayerFilterPreset.vivid:
        List<double> m = _saturationMatrix(1.42);
        m = multiply(_contrastMatrix(0.14), m);
        m = multiply(_brightnessMatrix(0.04), m);
        return m;
      case LayerFilterPreset.cinema:
        List<double> m = _saturationMatrix(0.86);
        m = multiply(_contrastMatrix(0.20), m);
        m = multiply(
          <double>[
            1.04, 0.0, 0.0, 0.0, 4.0,
            0.0, 1.01, 0.0, 0.0, 1.0,
            0.0, 0.0, 1.06, 0.0, -4.0,
            0.0, 0.0, 0.0, 1.0, 0.0,
          ],
          m,
        );
        return m;
      case LayerFilterPreset.warm:
        return <double>[
          1.10, 0.02, 0.0, 0.0, 8.0,
          0.0, 1.02, 0.0, 0.0, 3.0,
          0.0, 0.0, 0.88, 0.0, -8.0,
          0.0, 0.0, 0.0, 1.0, 0.0,
        ];
      case LayerFilterPreset.cool:
        return <double>[
          0.90, 0.0, 0.0, 0.0, -6.0,
          0.0, 1.01, 0.02, 0.0, 2.0,
          0.0, 0.02, 1.12, 0.0, 10.0,
          0.0, 0.0, 0.0, 1.0, 0.0,
        ];
      case LayerFilterPreset.vintage:
        List<double> m = _saturationMatrix(0.72);
        m = multiply(
          <double>[
            1.06, 0.05, 0.0, 0.0, 10.0,
            0.02, 0.99, 0.02, 0.0, 6.0,
            0.0, 0.03, 0.84, 0.0, 12.0,
            0.0, 0.0, 0.0, 1.0, 0.0,
          ],
          m,
        );
        m = multiply(_fadeMatrix(0.18), m);
        return m;
      case LayerFilterPreset.mono:
        return <double>[
          _lumR, _lumG, _lumB, 0.0, 0.0,
          _lumR, _lumG, _lumB, 0.0, 0.0,
          _lumR, _lumG, _lumB, 0.0, 0.0,
          0.0, 0.0, 0.0, 1.0, 0.0,
        ];
      case LayerFilterPreset.noir:
        List<double> m = <double>[
          _lumR, _lumG, _lumB, 0.0, 0.0,
          _lumR, _lumG, _lumB, 0.0, 0.0,
          _lumR, _lumG, _lumB, 0.0, 0.0,
          0.0, 0.0, 0.0, 1.0, 0.0,
        ];
        m = multiply(_contrastMatrix(0.38), m);
        m = multiply(_brightnessMatrix(-0.08), m);
        return m;
      case LayerFilterPreset.sepia:
        return <double>[
          0.393, 0.769, 0.189, 0.0, 0.0,
          0.349, 0.686, 0.168, 0.0, 0.0,
          0.272, 0.534, 0.131, 0.0, 0.0,
          0.0, 0.0, 0.0, 1.0, 0.0,
        ];
      case LayerFilterPreset.duotone:
        return _duotoneMatrix(duotoneDark, duotoneLight);
    }
  }

  static List<double> _duotoneMatrix(Color dark, Color light) {
    final int darkArgb = dark.toARGB32();
    final int lightArgb = light.toARGB32();

    final double dR = ((darkArgb >> 16) & 0xFF).toDouble();
    final double dG = ((darkArgb >> 8) & 0xFF).toDouble();
    final double dB = (darkArgb & 0xFF).toDouble();

    final double lR = ((lightArgb >> 16) & 0xFF).toDouble();
    final double lG = ((lightArgb >> 8) & 0xFF).toDouble();
    final double lB = (lightArgb & 0xFF).toDouble();

    final double spanR = (lR - dR) / 255.0;
    final double spanG = (lG - dG) / 255.0;
    final double spanB = (lB - dB) / 255.0;

    return <double>[
      spanR * _lumR, spanR * _lumG, spanR * _lumB, 0.0, dR,
      spanG * _lumR, spanG * _lumG, spanG * _lumB, 0.0, dG,
      spanB * _lumR, spanB * _lumG, spanB * _lumB, 0.0, dB,
      0.0, 0.0, 0.0, 1.0, 0.0,
    ];
  }

  static List<double> _brightnessMatrix(double brightness) {
    final double offset = brightness.clamp(-1.0, 1.0) * 127.5;
    return <double>[
      1.0, 0.0, 0.0, 0.0, offset,
      0.0, 1.0, 0.0, 0.0, offset,
      0.0, 0.0, 1.0, 0.0, offset,
      0.0, 0.0, 0.0, 1.0, 0.0,
    ];
  }

  static List<double> _contrastMatrix(double contrast) {
    final double c = contrast.clamp(-1.0, 1.0);
    final double factor = c >= 0.0 ? (1.0 + c * 1.5) : (1.0 + c * 0.85);
    final double offset = 127.5 * (1.0 - factor);
    return <double>[
      factor, 0.0, 0.0, 0.0, offset,
      0.0, factor, 0.0, 0.0, offset,
      0.0, 0.0, factor, 0.0, offset,
      0.0, 0.0, 0.0, 1.0, 0.0,
    ];
  }

  static List<double> _saturationMatrix(double saturationScale) {
    final double s = saturationScale.clamp(0.0, 2.5);
    final double inv = 1.0 - s;
    final double r = inv * _lumR;
    final double g = inv * _lumG;
    final double b = inv * _lumB;
    return <double>[
      r + s, g, b, 0.0, 0.0,
      r, g + s, b, 0.0, 0.0,
      r, g, b + s, 0.0, 0.0,
      0.0, 0.0, 0.0, 1.0, 0.0,
    ];
  }

  static List<double> _vibranceMatrix(double vibrance) {
    final double v = vibrance.clamp(-1.0, 1.0);
    final double s = (1.0 + v * 0.55).clamp(0.25, 1.85);
    final double inv = 1.0 - s;
    const double vR = 0.299;
    const double vG = 0.587;
    const double vB = 0.114;
    final double r = inv * vR;
    final double g = inv * vG;
    final double b = inv * vB;
    return <double>[
      r + s * (1.0 - v * 0.04), g, b, 0.0, 0.0,
      r, g + s, b, 0.0, 0.0,
      r, g, b + s * (1.0 + v * 0.05), 0.0, 0.0,
      0.0, 0.0, 0.0, 1.0, 0.0,
    ];
  }

  static List<double> _warmthMatrix(double warmth) {
    final double w = warmth.clamp(-1.0, 1.0);
    return <double>[
      1.0 + w * 0.18, 0.0, 0.0, 0.0, w * 14.0,
      0.0, 1.0 + w * 0.04, 0.0, 0.0, w * 3.0,
      0.0, 0.0, 1.0 - w * 0.18, 0.0, -w * 14.0,
      0.0, 0.0, 0.0, 1.0, 0.0,
    ];
  }

  static List<double> _tintMatrix(double tint) {
    final double t = tint.clamp(-1.0, 1.0);
    return <double>[
      1.0 + t * 0.10, 0.0, 0.0, 0.0, t * 8.0,
      0.0, 1.0 - t * 0.16, 0.0, 0.0, -t * 14.0,
      0.0, 0.0, 1.0 + t * 0.10, 0.0, t * 8.0,
      0.0, 0.0, 0.0, 1.0, 0.0,
    ];
  }

  static List<double> _hueMatrix(double degrees) {
    final double rad = degrees.clamp(-180.0, 180.0) * math.pi / 180.0;
    final double cosA = math.cos(rad);
    final double sinA = math.sin(rad);

    return <double>[
      _lumR + cosA * (1.0 - _lumR) + sinA * (-_lumR),
      _lumG + cosA * (-_lumG) + sinA * (-_lumG),
      _lumB + cosA * (-_lumB) + sinA * (1.0 - _lumB),
      0.0,
      0.0,
      _lumR + cosA * (-_lumR) + sinA * 0.143,
      _lumG + cosA * (1.0 - _lumG) + sinA * 0.140,
      _lumB + cosA * (-_lumB) + sinA * (-0.283),
      0.0,
      0.0,
      _lumR + cosA * (-_lumR) + sinA * (-(1.0 - _lumR)),
      _lumG + cosA * (-_lumG) + sinA * _lumG,
      _lumB + cosA * (1.0 - _lumB) + sinA * _lumB,
      0.0,
      0.0,
      0.0,
      0.0,
      0.0,
      1.0,
      0.0,
    ];
  }

  static List<double> _highlightsMatrix(double highlights) {
    final double h = highlights.clamp(-1.0, 1.0);
    final double scale = 1.0 + h * 0.22;
    final double offset = h * 12.0;
    return <double>[
      scale, 0.0, 0.0, 0.0, offset,
      0.0, scale, 0.0, 0.0, offset,
      0.0, 0.0, scale, 0.0, offset,
      0.0, 0.0, 0.0, 1.0, 0.0,
    ];
  }

  static List<double> _shadowsMatrix(double shadows) {
    final double s = shadows.clamp(-1.0, 1.0);
    final double slope = 1.0 - s * 0.12;
    final double offset = s * 36.0;
    return <double>[
      slope, 0.0, 0.0, 0.0, offset,
      0.0, slope, 0.0, 0.0, offset,
      0.0, 0.0, slope, 0.0, offset,
      0.0, 0.0, 0.0, 1.0, 0.0,
    ];
  }

  static List<double> _fadeMatrix(double fade) {
    final double f = fade.clamp(0.0, 1.0);
    final double slope = 1.0 - f * 0.18;
    final double lift = f * 48.0;
    return <double>[
      slope, 0.0, 0.0, 0.0, lift,
      0.0, slope, 0.0, 0.0, lift,
      0.0, 0.0, slope, 0.0, lift,
      0.0, 0.0, 0.0, 1.0, 0.0,
    ];
  }
}
