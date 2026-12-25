import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/models/layer_effects.dart';
import 'package:peel_studio/models/layer_model.dart';
import 'package:peel_studio/models/project_model.dart';
import 'package:peel_studio/services/svg_exporter.dart';
import 'package:peel_studio/widgets/layered_canvas.dart';

/// Valid 1x1 transparent PNG encoded as base64 for deterministic image tests.
const String _validPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';

StudioProject _buildProject(List<CanvasLayer> layers) {
  return StudioProject(
    id: 'b8-canvas-test',
    title: 'Build 8 Effects Test',
    preset: AspectPreset.square1x1,
    backgroundColor: const Color(0xFFFFFFFF),
    updatedAt: DateTime.utc(2026, 12, 24),
    layers: layers,
  );
}

Widget _wrapCanvas({
  required StudioProject project,
  String? selectedLayerId,
  Set<String> selectedLayerIds = const <String>{},
  GlobalKey? repaintKey,
  double canvasSize = 540,
  bool interactive = true,
  bool exportMode = false,
  bool compareOriginal = false,
}) {
  return MaterialApp(
    home: Scaffold(
      body: SizedBox(
        width: canvasSize,
        height: canvasSize,
        child: LayeredCanvas(
          project: project,
          selectedLayerId: selectedLayerId,
          selectedLayerIds: selectedLayerIds,
          repaintKey: repaintKey,
          interactive: interactive,
          exportMode: exportMode,
          compareOriginal: compareOriginal,
          onSelectLayer: (_) {},
          onBeginGesture: () {},
          onMoveLayer: (_, __, ___) {},
          onResizeLayer: (_, __, ___) {},
          onRotateLayer: (_, __) {},
        ),
      ),
    ),
  );
}

Future<({Uint8List rgba, int width, int height})> _captureBoundaryRgba(
  WidgetTester tester,
  GlobalKey repaintKey,
) async {
  return (await tester.runAsync(() async {
    final RenderRepaintBoundary boundary =
        repaintKey.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final ui.Image image = await boundary.toImage(pixelRatio: 1.0);
    final int width = image.width;
    final int height = image.height;
    final ByteData? byteData =
        await image.toByteData(format: ui.ImageByteFormat.rawRgba);
    image.dispose();
    return (
      rgba: byteData!.buffer.asUint8List(),
      width: width,
      height: height,
    );
  }))!;
}

({int r, int g, int b, int a}) _readPixel(
  Uint8List rgba,
  int width,
  int x,
  int y,
) {
  final int offset = ((y * width) + x) * 4;
  return (
    r: rgba[offset],
    g: rgba[offset + 1],
    b: rgba[offset + 2],
    a: rgba[offset + 3],
  );
}

Future<Uint8List> _createHalfTransparentHalfWhitePng() async {
  final ui.PictureRecorder recorder = ui.PictureRecorder();
  final ui.Canvas canvas = ui.Canvas(recorder);
  // Left half (0..32) remains fully transparent; right half (32..64) is opaque white.
  canvas.drawRect(
    const Rect.fromLTWH(32, 0, 32, 64),
    Paint()..color = const Color(0xFFFFFFFF),
  );
  final ui.Picture picture = recorder.endRecording();
  final ui.Image img = await picture.toImage(64, 64);
  final ByteData? pngData =
      await img.toByteData(format: ui.ImageByteFormat.png);
  img.dispose();
  picture.dispose();
  return pngData!.buffer.asUint8List();
}

