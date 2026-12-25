import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import 'layer_effects.dart';

enum LayerType {
  shape,
  text,
  image,
}

enum ShapeKind {
  rectangle,
  roundedCard,
  circle,
  pillBadge,
}

enum LayerTextAlign {
  left,
  center,
  right,
}

enum LayerAlignDirection {
  left,
  centerHorizontal,
  right,
  top,
  centerVertical,
  bottom,
}

enum LayerDistributeAxis {
  horizontal,
  vertical,
}

/// Immutable layered canvas element supporting vector shapes, live text, and PNG raster layers.
class CanvasLayer {
  const CanvasLayer({
    required this.id,
    required this.name,
    required this.type,
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.rotation = 0.0,
    this.visible = true,
    this.locked = false,
    this.fillColor = const Color(0xFFF5B800),
    this.strokeColor = const Color(0xFF111827),
    this.strokeWidth = 0.0,
    this.opacity = 1.0,
    this.shapeKind = ShapeKind.roundedCard,
    this.cornerRadius = 18.0,
    this.text = '',
    this.fontSize = 48.0,
    this.fontWeight = FontWeight.w700,
    this.textAlign = LayerTextAlign.left,
    this.imagePngBase64,
    this.imageBytes,
    this.groupId,
    this.flipHorizontal = false,
    this.flipVertical = false,
    this.aspectRatioLocked = false,
    this.fontFamily = 'Inter',
    this.isItalic = false,
    this.isUnderline = false,
    this.lineHeight = 1.2,
    this.letterSpacing = 0.0,
    this.cropLeft = 0.0,
    this.cropTop = 0.0,
    this.cropRight = 0.0,
    this.cropBottom = 0.0,
    this.effects = LayerEffects.none,
  });

  final String id;
  final String name;
  final LayerType type;
  final double x;
  final double y;
  final double width;
  final double height;

  /// Rotation in degrees (clockwise).
  final double rotation;
  final bool visible;
  final bool locked;

  /// For shapes: fill color. For text: text color.
  final Color fillColor;
  final Color strokeColor;
  final double strokeWidth;
  final double opacity;

  // Shape properties
  final ShapeKind shapeKind;
  final double cornerRadius;

  // Text properties
  final String text;
  final double fontSize;
  final FontWeight fontWeight;
  final LayerTextAlign textAlign;
  final String fontFamily;
  final bool isItalic;
  final bool isUnderline;
  final double lineHeight;
  final double letterSpacing;

  // Image properties (for LayerType.image)
  final String? imagePngBase64;

  /// Pre-decoded PNG bytes cached for smooth 60fps canvas transforms.
  final Uint8List? imageBytes;

  // Grouping, flip, aspect lock, and non-destructive image crop properties
  final String? groupId;
  final bool flipHorizontal;
  final bool flipVertical;
  final bool aspectRatioLocked;
  final double cropLeft;
  final double cropTop;
  final double cropRight;
  final double cropBottom;

  /// Nondestructive filters, adjustments, shadows, glow, text effects, blend
  /// mode, and shape gradient fill.
  final LayerEffects effects;

  bool get hasCrop =>
      cropLeft > 0.0 || cropTop > 0.0 || cropRight > 0.0 || cropBottom > 0.0;

  TextAlign get flutterTextAlign {
    switch (textAlign) {
      case LayerTextAlign.left:
        return TextAlign.left;
      case LayerTextAlign.center:
        return TextAlign.center;
      case LayerTextAlign.right:
        return TextAlign.right;
    }
  }

