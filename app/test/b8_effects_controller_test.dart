import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/models/layer_effects.dart';
import 'package:peel_studio/models/layer_model.dart';
import 'package:peel_studio/models/project_model.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/state/studio_controller.dart';

/// Minimal valid 1x1 transparent PNG bytes.
final Uint8List _samplePngBytes = Uint8List.fromList(<int>[
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
  0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
  0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
  0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
  0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
  0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
  0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
  0x42, 0x60, 0x82,
]);

List<double> _applyMatrix(
  List<double> m,
  double r,
  double g,
  double b, [
  double a = 255.0,
]) {
  return <double>[
    m[0] * r + m[1] * g + m[2] * b + m[3] * a + m[4],
    m[5] * r + m[6] * g + m[7] * b + m[8] * a + m[9],
    m[10] * r + m[11] * g + m[12] * b + m[13] * a + m[14],
    m[15] * r + m[16] * g + m[17] * b + m[18] * a + m[19],
  ];
}

void main() {
  group('EffectColorMatrix', () {
    test('identity and multiply behave as expected', () {
      final List<double> id = EffectColorMatrix.identity();
      expect(id.length, 20);
      expect(EffectColorMatrix.isIdentityMatrix(id), isTrue);

      final List<double> composed = EffectColorMatrix.composeForEffects(
        LayerEffects.none,
      );
      expect(EffectColorMatrix.isIdentityMatrix(composed), isTrue);

      final List<double> m = EffectColorMatrix.composeForEffects(
        const LayerEffects(
          adjustments: LayerAdjustments(brightness: 0.25, contrast: 0.2),
        ),
      );
      final List<double> timesId = EffectColorMatrix.multiply(m, id);
      for (int i = 0; i < 20; i++) {
        expect(timesId[i], closeTo(m[i], 1e-6));
      }
    });

    test('all 10 presets produce valid 20-element matrices and strength blends',
        () {
      for (final LayerFilterPreset preset in LayerFilterPreset.values) {
        final List<double> full = EffectColorMatrix.composeForEffects(
          LayerEffects(preset: preset, presetStrength: 1.0),
        );
        expect(full.length, 20);
        if (preset == LayerFilterPreset.none) {
          expect(EffectColorMatrix.isIdentityMatrix(full), isTrue);
        } else {
          expect(EffectColorMatrix.isIdentityMatrix(full), isFalse);
        }

        final List<double> zero = EffectColorMatrix.composeForEffects(
          LayerEffects(preset: preset, presetStrength: 0.0),
        );
        expect(EffectColorMatrix.isIdentityMatrix(zero), isTrue);
      }

      // Strength 0.5 blends midway between identity and full sepia
      final List<double> id = EffectColorMatrix.identity();
      final List<double> fullSepia = EffectColorMatrix.composeForEffects(
        const LayerEffects(preset: LayerFilterPreset.sepia, presetStrength: 1.0),
      );
      final List<double> halfSepia = EffectColorMatrix.composeForEffects(
        const LayerEffects(preset: LayerFilterPreset.sepia, presetStrength: 0.5),
      );
      for (int i = 0; i < 20; i++) {
        expect(halfSepia[i], closeTo((id[i] + fullSepia[i]) / 2.0, 1e-6));
      }
    });

    test('duotone maps pure black to duotoneDark and pure white to duotoneLight',
        () {
      const Color dark = Color(0xFF102030);
      const Color light = Color(0xFFF5B800);
      final List<double> duotone = EffectColorMatrix.composeForEffects(
        const LayerEffects(
          preset: LayerFilterPreset.duotone,
          presetStrength: 1.0,
          duotoneDark: dark,
          duotoneLight: light,
        ),
      );

      final List<double> fromBlack = _applyMatrix(duotone, 0, 0, 0);
      expect(fromBlack[0], closeTo(0x10, 1e-3));
      expect(fromBlack[1], closeTo(0x20, 1e-3));
      expect(fromBlack[2], closeTo(0x30, 1e-3));
      expect(fromBlack[3], closeTo(255.0, 1e-3));

      final List<double> fromWhite = _applyMatrix(duotone, 255, 255, 255);
      expect(fromWhite[0], closeTo(0xF5, 1e-3));
      expect(fromWhite[1], closeTo(0xB8, 1e-3));
      expect(fromWhite[2], closeTo(0x00, 1e-3));
      expect(fromWhite[3], closeTo(255.0, 1e-3));
    });

    test('all color adjustments compose cleanly and affect matrix output', () {
      const LayerAdjustments adj = LayerAdjustments(
        brightness: 0.2,
        contrast: 0.15,
        saturation: -0.25,
        vibrance: 0.3,
        warmth: 0.2,
        tint: -0.1,
        hue: 45.0,
        highlights: 0.1,
        shadows: 0.15,
        fade: 0.1,
      );
      expect(adj.isIdentity, isFalse);
      expect(adj.hasColorAdjustment, isTrue);

      final List<double> matrix = EffectColorMatrix.composeForEffects(
        const LayerEffects(adjustments: adj),
      );
      expect(matrix.length, 20);
      expect(EffectColorMatrix.isIdentityMatrix(matrix), isFalse);
      for (final double v in matrix) {
        expect(v.isFinite, isTrue);
      }
    });

    test('toSvgFeColorMatrixValues divides translation indices 4,9,14,19 by 255',
        () {
      final List<double> matrix = <double>[
        1.0, 0.0, 0.0, 0.0, 51.0,
        0.0, 1.0, 0.0, 0.0, -25.5,
        0.0, 0.0, 1.0, 0.0, 255.0,
        0.0, 0.0, 0.0, 1.0, 0.0,
      ];
      final String svgValues =
          EffectColorMatrix.toSvgFeColorMatrixValues(matrix);
      final List<double> parsed = svgValues
          .split(' ')
          .map(double.parse)
          .toList(growable: false);
      expect(parsed.length, 20);
      expect(parsed[0], closeTo(1.0, 1e-6));
      expect(parsed[4], closeTo(51.0 / 255.0, 1e-6));
      expect(parsed[9], closeTo(-25.5 / 255.0, 1e-6));
      expect(parsed[14], closeTo(1.0, 1e-6));
      expect(parsed[19], closeTo(0.0, 1e-6));
    });
  });

  group('Serialization & Value Equality', () {
    test('LayerEffects and CanvasLayer JSON round-trip preserves all fields',
        () {
      const LayerEffects effects = LayerEffects(
        preset: LayerFilterPreset.duotone,
        presetStrength: 0.75,
        duotoneDark: Color(0xFF0F172A),
        duotoneLight: Color(0xFF38BDF8),
        adjustments: LayerAdjustments(
          brightness: 0.15,
          contrast: -0.1,
          saturation: 0.3,
          vibrance: 0.2,
          warmth: -0.25,
          tint: 0.1,
          hue: -60.0,
          highlights: 0.2,
          shadows: -0.15,
          fade: 0.08,
          blur: 6.0,
          vignette: 0.4,
        ),
        shadow: LayerShadow(
          enabled: true,
          color: Color(0xFF1E293B),
          opacity: 0.55,
          offsetX: 6.0,
          offsetY: 14.0,
          blur: 24.0,
        ),
        glow: LayerGlow(
          enabled: true,
          color: Color(0xFF4F46E5),
          opacity: 0.8,
          blur: 28.0,
          spread: 5.0,
        ),
        textEffect: LayerTextEffect(
          style: TextEffectStyle.neon,
          intensity: 0.85,
          color: Color(0xFFEC4899),
          secondaryColor: Color(0xFF0EA5E9),
          offset: 8.0,
          thickness: 3.5,
          backgroundRadius: 14.0,
          curveAmount: 0.35,
        ),
        blendMode: LayerBlendMode.softLight,
        shapeGradient: ShapeGradientFill(
          enabled: true,
          startColor: Color(0xFFF97316),
          endColor: Color(0xFFEC4899),
          angleDegrees: 90.0,
        ),
      );

      final LayerEffects decodedEffects =
          LayerEffects.fromJson(effects.toJson());
      expect(decodedEffects, equals(effects));
      expect(decodedEffects.hashCode, equals(effects.hashCode));
      expect(decodedEffects.hasColorMatrix, isTrue);
      expect(decodedEffects.hasAnyEffect, isTrue);

      final String b64 = base64Encode(_samplePngBytes);
      final CanvasLayer original = CanvasLayer(
        id: 'layer-rt-1',
        name: 'Hero Photo',
        type: LayerType.image,
        x: 42.5,
        y: 88.0,
        width: 400.0,
        height: 300.0,
        rotation: 12.5,
        visible: true,
        locked: false,
        fillColor: const Color(0xFF111827),
        strokeColor: const Color(0xFF4F46E5),
        strokeWidth: 4.0,
        opacity: 0.85,
        shapeKind: ShapeKind.roundedCard,
        cornerRadius: 24.0,
        text: 'Sample',
        fontSize: 54.0,
        fontWeight: FontWeight.w800,
        textAlign: LayerTextAlign.center,
        imagePngBase64: b64,
        imageBytes: _samplePngBytes,
        groupId: 'grp-7',
        flipHorizontal: true,
        flipVertical: false,
        aspectRatioLocked: true,
        fontFamily: 'Space Grotesk',
        isItalic: true,
        isUnderline: true,
        lineHeight: 1.4,
        letterSpacing: 1.5,
        cropLeft: 0.1,
        cropTop: 0.05,
        cropRight: 0.1,
        cropBottom: 0.05,
        effects: effects,
      );

      final CanvasLayer roundTripped = CanvasLayer.fromJson(original.toJson());
      expect(roundTripped.id, original.id);
      expect(roundTripped.name, original.name);
      expect(roundTripped.type, original.type);
      expect(roundTripped.x, original.x);
      expect(roundTripped.y, original.y);
      expect(roundTripped.width, original.width);
      expect(roundTripped.height, original.height);
      expect(roundTripped.rotation, original.rotation);
      expect(roundTripped.opacity, original.opacity);
      expect(roundTripped.fontWeight, FontWeight.w800);
      expect(roundTripped.fontFamily, 'Space Grotesk');
      expect(roundTripped.isItalic, isTrue);
      expect(roundTripped.isUnderline, isTrue);
      expect(roundTripped.groupId, 'grp-7');
      expect(roundTripped.flipHorizontal, isTrue);
      expect(roundTripped.cropLeft, 0.1);
      expect(roundTripped.imagePngBase64, b64);
      expect(roundTripped.imageBytes, isNotNull);
      expect(roundTripped.effects, equals(effects));
    });
  });

  group('StudioController Effects, Style Clipboard & Background', () {
    test('enforces per-layer isolation and lock guards on all effect methods',
        () {
      final StudioController controller = StudioController();
      controller.createBlankProject(AspectPreset.square1x1);
      final List<CanvasLayer> layers = controller.activeProject!.layers;
      final String layerA = layers[0].id;
      final String layerB = layers[1].id;

      controller.setLayerFilterPreset(
        layerA,
        LayerFilterPreset.cinema,
        strength: 0.8,
      );
      controller.updateLayerAdjustments(
        layerA,
        const LayerAdjustments(brightness: 0.3, blur: 4.0),
      );
      controller.updateLayerShadow(
        layerA,
        const LayerShadow(enabled: true, blur: 20.0),
      );
      controller.updateLayerGlow(
        layerA,
        const LayerGlow(enabled: true, blur: 16.0),
      );
      controller.setLayerBlendMode(layerA, LayerBlendMode.multiply);
      controller.updateLayerShapeGradient(
        layerA,
        const ShapeGradientFill(enabled: true, angleDegrees: 45.0),
      );

      final CanvasLayer updatedA = controller.activeProject!.layers
          .firstWhere((CanvasLayer l) => l.id == layerA);
      final CanvasLayer untouchedB = controller.activeProject!.layers
          .firstWhere((CanvasLayer l) => l.id == layerB);

      expect(updatedA.effects.preset, LayerFilterPreset.cinema);
      expect(updatedA.effects.presetStrength, 0.8);
      expect(updatedA.effects.adjustments.brightness, 0.3);
      expect(updatedA.effects.shadow.enabled, isTrue);
      expect(updatedA.effects.glow.enabled, isTrue);
      expect(updatedA.effects.blendMode, LayerBlendMode.multiply);
      expect(updatedA.effects.shapeGradient.enabled, isTrue);
      expect(untouchedB.effects, LayerEffects.none);

      // Lock layer A and verify every effect mutator is blocked
      controller.toggleLayerLock(layerA);
      final LayerEffects frozen = updatedA.effects;

      controller.updateLayerEffects(layerA, LayerEffects.none);
      controller.setLayerFilterPreset(layerA, LayerFilterPreset.noir);
      controller.updateLayerAdjustments(layerA, LayerAdjustments.none);
      controller.updateLayerShadow(layerA, LayerShadow.none);
      controller.updateLayerGlow(layerA, LayerGlow.none);
      controller.updateLayerTextEffect(
        layerA,
        const LayerTextEffect(style: TextEffectStyle.neon),
      );
      controller.setLayerBlendMode(layerA, LayerBlendMode.screen);
      controller.updateLayerShapeGradient(layerA, ShapeGradientFill.none);
      controller.resetLayerAdjustments(layerA);
      controller.resetLayerEffects(layerA);

      final CanvasLayer stillFrozen = controller.activeProject!.layers
          .firstWhere((CanvasLayer l) => l.id == layerA);
      expect(stillFrozen.effects, equals(frozen));

      // Unlock and verify resetLayerAdjustments and resetLayerEffects work
      controller.toggleLayerLock(layerA);
      controller.resetLayerAdjustments(layerA);
      final CanvasLayer afterAdjReset = controller.activeProject!.layers
          .firstWhere((CanvasLayer l) => l.id == layerA);
      expect(afterAdjReset.effects.adjustments, LayerAdjustments.none);
      expect(afterAdjReset.effects.preset, LayerFilterPreset.cinema);

      controller.resetLayerEffects(layerA);
      final CanvasLayer afterFullReset = controller.activeProject!.layers
          .firstWhere((CanvasLayer l) => l.id == layerA);
      expect(afterFullReset.effects, LayerEffects.none);
    });

    test('single-step slider undo via beginTransformGesture/endTransformGesture',
        () {
      final StudioController controller = StudioController();
      controller.createBlankProject(AspectPreset.square1x1);
      final String layerId = controller.activeProject!.layers.first.id;

      expect(controller.canUndo, isFalse);

      controller.beginTransformGesture();
      controller.updateLayerAdjustments(
        layerId,
        const LayerAdjustments(brightness: 0.1),
      );
      controller.updateLayerAdjustments(
        layerId,
        const LayerAdjustments(brightness: 0.25),
      );
      controller.updateLayerAdjustments(
        layerId,
        const LayerAdjustments(brightness: 0.5),
      );
      controller.endTransformGesture();

      expect(
        controller.activeProject!.layers
            .firstWhere((CanvasLayer l) => l.id == layerId)
            .effects
            .adjustments
            .brightness,
        0.5,
      );
      expect(controller.canUndo, isTrue);

      // ONE undo reverts the entire drag gesture back to 0.0
      controller.undo();
      expect(
        controller.activeProject!.layers
            .firstWhere((CanvasLayer l) => l.id == layerId)
            .effects
            .adjustments
            .brightness,
        0.0,
      );
      expect(controller.canUndo, isFalse);
    });

    test('copy/paste style across compatible & incompatible layer types', () {
      final StudioController controller = StudioController();
      controller.createBlankProject(AspectPreset.square1x1);
      controller.addShapeLayer(ShapeKind.rectangle);
      controller.addTextLayer(text: 'Second Text');

      final List<CanvasLayer> layers = controller.activeProject!.layers;
      final CanvasLayer shape1 = layers[0];
      final CanvasLayer text1 = layers[1];
      final CanvasLayer shape2 = layers[2];
      final CanvasLayer text2 = layers[3];

      // Style shape1 with gradient + shadow + fillColor + opacity
      controller.selectLayer(shape1.id);
      controller.setLayerOpacity(shape1.id, 0.7);
      controller.updateLayerShapeStyle(
        shape1.id,
        fillColor: const Color(0xFF10B981),
        strokeWidth: 8.0,
        cornerRadius: 42.0,
      );
      controller.updateLayerShadow(
        shape1.id,
        const LayerShadow(enabled: true, blur: 22.0),
      );
      controller.updateLayerShapeGradient(
        shape1.id,
        const ShapeGradientFill(enabled: true, angleDegrees: 180.0),
      );
      controller.copySelectedLayerStyle();
      expect(controller.hasStyleClipboard, isTrue);

      // Paste onto compatible shape2 -> copies shape fill/stroke/radius/gradient + shadow/opacity
      controller.selectLayer(shape2.id);
      expect(controller.pasteStyleToSelectedLayers(), isTrue);
      final CanvasLayer styledShape2 = controller.activeProject!.layers
          .firstWhere((CanvasLayer l) => l.id == shape2.id);
      expect(styledShape2.opacity, 0.7);
      expect(styledShape2.fillColor, const Color(0xFF10B981));
      expect(styledShape2.strokeWidth, 8.0);
      expect(styledShape2.cornerRadius, 42.0);
      expect(styledShape2.effects.shadow.enabled, isTrue);
      expect(styledShape2.effects.shapeGradient.enabled, isTrue);

      // Paste shape style onto incompatible text1 -> copies shadow/opacity,
      // does NOT copy shapeGradient or clobber text typography/fillColor
      final Color origTextColor = text1.fillColor;
      final double origFontSize = text1.fontSize;
      controller.selectLayer(text1.id);
      expect(controller.pasteStyleToSelectedLayers(), isTrue);
      final CanvasLayer crossText1 = controller.activeProject!.layers
          .firstWhere((CanvasLayer l) => l.id == text1.id);
      expect(crossText1.opacity, 0.7);
      expect(crossText1.effects.shadow.enabled, isTrue);
      expect(crossText1.effects.shapeGradient.enabled, isFalse);
      expect(crossText1.fillColor, origTextColor);
      expect(crossText1.fontSize, origFontSize);

      // Copy from text1 with textEffect and paste onto compatible text2
      controller.updateLayerTextStyle(
        text1.id,
        fontSize: 72.0,
        isItalic: true,
        color: const Color(0xFF4F46E5),
      );
      controller.updateLayerTextEffect(
        text1.id,
        const LayerTextEffect(style: TextEffectStyle.outline, thickness: 4.0),
      );
      controller.copySelectedLayerStyle();

      controller.selectLayer(text2.id);
      expect(controller.pasteStyleToSelectedLayers(), isTrue);
      final CanvasLayer styledText2 = controller.activeProject!.layers
          .firstWhere((CanvasLayer l) => l.id == text2.id);
      expect(styledText2.fontSize, 72.0);
      expect(styledText2.isItalic, isTrue);
      expect(styledText2.fillColor, const Color(0xFF4F46E5));
      expect(styledText2.effects.textEffect.style, TextEffectStyle.outline);

      // Locked target rejects pasteStyleToSelectedLayers
      controller.toggleLayerLock(shape2.id);
      controller.selectLayer(shape2.id);
      expect(controller.pasteStyleToSelectedLayers(), isFalse);
    });

    test('style clipboard resets on signOut, local mode, and account switch',
        () {
      final StudioController controller = StudioController();
      const AuthSession userA = AuthSession(
        userId: 'user-a',
        tenantId: 'tenant-a',
        role: 'beta_user',
        isAdmin: false,
        authProvider: 'google',
        email: 'a@example.com',
        accessToken: 'tok-a',
      );
      const AuthSession userB = AuthSession(
        userId: 'user-b',
        tenantId: 'tenant-b',
        role: 'beta_user',
        isAdmin: false,
        authProvider: 'google',
        email: 'b@example.com',
        accessToken: 'tok-b',
      );

      controller.setAuthenticatedSession(userA);
      controller.createBlankProject(AspectPreset.square1x1);
      controller.copySelectedLayerStyle();
      expect(controller.hasStyleClipboard, isTrue);

      // Account switch clears style clipboard
      controller.setAuthenticatedSession(userB);
      expect(controller.hasStyleClipboard, isFalse);

      // signOut clears style clipboard
      controller.createBlankProject(AspectPreset.square1x1);
      controller.copySelectedLayerStyle();
      expect(controller.hasStyleClipboard, isTrue);
      controller.signOut();
      expect(controller.hasStyleClipboard, isFalse);
    });

    test('resizeSelectedLayersBy scales text fontSize proportionally & clamps',
        () {
      final StudioController controller = StudioController();
      controller.createBlankProject(AspectPreset.square1x1);
      final CanvasLayer textLayer = controller.activeProject!.layers
          .firstWhere((CanvasLayer l) => l.type == LayerType.text);
      final double startFontSize = textLayer.fontSize;

      controller.selectLayer(textLayer.id);
      controller.resizeSelectedLayersBy(
        scaleX: 1.5,
        scaleY: 1.5,
        anchorX: textLayer.x,
        anchorY: textLayer.y,
      );
      final CanvasLayer scaled = controller.activeProject!.layers
          .firstWhere((CanvasLayer l) => l.id == textLayer.id);
      expect(
        scaled.fontSize,
        closeTo((startFontSize * 1.5).clamp(10.0, 240.0), 1e-6),
      );

      // Extreme scale down clamps at 10.0
      controller.resizeSelectedLayersBy(
        scaleX: 0.01,
        scaleY: 0.01,
        anchorX: scaled.x,
        anchorY: scaled.y,
      );
      final CanvasLayer clampedMin = controller.activeProject!.layers
          .firstWhere((CanvasLayer l) => l.id == textLayer.id);
      expect(clampedMin.fontSize, 10.0);

      // Extreme scale up clamps at 240.0
      controller.resizeSelectedLayersBy(
        scaleX: 50.0,
        scaleY: 50.0,
        anchorX: clampedMin.x,
        anchorY: clampedMin.y,
      );
      final CanvasLayer clampedMax = controller.activeProject!.layers
          .firstWhere((CanvasLayer l) => l.id == textLayer.id);
      expect(clampedMax.fontSize, 240.0);
    });

    test('setActiveProjectBackgroundColor updates background with undo/redo',
        () {
      final StudioController controller = StudioController();
      controller.createBlankProject(AspectPreset.square1x1);
      final Color originalBg = controller.activeProject!.backgroundColor;

      controller.setActiveProjectBackgroundColor(const Color(0xFF111827));
      expect(
        controller.activeProject!.backgroundColor,
        const Color(0xFF111827),
      );
      expect(controller.canUndo, isTrue);

      controller.undo();
      expect(controller.activeProject!.backgroundColor, originalBg);

      controller.redo();
      expect(
        controller.activeProject!.backgroundColor,
        const Color(0xFF111827),
      );
    });

    test(
        'preserves layer.effects across duplicate, paste, undo, and applyLayerEditToProject',
        () {
      final StudioController controller = StudioController();
      final StudioProject project =
          controller.createBlankProject(AspectPreset.square1x1);
      expect(controller.addLocalImageLayer(_samplePngBytes), isTrue);

      final CanvasLayer imgLayer = controller.selectedLayer!;
      const LayerEffects richEffects = LayerEffects(
        preset: LayerFilterPreset.vintage,
        presetStrength: 0.9,
        adjustments: LayerAdjustments(contrast: 0.25, vignette: 0.35),
        shadow: LayerShadow(enabled: true, blur: 16.0),
        blendMode: LayerBlendMode.overlay,
      );
      controller.updateLayerEffects(imgLayer.id, richEffects);

      // Duplicate preserves effects
      controller.duplicateSelectedLayers();
      final CanvasLayer duplicated = controller.selectedLayer!;
      expect(duplicated.id, isNot(imgLayer.id));
      expect(duplicated.effects, equals(richEffects));

      // Copy + paste preserves effects
      controller.copySelectedLayers();
      controller.pasteLayers();
      final CanvasLayer pasted = controller.selectedLayer!;
      expect(pasted.effects, equals(richEffects));

      // applyLayerEditToProject preserves effects on the target image layer
      final bool applied = controller.applyLayerEditToProject(
        projectId: project.id,
        layerId: imgLayer.id,
        editedPngBase64: base64Encode(_samplePngBytes),
        jobId: 'job-edit-1',
      );
      expect(applied, isTrue);
      final CanvasLayer editedImg = controller.activeProject!.layers
          .firstWhere((CanvasLayer l) => l.id == imgLayer.id);
      expect(editedImg.effects, equals(richEffects));

      // Undo after applyLayerEditToProject still preserves richEffects
      controller.undo();
      final CanvasLayer undoneImg = controller.activeProject!.layers
          .firstWhere((CanvasLayer l) => l.id == imgLayer.id);
      expect(undoneImg.effects, equals(richEffects));
    });
  });
}