void main() {
  const SvgExporter exporter = SvgExporter();

  group('SvgExporter Build 1.0 (8) nondestructive effects', () {
    test('emits isolation: isolate on root <svg> and mix-blend-mode for all non-normal blend modes', () {
      final List<CanvasLayer> layers = <CanvasLayer>[
        for (final LayerBlendMode mode in LayerBlendMode.values)
          CanvasLayer(
            id: 'blend-${mode.name}',
            name: 'Blend ${mode.label}',
            type: LayerType.shape,
            x: 20,
            y: 20,
            width: 120,
            height: 120,
            effects: LayerEffects(blendMode: mode),
          ),
      ];

      final String svg = exporter.exportProject(_buildProject(layers));

      expect(svg, contains('style="isolation: isolate"'));
      expect(svg, isNot(contains('mix-blend-mode: normal')));
      for (final LayerBlendMode mode in LayerBlendMode.values) {
        if (mode == LayerBlendMode.normal) continue;
        expect(svg, contains('style="mix-blend-mode: ${mode.svgBlendMode}"'));
      }
    });

    test('exports <feColorMatrix> for all filter presets including duotone and color adjustments', () {
      for (final LayerFilterPreset preset in LayerFilterPreset.values) {
        if (preset == LayerFilterPreset.none) continue;
        final StudioProject project = _buildProject(
          <CanvasLayer>[
            CanvasLayer(
              id: 'preset-${preset.name}',
              name: preset.label,
              type: LayerType.image,
              x: 0,
              y: 0,
              width: 300,
              height: 300,
              imagePngBase64: _validPngBase64,
              effects: LayerEffects(
                preset: preset,
                presetStrength: 0.85,
                duotoneDark: const Color(0xFF1E1B4B),
                duotoneLight: const Color(0xFFF5B800),
              ),
            ),
          ],
        );
        final String svg = exporter.exportProject(project);
        expect(svg, contains('<defs>'), reason: 'preset ${preset.name}');
        expect(
          svg,
          contains('<filter id="fx-preset-${preset.name}"'),
          reason: 'preset ${preset.name}',
        );
        expect(
          svg,
          contains('<feColorMatrix '),
          reason: 'preset ${preset.name}',
        );
        expect(
          svg,
          contains('filter="url(#fx-preset-${preset.name})"'),
          reason: 'preset ${preset.name}',
        );
      }

      final StudioProject adjustedProject = _buildProject(
        const <CanvasLayer>[
          CanvasLayer(
            id: 'adj-layer',
            name: 'Adjusted Image',
            type: LayerType.image,
            x: 10,
            y: 10,
            width: 240,
            height: 240,
            imagePngBase64: _validPngBase64,
            effects: LayerEffects(
              adjustments: LayerAdjustments(
                brightness: 0.2,
                contrast: 0.25,
                saturation: 0.3,
                vibrance: 0.2,
                warmth: 0.15,
                tint: -0.1,
                hue: 25.0,
                highlights: 0.1,
                shadows: -0.1,
                fade: 0.12,
                blur: 6.0,
                vignette: 0.5,
              ),
            ),
          ),
        ],
      );

      final String adjSvg = exporter.exportProject(adjustedProject);
      expect(adjSvg, contains('<feColorMatrix '));
      expect(adjSvg, contains('<feGaussianBlur '));
      expect(adjSvg, contains('stdDeviation="6"'));
      expect(adjSvg, contains('<radialGradient id="vignette-adj-layer"'));
      expect(adjSvg, contains('<rect id="vignette-rect-adj-layer"'));
      expect(adjSvg, contains('fill="url(#vignette-adj-layer)"'));
      expect(adjSvg, contains('<feImage href="#vignette-rect-adj-layer"'));
      expect(adjSvg, contains('<feComposite '));
      expect(adjSvg, contains('operator="atop"'));
      // Vignette must be alpha-masked in <defs>/<filter>, never painted as a raw <rect> inside <g>.
      final String layerGroup = adjSvg.substring(adjSvg.indexOf('<g id="adj-layer"'));
      expect(layerGroup, isNot(contains('url(#vignette-adj-layer)')));
    });

    test('exports <feDropShadow> for shadow and glow and <linearGradient> for shape gradient', () {
      final StudioProject project = _buildProject(
        const <CanvasLayer>[
          CanvasLayer(
            id: 'grad-card',
            name: 'Gradient Card',
            type: LayerType.shape,
            x: 80,
            y: 80,
            width: 400,
            height: 260,
            shapeKind: ShapeKind.roundedCard,
            effects: LayerEffects(
              shadow: LayerShadow(
                enabled: true,
                color: Color(0xFF111827),
                opacity: 0.4,
                offsetX: 6.0,
                offsetY: 12.0,
                blur: 16.0,
              ),
              glow: LayerGlow(
                enabled: true,
                color: Color(0xFFF5B800),
                opacity: 0.7,
                blur: 20.0,
                spread: 4.0,
              ),
              shapeGradient: ShapeGradientFill(
                enabled: true,
                startColor: Color(0xFFF5B800),
                endColor: Color(0xFF4F46E5),
                angleDegrees: 135.0,
              ),
            ),
          ),
        ],
      );

      final String svg = exporter.exportProject(project);

      expect(svg, contains('<linearGradient id="grad-grad-card"'));
      expect(svg, contains('stop-color="#F5B800"'));
      expect(svg, contains('stop-color="#4F46E5"'));
      expect(svg, contains('fill="url(#grad-grad-card)"'));
      expect(svg, contains('<feDropShadow '));
      expect(svg, contains('dx="6" dy="12"'));
      expect(svg, contains('flood-color="#F5B800"'));
      expect(svg, contains('flood-color="#111827"'));
    });

    test('exports all 7 TextEffectStyle modes while keeping <text> live', () {
      final StudioProject project = _buildProject(
        const <CanvasLayer>[
          CanvasLayer(
            id: 'txt-lift',
            name: 'Lift',
            type: LayerType.text,
            x: 40,
            y: 40,
            width: 300,
            height: 80,
            text: 'Lift Text',
            effects: LayerEffects(
              textEffect: LayerTextEffect(style: TextEffectStyle.lift),
            ),
          ),
          CanvasLayer(
            id: 'txt-hollow',
            name: 'Hollow',
            type: LayerType.text,
            x: 40,
            y: 120,
            width: 300,
            height: 80,
            text: 'Hollow Text',
            fillColor: Color(0xFF111827),
            effects: LayerEffects(
              textEffect: LayerTextEffect(
                style: TextEffectStyle.hollow,
                thickness: 3.0,
              ),
            ),
          ),
          CanvasLayer(
            id: 'txt-outline',
            name: 'Outline',
            type: LayerType.text,
            x: 40,
            y: 200,
            width: 300,
            height: 80,
            text: 'Outline Text',
            effects: LayerEffects(
              textEffect: LayerTextEffect(
                style: TextEffectStyle.outline,
                color: Color(0xFF4F46E5),
                thickness: 2.5,
              ),
            ),
          ),
          CanvasLayer(
            id: 'txt-echo',
            name: 'Echo',
            type: LayerType.text,
            x: 40,
            y: 280,
            width: 300,
            height: 80,
            text: 'Echo Text',
            effects: LayerEffects(
              textEffect: LayerTextEffect(
                style: TextEffectStyle.echo,
                offset: 8.0,
              ),
            ),
          ),
          CanvasLayer(
            id: 'txt-neon',
            name: 'Neon',
            type: LayerType.text,
            x: 40,
            y: 360,
            width: 300,
            height: 80,
            text: 'Neon Text',
            effects: LayerEffects(
              textEffect: LayerTextEffect(
                style: TextEffectStyle.neon,
                color: Color(0xFF4F46E5),
                secondaryColor: Color(0xFFF5B800),
              ),
            ),
          ),
          CanvasLayer(
            id: 'txt-bg',
            name: 'Highlight',
            type: LayerType.text,
            x: 40,
            y: 440,
            width: 300,
            height: 80,
            text: 'Highlight Text',
            effects: LayerEffects(
              textEffect: LayerTextEffect(
                style: TextEffectStyle.background,
                color: Color(0xFFF5B800),
                backgroundRadius: 14.0,
              ),
            ),
          ),
          CanvasLayer(
            id: 'txt-curve',
            name: 'Curve',
            type: LayerType.text,
            x: 40,
            y: 540,
            width: 360,
            height: 120,
            text: 'Curved Live Text',
            effects: LayerEffects(
              textEffect: LayerTextEffect(
                style: TextEffectStyle.curve,
                curveAmount: 0.6,
              ),
            ),
          ),
        ],
      );

      final String svg = exporter.exportProject(project);

      // Lift & Neon filters
      expect(svg, contains('filter="url(#fx-txt-lift)"'));
      expect(svg, contains('filter="url(#fx-txt-neon)"'));
      // Hollow
      expect(svg, contains('fill="none" stroke="#111827" stroke-width="3"'));
      // Outline
      expect(svg, contains('paint-order="stroke fill"'));
      // Echo produces multiple live <text> nodes containing Echo Text
      expect('Echo Text'.allMatches(svg).length, greaterThanOrEqualTo(3));
      // Background pill <rect>
      expect(svg, contains('rx="14" fill="#F5B800"'));
      // Curved live <text><textPath>
      expect(svg, contains('<path id="curve-txt-curve"'));
      expect(svg, contains('<textPath href="#curve-txt-curve"'));
      expect(svg, contains('Curved Live Text</textPath>'));
    });

    test('escapes XML in curved/styled text, omits hidden layer defs, and rejects invalid base64', () {
      final StudioProject project = _buildProject(
        const <CanvasLayer>[
          CanvasLayer(
            id: '123 unsafe" id',
            name: 'Evil <tag> & "name"',
            type: LayerType.text,
            x: 20,
            y: 20,
            width: 400,
            height: 100,
            text: '<script>alert("x")</script> & \'y\'',
            fontFamily: 'Inter" onload="evil()',
            effects: LayerEffects(
              textEffect: LayerTextEffect(
                style: TextEffectStyle.curve,
                curveAmount: 0.5,
              ),
            ),
          ),
          CanvasLayer(
            id: 'hidden-fx',
            name: 'Hidden FX',
            type: LayerType.shape,
            x: 0,
            y: 0,
            width: 100,
            height: 100,
            visible: false,
            effects: LayerEffects(
              preset: LayerFilterPreset.noir,
              shapeGradient: ShapeGradientFill(enabled: true),
              adjustments: LayerAdjustments(blur: 8.0, vignette: 0.6),
            ),
          ),
          CanvasLayer(
            id: 'bad-img',
            name: 'Bad Base64',
            type: LayerType.image,
            x: 0,
            y: 0,
            width: 100,
            height: 100,
            imagePngBase64: '!!!invalid"><script>',
            cropLeft: 0.2,
          ),
        ],
      );

      final String svg = exporter.exportProject(project);

      expect(svg, isNot(contains('<script>')));
      expect(svg, isNot(contains('onload="evil()"')));
      expect(
        svg,
        contains('&lt;script&gt;alert(&quot;x&quot;)&lt;/script&gt; &amp; &apos;y&apos;'),
      );
      expect(svg, isNot(contains('hidden-fx')));
      expect(svg, isNot(contains('crop-bad-img')));
      expect(svg, isNot(contains('selection-outline')));
      expect(svg, isNot(contains('resize-handle')));
    });
  });

  group('LayeredCanvas Build 1.0 (8) compositing', () {
    testWidgets('composites color matrix, blur, vignette, shadow, glow, blend mode, and isolates sibling layers', (
      WidgetTester tester,
    ) async {
      final StudioProject project = _buildProject(
        const <CanvasLayer>[
          CanvasLayer(
            id: 'fx-image',
            name: 'Styled Cutout',
            type: LayerType.image,
            x: 40,
            y: 40,
            width: 220,
            height: 220,
            imagePngBase64: _validPngBase64,
            effects: LayerEffects(
              preset: LayerFilterPreset.duotone,
              presetStrength: 0.9,
              duotoneDark: Color(0xFF111827),
              duotoneLight: Color(0xFFF5B800),
              adjustments: LayerAdjustments(
                brightness: 0.15,
                contrast: 0.2,
                blur: 4.0,
                vignette: 0.5,
              ),
              shadow: LayerShadow(enabled: true, opacity: 0.45, blur: 12.0),
              glow: LayerGlow(enabled: true, opacity: 0.6, blur: 16.0, spread: 3.0),
            ),
          ),
          CanvasLayer(
            id: 'fx-blended',
            name: 'Blended Cutout',
            type: LayerType.shape,
            x: 40,
            y: 300,
            width: 180,
            height: 180,
            effects: LayerEffects(
              preset: LayerFilterPreset.vivid,
              adjustments: LayerAdjustments(blur: 3.0, vignette: 0.4),
              blendMode: LayerBlendMode.multiply,
            ),
          ),
          CanvasLayer(
            id: 'plain-shape',
            name: 'Plain Sibling',
            type: LayerType.shape,
            x: 320,
            y: 40,
            width: 180,
            height: 180,
          ),
        ],
      );

      await tester.pumpWidget(
        _wrapCanvas(project: project, selectedLayerId: 'fx-image'),
      );

      // Styled normal-blend layer has all widget compositing nodes
      expect(
        find.byKey(const ValueKey<String>('color-filter-fx-image')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('blur-filter-fx-image')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('vignette-overlay-fx-image')),
        findsOneWidget,
      );
      expect(
        tester
            .widget<ShaderMask>(
              find.byKey(const ValueKey<String>('vignette-overlay-fx-image')),
            )
            .blendMode,
        BlendMode.srcATop,
      );
      expect(
        find.byKey(const ValueKey<String>('layer-shadow-fx-image')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('layer-glow-fx-image')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('blend-layer-fx-image')),
        findsNothing,
      );

      // Non-normal blend layer uses single-pass _BlendModeLayer
      expect(
        find.byKey(const ValueKey<String>('blend-layer-fx-blended')),
        findsOneWidget,
      );

      // Plain sibling layer is completely isolated (no effect wrappers)
      expect(
        find.byKey(const ValueKey<String>('color-filter-plain-shape')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('blur-filter-plain-shape')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('vignette-overlay-plain-shape')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('layer-shadow-plain-shape')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('layer-glow-plain-shape')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('blend-layer-plain-shape')),
        findsNothing,
      );
    });

    testWidgets('renders shape LinearGradient when shapeGradient.enabled is true', (
      WidgetTester tester,
    ) async {
      final StudioProject project = _buildProject(
        const <CanvasLayer>[
          CanvasLayer(
            id: 'grad-shape',
            name: 'Gradient Pill',
            type: LayerType.shape,
            x: 60,
            y: 60,
            width: 300,
            height: 120,
            shapeKind: ShapeKind.pillBadge,
            effects: LayerEffects(
              shapeGradient: ShapeGradientFill(
                enabled: true,
                startColor: Color(0xFFF5B800),
                endColor: Color(0xFF4F46E5),
                angleDegrees: 90.0,
              ),
            ),
          ),
        ],
      );

      await tester.pumpWidget(
        _wrapCanvas(project: project, selectedLayerId: 'grad-shape'),
      );

      final bool hasGradient = tester
          .widgetList<Container>(
            find.descendant(
              of: find.byType(LayeredCanvas),
              matching: find.byType(Container),
            ),
          )
          .any((Container c) {
            final Decoration? dec = c.decoration;
            return dec is BoxDecoration && dec.gradient is LinearGradient;
          });
      expect(hasGradient, isTrue);
    });

    testWidgets('renders all 7 live TextEffectStyle modes on LayeredCanvas', (
      WidgetTester tester,
    ) async {
      final StudioProject project = _buildProject(
        const <CanvasLayer>[
          CanvasLayer(
            id: 't-lift',
            name: 'Lift',
            type: LayerType.text,
            x: 10,
            y: 10,
            width: 240,
            height: 60,
            text: 'Lift',
            effects: LayerEffects(
              textEffect: LayerTextEffect(style: TextEffectStyle.lift),
            ),
          ),
          CanvasLayer(
            id: 't-hollow',
            name: 'Hollow',
            type: LayerType.text,
            x: 10,
            y: 80,
            width: 240,
            height: 60,
            text: 'Hollow',
            effects: LayerEffects(
              textEffect: LayerTextEffect(style: TextEffectStyle.hollow),
            ),
          ),
          CanvasLayer(
            id: 't-outline',
            name: 'Outline',
            type: LayerType.text,
            x: 10,
            y: 150,
            width: 240,
            height: 60,
            text: 'Outline',
            effects: LayerEffects(
              textEffect: LayerTextEffect(style: TextEffectStyle.outline),
            ),
          ),
          CanvasLayer(
            id: 't-echo',
            name: 'Echo',
            type: LayerType.text,
            x: 10,
            y: 220,
            width: 240,
            height: 60,
            text: 'Echo',
            effects: LayerEffects(
              textEffect: LayerTextEffect(style: TextEffectStyle.echo),
            ),
          ),
          CanvasLayer(
            id: 't-neon',
            name: 'Neon',
            type: LayerType.text,
            x: 10,
            y: 290,
            width: 240,
            height: 60,
            text: 'Neon',
            effects: LayerEffects(
              textEffect: LayerTextEffect(style: TextEffectStyle.neon),
            ),
          ),
          CanvasLayer(
            id: 't-bg',
            name: 'Background',
            type: LayerType.text,
            x: 10,
            y: 360,
            width: 240,
            height: 60,
            text: 'Highlight',
            effects: LayerEffects(
              textEffect: LayerTextEffect(style: TextEffectStyle.background),
            ),
          ),
          CanvasLayer(
            id: 't-curve',
            name: 'Curve',
            type: LayerType.text,
            x: 10,
            y: 430,
            width: 300,
            height: 90,
            text: 'Curved Arc',
            effects: LayerEffects(
              textEffect: LayerTextEffect(
                style: TextEffectStyle.curve,
                curveAmount: 0.55,
              ),
            ),
          ),
        ],
      );

      await tester.pumpWidget(_wrapCanvas(project: project));

      final Text liftText = tester.widget<Text>(find.text('Lift'));
      expect(liftText.style?.shadows, isNotEmpty);

      final Text hollowText = tester.widget<Text>(find.text('Hollow'));
      expect(hollowText.style?.foreground?.style, PaintingStyle.stroke);

      expect(find.text('Outline'), findsOneWidget);
      expect(find.text('Echo'), findsOneWidget);

      final Text neonText = tester.widget<Text>(find.text('Neon'));
      expect(neonText.style?.shadows?.length, 2);

      expect(find.text('Highlight'), findsOneWidget);
      expect(
        find.byKey(const ValueKey<String>('text-bg-pill-t-bg')),
        findsOneWidget,
      );

      expect(
        find.byKey(const ValueKey<String>('curved-text-t-curve')),
        findsOneWidget,
      );
    });

    testWidgets('compareOriginal: true suppresses effects only on selected layer; exportMode: true always renders effects with zero chrome', (
      WidgetTester tester,
    ) async {
      final StudioProject project = _buildProject(
        const <CanvasLayer>[
          CanvasLayer(
            id: 'selected-fx',
            name: 'Selected FX',
            type: LayerType.shape,
            x: 40,
            y: 40,
            width: 200,
            height: 200,
            effects: LayerEffects(
              preset: LayerFilterPreset.vivid,
              adjustments: LayerAdjustments(blur: 5.0, vignette: 0.4),
              shadow: LayerShadow(enabled: true),
              blendMode: LayerBlendMode.overlay,
            ),
          ),
          CanvasLayer(
            id: 'other-fx',
            name: 'Other FX',
            type: LayerType.shape,
            x: 300,
            y: 40,
            width: 200,
            height: 200,
            effects: LayerEffects(
              preset: LayerFilterPreset.cinema,
              blendMode: LayerBlendMode.screen,
            ),
          ),
        ],
      );

      // 1. compareOriginal: true suppresses effects on selected-fx only
      await tester.pumpWidget(
        _wrapCanvas(
          project: project,
          selectedLayerId: 'selected-fx',
          compareOriginal: true,
          exportMode: false,
        ),
      );

      expect(
        find.byKey(const ValueKey<String>('color-filter-selected-fx')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('blur-filter-selected-fx')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('layer-shadow-selected-fx')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('blend-layer-selected-fx')),
        findsNothing,
      );
      // Unselected layer retains its effects
      expect(
        find.byKey(const ValueKey<String>('blend-layer-other-fx')),
        findsOneWidget,
      );

      // 2. exportMode: true ALWAYS renders effects (even when compareOriginal: true)
      //    and renders ZERO selection outlines, handles, or snap guides.
      await tester.pumpWidget(
        _wrapCanvas(
          project: project,
          selectedLayerId: 'selected-fx',
          selectedLayerIds: const <String>{'selected-fx'},
          compareOriginal: true,
          exportMode: true,
        ),
      );

      expect(
        find.byKey(const ValueKey<String>('blend-layer-selected-fx')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('blend-layer-other-fx')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('selection-outline-selected-fx')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('resize-handle-selected-fx')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('rotate-handle-selected-fx')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('snap-guide-vertical')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('snap-guide-horizontal')),
        findsNothing,
      );
    });
  });

  group('LayeredCanvas Build 1.0 (8) pixel verification', () {
    testWidgets(
      'LayerBlendMode.multiply vs LayerBlendMode.normal produces distinct expected blended RGB pixels',
      (WidgetTester tester) async {
        final GlobalKey normalKey = GlobalKey();
        final StudioProject normalProject = _buildProject(
          const <CanvasLayer>[
            CanvasLayer(
              id: 'bg-cyan',
              name: 'Cyan Base',
              type: LayerType.shape,
              shapeKind: ShapeKind.rectangle,
              x: 0,
              y: 0,
              width: 1080,
              height: 1080,
              fillColor: Color(0xFF00FFFF),
            ),
            CanvasLayer(
              id: 'fg-yellow',
              name: 'Yellow Overlay',
              type: LayerType.shape,
              shapeKind: ShapeKind.rectangle,
              x: 0,
              y: 0,
              width: 1080,
              height: 1080,
              fillColor: Color(0xFFFFFF00),
              effects: LayerEffects(blendMode: LayerBlendMode.normal),
            ),
          ],
        );

        await tester.pumpWidget(
          _wrapCanvas(
            project: normalProject,
            repaintKey: normalKey,
            canvasSize: 200,
            exportMode: true,
          ),
        );
        await tester.pump();
        final ({Uint8List rgba, int width, int height}) normalCapture =
            await _captureBoundaryRgba(tester, normalKey);
        final ({int r, int g, int b, int a}) normalCenter = _readPixel(
          normalCapture.rgba,
          normalCapture.width,
          normalCapture.width ~/ 2,
          normalCapture.height ~/ 2,
        );

        final GlobalKey multiplyKey = GlobalKey();
        final StudioProject multiplyProject = _buildProject(
          const <CanvasLayer>[
            CanvasLayer(
              id: 'bg-cyan',
              name: 'Cyan Base',
              type: LayerType.shape,
              shapeKind: ShapeKind.rectangle,
              x: 0,
              y: 0,
              width: 1080,
              height: 1080,
              fillColor: Color(0xFF00FFFF),
            ),
            CanvasLayer(
              id: 'fg-yellow',
              name: 'Yellow Overlay',
              type: LayerType.shape,
              shapeKind: ShapeKind.rectangle,
              x: 0,
              y: 0,
              width: 1080,
              height: 1080,
              fillColor: Color(0xFFFFFF00),
              effects: LayerEffects(blendMode: LayerBlendMode.multiply),
            ),
          ],
        );

        await tester.pumpWidget(
          _wrapCanvas(
            project: multiplyProject,
            repaintKey: multiplyKey,
            canvasSize: 200,
            exportMode: true,
          ),
        );
        await tester.pump();
        final ({Uint8List rgba, int width, int height}) multiplyCapture =
            await _captureBoundaryRgba(tester, multiplyKey);
        final ({int r, int g, int b, int a}) multiplyCenter = _readPixel(
          multiplyCapture.rgba,
          multiplyCapture.width,
          multiplyCapture.width ~/ 2,
          multiplyCapture.height ~/ 2,
        );

        // Normal: opaque yellow over cyan -> yellow (R~255, G~255, B~0)
        expect(normalCenter.r, greaterThan(230));
        expect(normalCenter.g, greaterThan(230));
        expect(normalCenter.b, lessThan(25));

        // Multiply: yellow (255,255,0) * cyan (0,255,255) -> green (R~0, G~255, B~0)
        expect(multiplyCenter.r, lessThan(25));
        expect(multiplyCenter.g, greaterThan(230));
        expect(multiplyCenter.b, lessThan(25));
        expect(multiplyCenter.r, isNot(equals(normalCenter.r)));
      },
    );

    testWidgets(
      'vignette on transparent PNG preserves background in transparent patch while darkening opaque edges',
      (WidgetTester tester) async {
        final Uint8List pngBytes = (await tester.runAsync(
          _createHalfTransparentHalfWhitePng,
        ))!;

        final GlobalKey repaintKey = GlobalKey();
        final StudioProject project = StudioProject(
          id: 'vignette-alpha-test',
          title: 'Vignette Alpha Isolation',
          preset: AspectPreset.square1x1,
          backgroundColor: const Color(0xFFFF3333),
          updatedAt: DateTime.utc(2026, 12, 24),
          layers: <CanvasLayer>[
            CanvasLayer(
              id: 'half-alpha-png',
              name: 'Cutout PNG',
              type: LayerType.image,
              x: 0,
              y: 0,
              width: 1080,
              height: 1080,
              imageBytes: pngBytes,
              effects: const LayerEffects(
                adjustments: LayerAdjustments(vignette: 0.8),
              ),
            ),
          ],
        );

        await tester.pumpWidget(
          _wrapCanvas(
            project: project,
            repaintKey: repaintKey,
            canvasSize: 200,
            exportMode: true,
          ),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();

        final ({Uint8List rgba, int width, int height}) capture =
            await _captureBoundaryRgba(tester, repaintKey);
        final int midY = capture.height ~/ 2;

        // Left edge (transparent patch): background #FF3333 must remain un-darkened.
        final ({int r, int g, int b, int a}) transparentEdge =
            _readPixel(capture.rgba, capture.width, 8, midY);
        expect(transparentEdge.r, greaterThan(240));
        expect(transparentEdge.g, inInclusiveRange(35, 70));
        expect(transparentEdge.b, inInclusiveRange(35, 70));

        // Center-right (opaque white near center): remains bright white.
        final ({int r, int g, int b, int a}) opaqueCenter = _readPixel(
          capture.rgba,
          capture.width,
          (capture.width ~/ 2) + 8,
          midY,
        );
        expect(opaqueCenter.r, greaterThan(235));
        expect(opaqueCenter.g, greaterThan(235));
        expect(opaqueCenter.b, greaterThan(235));

        // Far-right edge (opaque white at edge): visibly darkened by vignette.
        final ({int r, int g, int b, int a}) opaqueEdge =
            _readPixel(capture.rgba, capture.width, capture.width - 8, midY);
        expect(opaqueEdge.r, lessThan(210));
        expect(opaqueEdge.g, lessThan(210));
        expect(opaqueEdge.b, lessThan(210));
        expect(opaqueEdge.r, lessThan(opaqueCenter.r - 30));
      },
    );

    testWidgets(
      'combining blendMode with blur, color matrix, vignette, and opacity renders toImage without unbalanced saveLayer',
      (WidgetTester tester) async {
        final GlobalKey repaintKey = GlobalKey();
        final StudioProject project = _buildProject(
          const <CanvasLayer>[
            CanvasLayer(
              id: 'stacked-compositing',
              name: 'Stacked Compositing',
              type: LayerType.shape,
              x: 100,
              y: 100,
              width: 600,
              height: 600,
              opacity: 0.75,
              effects: LayerEffects(
                preset: LayerFilterPreset.duotone,
                adjustments: LayerAdjustments(blur: 4.0, vignette: 0.6),
                shadow: LayerShadow(enabled: true),
                blendMode: LayerBlendMode.multiply,
              ),
            ),
          ],
        );

        await tester.pumpWidget(
          _wrapCanvas(
            project: project,
            repaintKey: repaintKey,
            canvasSize: 200,
            exportMode: true,
          ),
        );
        await tester.pump();

        final ({Uint8List rgba, int width, int height}) capture =
            await _captureBoundaryRgba(tester, repaintKey);
        expect(capture.width, greaterThan(0));
        expect(capture.height, greaterThan(0));
        expect(capture.rgba.length, equals(capture.width * capture.height * 4));
      },
    );

    testWidgets(
      'LayerBlendMode.multiply combined with brightness color matrix and blur still blends to green over cyan',
      (WidgetTester tester) async {
        final GlobalKey repaintKey = GlobalKey();
        final StudioProject project = _buildProject(
          const <CanvasLayer>[
            CanvasLayer(
              id: 'bg-cyan',
              name: 'Cyan Base',
              type: LayerType.shape,
              shapeKind: ShapeKind.rectangle,
              x: 0,
              y: 0,
              width: 1080,
              height: 1080,
              fillColor: Color(0xFF00FFFF),
            ),
            CanvasLayer(
              id: 'fg-yellow-fx',
              name: 'Yellow Filtered Multiply',
              type: LayerType.shape,
              shapeKind: ShapeKind.rectangle,
              x: 0,
              y: 0,
              width: 1080,
              height: 1080,
              fillColor: Color(0xFFFFFF00),
              effects: LayerEffects(
                adjustments: LayerAdjustments(
                  brightness: 0.15,
                  blur: 2.0,
                ),
                blendMode: LayerBlendMode.multiply,
              ),
            ),
          ],
        );

        await tester.pumpWidget(
          _wrapCanvas(
            project: project,
            repaintKey: repaintKey,
            canvasSize: 200,
            exportMode: true,
          ),
        );
        await tester.pump();

        final ({Uint8List rgba, int width, int height}) capture =
            await _captureBoundaryRgba(tester, repaintKey);
        final ({int r, int g, int b, int a}) center = _readPixel(
          capture.rgba,
          capture.width,
          capture.width ~/ 2,
          capture.height ~/ 2,
        );

        // Must multiply with cyan -> green (low R, high G, low B), NOT revert to yellow!
        expect(center.r, lessThan(25));
        expect(center.g, greaterThan(230));
        expect(center.b, lessThan(90));
      },
    );

    testWidgets(
      'LayerBlendMode.multiply combined with vignette and shadow on transparent PNG preserves alpha isolation',
      (WidgetTester tester) async {
        final Uint8List pngBytes = (await tester.runAsync(
          _createHalfTransparentHalfWhitePng,
        ))!;

        final GlobalKey repaintKey = GlobalKey();
        final StudioProject project = StudioProject(
          id: 'multiply-vignette-shadow-alpha',
          title: 'Multiply Vignette Shadow Alpha Isolation',
          preset: AspectPreset.square1x1,
          backgroundColor: const Color(0xFFFF3333),
          updatedAt: DateTime.utc(2026, 12, 24),
          layers: <CanvasLayer>[
            CanvasLayer(
              id: 'half-alpha-multiply',
              name: 'Blended Cutout PNG',
              type: LayerType.image,
              x: 0,
              y: 0,
              width: 1080,
              height: 1080,
              imageBytes: pngBytes,
              effects: const LayerEffects(
                adjustments: LayerAdjustments(vignette: 0.8),
                shadow: LayerShadow(
                  enabled: true,
                  color: Color(0xFF111827),
                  opacity: 0.4,
                  offsetX: 0.0,
                  offsetY: 0.0,
                  blur: 4.0,
                ),
                blendMode: LayerBlendMode.multiply,
              ),
            ),
          ],
        );

        await tester.pumpWidget(
          _wrapCanvas(
            project: project,
            repaintKey: repaintKey,
            canvasSize: 200,
            exportMode: true,
          ),
        );
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();

        final ({Uint8List rgba, int width, int height}) capture =
            await _captureBoundaryRgba(tester, repaintKey);
        final int midY = capture.height ~/ 2;

        // Far-left transparent edge: background #FF3333 preserved un-darkened.
        final ({int r, int g, int b, int a}) transparentEdge =
            _readPixel(capture.rgba, capture.width, 8, midY);
        expect(transparentEdge.r, greaterThan(240));
        expect(transparentEdge.g, inInclusiveRange(35, 70));
        expect(transparentEdge.b, inInclusiveRange(35, 70));

        // Center-right opaque white multiplied with #FF3333 -> #FF3333 (high R).
        final ({int r, int g, int b, int a}) opaqueCenter = _readPixel(
          capture.rgba,
          capture.width,
          (capture.width ~/ 2) + 12,
          midY,
        );
        expect(opaqueCenter.r, greaterThan(235));

        // Far-right opaque edge: darkened by vignette before multiply.
        final ({int r, int g, int b, int a}) opaqueEdge =
            _readPixel(capture.rgba, capture.width, capture.width - 8, midY);
        expect(opaqueEdge.r, lessThan(210));
        expect(opaqueEdge.r, lessThan(opaqueCenter.r - 30));
      },
    );
  });
}