  CanvasLayer copyWith({
    String? id,
    String? name,
    LayerType? type,
    double? x,
    double? y,
    double? width,
    double? height,
    double? rotation,
    bool? visible,
    bool? locked,
    Color? fillColor,
    Color? strokeColor,
    double? strokeWidth,
    double? opacity,
    ShapeKind? shapeKind,
    double? cornerRadius,
    String? text,
    double? fontSize,
    FontWeight? fontWeight,
    LayerTextAlign? textAlign,
    String? imagePngBase64,
    Uint8List? imageBytes,
    String? groupId,
    bool clearGroupId = false,
    bool? flipHorizontal,
    bool? flipVertical,
    bool? aspectRatioLocked,
    String? fontFamily,
    bool? isItalic,
    bool? isUnderline,
    double? lineHeight,
    double? letterSpacing,
    double? cropLeft,
    double? cropTop,
    double? cropRight,
    double? cropBottom,
    LayerEffects? effects,
  }) {
    return CanvasLayer(
      id: id ?? this.id,
      name: name ?? this.name,
      type: type ?? this.type,
      x: x ?? this.x,
      y: y ?? this.y,
      width: width ?? this.width,
      height: height ?? this.height,
      rotation: rotation ?? this.rotation,
      visible: visible ?? this.visible,
      locked: locked ?? this.locked,
      fillColor: fillColor ?? this.fillColor,
      strokeColor: strokeColor ?? this.strokeColor,
      strokeWidth: strokeWidth ?? this.strokeWidth,
      opacity: opacity ?? this.opacity,
      shapeKind: shapeKind ?? this.shapeKind,
      cornerRadius: cornerRadius ?? this.cornerRadius,
      text: text ?? this.text,
      fontSize: fontSize ?? this.fontSize,
      fontWeight: fontWeight ?? this.fontWeight,
      textAlign: textAlign ?? this.textAlign,
      imagePngBase64: imagePngBase64 ?? this.imagePngBase64,
      imageBytes: imageBytes ?? this.imageBytes,
      groupId: clearGroupId ? null : (groupId ?? this.groupId),
      flipHorizontal: flipHorizontal ?? this.flipHorizontal,
      flipVertical: flipVertical ?? this.flipVertical,
      aspectRatioLocked: aspectRatioLocked ?? this.aspectRatioLocked,
      fontFamily: fontFamily ?? this.fontFamily,
      isItalic: isItalic ?? this.isItalic,
      isUnderline: isUnderline ?? this.isUnderline,
      lineHeight: lineHeight ?? this.lineHeight,
      letterSpacing: letterSpacing ?? this.letterSpacing,
      cropLeft: cropLeft ?? this.cropLeft,
      cropTop: cropTop ?? this.cropTop,
      cropRight: cropRight ?? this.cropRight,
      cropBottom: cropBottom ?? this.cropBottom,
      effects: effects ?? this.effects,
    );
  }

  Map<String, dynamic> toJson() {
    return <String, dynamic>{
      'id': id,
      'name': name,
      'type': type.name,
      'x': x,
      'y': y,
      'width': width,
      'height': height,
      'rotation': rotation,
      'visible': visible,
      'locked': locked,
      'fillColor': fillColor.toARGB32(),
      'strokeColor': strokeColor.toARGB32(),
      'strokeWidth': strokeWidth,
      'opacity': opacity,
      'shapeKind': shapeKind.name,
      'cornerRadius': cornerRadius,
      'text': text,
      'fontSize': fontSize,
      'fontWeight': fontWeight.value,
      'textAlign': textAlign.name,
      'imagePngBase64': imagePngBase64,
      'groupId': groupId,
      'flipHorizontal': flipHorizontal,
      'flipVertical': flipVertical,
      'aspectRatioLocked': aspectRatioLocked,
      'fontFamily': fontFamily,
      'isItalic': isItalic,
      'isUnderline': isUnderline,
      'lineHeight': lineHeight,
      'letterSpacing': letterSpacing,
      'cropLeft': cropLeft,
      'cropTop': cropTop,
      'cropRight': cropRight,
      'cropBottom': cropBottom,
      'effects': effects.toJson(),
    };
  }

  factory CanvasLayer.fromJson(Map<String, dynamic> json) {
    final String? rawImageBase64 = json['imagePngBase64'] as String?;
    Uint8List? decodedBytes;
    if (rawImageBase64 != null && rawImageBase64.trim().isNotEmpty) {
      try {
        decodedBytes = base64Decode(rawImageBase64.trim());
      } catch (_) {
        decodedBytes = null;
      }
    }

    final Object? rawEffects = json['effects'];
    final Object? rawFamily = json['fontFamily'];
    final Object? rawGroupId = json['groupId'];

    return CanvasLayer(
      id: (json['id'] as String?) ?? '',
      name: (json['name'] as String?) ?? 'Layer',
      type: _enumFromName<LayerType>(
        json['type'],
        LayerType.values,
        LayerType.shape,
      ),
      x: _doubleFromJson(json['x'], 0.0),
      y: _doubleFromJson(json['y'], 0.0),
      width: _doubleFromJson(json['width'], 100.0),
      height: _doubleFromJson(json['height'], 100.0),
      rotation: _doubleFromJson(json['rotation'], 0.0),
      visible: json['visible'] is bool ? json['visible'] as bool : true,
      locked: json['locked'] is bool ? json['locked'] as bool : false,
      fillColor: _colorFromJson(json['fillColor'], const Color(0xFFF5B800)),
      strokeColor: _colorFromJson(json['strokeColor'], const Color(0xFF111827)),
      strokeWidth: _doubleFromJson(json['strokeWidth'], 0.0),
      opacity: _doubleFromJson(json['opacity'], 1.0).clamp(0.0, 1.0),
      shapeKind: _enumFromName<ShapeKind>(
        json['shapeKind'],
        ShapeKind.values,
        ShapeKind.roundedCard,
      ),
      cornerRadius: _doubleFromJson(json['cornerRadius'], 18.0),
      text: (json['text'] as String?) ?? '',
      fontSize: _doubleFromJson(json['fontSize'], 48.0),
      fontWeight: _fontWeightFromJson(json['fontWeight'], FontWeight.w700),
      textAlign: _enumFromName<LayerTextAlign>(
        json['textAlign'],
        LayerTextAlign.values,
        LayerTextAlign.left,
      ),
      imagePngBase64: rawImageBase64,
      imageBytes: decodedBytes,
      groupId: rawGroupId is String && rawGroupId.isNotEmpty
          ? rawGroupId
          : null,
      flipHorizontal: json['flipHorizontal'] is bool
          ? json['flipHorizontal'] as bool
          : false,
      flipVertical:
          json['flipVertical'] is bool ? json['flipVertical'] as bool : false,
      aspectRatioLocked: json['aspectRatioLocked'] is bool
          ? json['aspectRatioLocked'] as bool
          : false,
      fontFamily:
          rawFamily is String && rawFamily.isNotEmpty ? rawFamily : 'Inter',
      isItalic: json['isItalic'] is bool ? json['isItalic'] as bool : false,
      isUnderline:
          json['isUnderline'] is bool ? json['isUnderline'] as bool : false,
      lineHeight: _doubleFromJson(json['lineHeight'], 1.2),
      letterSpacing: _doubleFromJson(json['letterSpacing'], 0.0),
      cropLeft: _doubleFromJson(json['cropLeft'], 0.0),
      cropTop: _doubleFromJson(json['cropTop'], 0.0),
      cropRight: _doubleFromJson(json['cropRight'], 0.0),
      cropBottom: _doubleFromJson(json['cropBottom'], 0.0),
      effects: rawEffects is Map
          ? LayerEffects.fromJson(Map<String, dynamic>.from(rawEffects))
          : LayerEffects.none,
    );
  }

  static double _doubleFromJson(Object? raw, double fallback) {
    if (raw is num && raw.isFinite) return raw.toDouble();
    return fallback;
  }

  static Color _colorFromJson(Object? raw, Color fallback) {
    if (raw is int) return Color(raw);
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

  static T _enumFromName<T extends Enum>(
    Object? raw,
    List<T> values,
    T fallback,
  ) {
    if (raw is String) {
      for (final T value in values) {
        if (value.name == raw) return value;
      }
    }
    return fallback;
  }

  static FontWeight _fontWeightFromJson(Object? raw, FontWeight fallback) {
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
}
