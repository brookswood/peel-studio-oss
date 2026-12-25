import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/models/layer_model.dart';
import 'package:peel_studio/models/project_model.dart';
import 'package:peel_studio/services/svg_exporter.dart';
import 'package:peel_studio/widgets/layered_canvas.dart';

/// Valid 1x1 transparent PNG encoded as base64 for deterministic image tests.
const String _validPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';

StudioProject _buildTestProject(List<CanvasLayer> layers) {
  return StudioProject(
    id: 'b7-canvas-test',
    title: 'Build 7 Canvas Parity Test',
    preset: AspectPreset.square1x1,
    backgroundColor: const Color(0xFFFFFFFF),
    updatedAt: DateTime.utc(2026, 12, 24),
    layers: layers,
  );
}

void main() {
  const SvgExporter exporter = SvgExporter();

  group('SvgExporter Build 1.0 (7) parity', () {
    test('exports opacity, flip H/V, rotation, and group metadata', () {
      final StudioProject project = _buildTestProject(
        const <CanvasLayer>[
          CanvasLayer(
            id: 'flip-h',
            name: 'Flipped Horizontal',
            type: LayerType.shape,
            x: 100,
            y: 200,
            width: 200,
            height: 100,
            opacity: 0.45,
            flipHorizontal: true,
            groupId: 'grp-hero',
          ),
          CanvasLayer(
            id: 'flip-v-rot',
            name: 'Flipped Vertical Rotated',
            type: LayerType.shape,
            x: 300,
            y: 300,
            width: 100,
            height: 100,
            rotation: 45,
            flipVertical: true,
          ),
          CanvasLayer(
            id: 'flip-both',
            name: 'Flipped Both',
            type: LayerType.shape,
            x: 0,
            y: 0,
            width: 80,
            height: 80,
            flipHorizontal: true,
            flipVertical: true,
          ),
        ],
      );

      final String svg = exporter.exportProject(project);

      expect(svg, contains('id="flip-h"'));
      expect(svg, contains('data-group-id="grp-hero"'));
      expect(svg, contains('opacity="0.45"'));
      expect(
        svg,
        contains(
          'transform="translate(200 250) scale(-1, 1) translate(-200 -250)"',
        ),
      );
      expect(
        svg,
        contains(
          'transform="rotate(45 350 350) translate(350 350) scale(1, -1) translate(-350 -350)"',
        ),
      );
      expect(
        svg,
        contains(
          'transform="translate(40 40) scale(-1, -1) translate(-40 -40)"',
        ),
      );
    });

    test('exports rich typography properties and multi-line lineHeight', () {
      final StudioProject project = _buildTestProject(
        const <CanvasLayer>[
          CanvasLayer(
            id: 'rich-text',
            name: 'Styled Headline',
            type: LayerType.text,
            x: 80,
            y: 120,
            width: 600,
            height: 240,
            text: 'Line One\nLine Two',
            fontFamily: 'Playfair Display',
            fontSize: 50,
            fontWeight: FontWeight.w700,
            isItalic: true,
            isUnderline: true,
            lineHeight: 1.5,
            letterSpacing: 2.5,
            fillColor: Color(0xFF111827),
          ),
        ],
      );

      final String svg = exporter.exportProject(project);

      expect(svg, contains('font-family="Playfair Display, system-ui, sans-serif"'));
      expect(svg, contains('font-style="italic"'));
      expect(svg, contains('text-decoration="underline"'));
      expect(svg, contains('letter-spacing="2.50"'));
      // firstBaselineY = 120 + 50 = 170; second line = 170 + (50 * 1.5) = 245
      expect(svg, contains('<tspan x="80" y="170">Line One</tspan>'));
      expect(svg, contains('<tspan x="80" y="245">Line Two</tspan>'));
    });

    test('exports nondestructive image crop via <defs> <clipPath> and validates base64', () {
      final StudioProject project = _buildTestProject(
        const <CanvasLayer>[
          CanvasLayer(
            id: 'cropped-photo',
            name: 'Cropped Photo',
            type: LayerType.image,
            x: 100,
            y: 200,
            width: 400,
            height: 300,
            imagePngBase64: _validPngBase64,
            cropLeft: 0.25,
            cropRight: 0.25,
            cropTop: 0.0,
            cropBottom: 0.0,
          ),
          CanvasLayer(
            id: 'bad-base64',
            name: 'Corrupt Image',
            type: LayerType.image,
            x: 0,
            y: 0,
            width: 100,
            height: 100,
            imagePngBase64: 'not-valid-base64!!!"><script>',
            cropLeft: 0.1,
          ),
        ],
      );

      final String svg = exporter.exportProject(project);

      expect(svg, contains('<defs>'));
      expect(svg, contains('<clipPath id="crop-cropped-photo">'));
      expect(svg, contains('<rect x="100" y="200" width="400" height="300" />'));
      expect(svg, contains('clip-path="url(#crop-cropped-photo)"'));
      // fullW = 400 / 0.5 = 800, imgX = 100 - 0.25 * 800 = -100
      expect(svg, contains('x="-100" y="200" width="800" height="300"'));
      expect(svg, isNot(contains('crop-bad-base64')));
      expect(svg, isNot(contains('<script>')));
    });

    test('escapes XML special characters across all attributes and omits hidden layers and selection chrome', () {
      final StudioProject project = StudioProject(
        id: 'sec-proj',
        title: 'Title <tag> & "quotes" \'single\'',
        preset: AspectPreset.square1x1,
        backgroundColor: const Color(0xFFFFFFFF),
        updatedAt: DateTime.utc(2026, 12, 24),
        layers: const <CanvasLayer>[
          CanvasLayer(
            id: 'safe-text',
            name: 'Name <img onerror="x"> & \'y\'',
            type: LayerType.text,
            x: 10,
            y: 20,
            width: 300,
            height: 100,
            text: '<script>&"\'hello',
            fontFamily: 'Font" onclick="evil()',
            groupId: 'grp<1>&"2"\'3\'',
          ),
          CanvasLayer(
            id: 'hidden-cropped',
            name: 'Hidden Layer',
            type: LayerType.image,
            x: 0,
            y: 0,
            width: 100,
            height: 100,
            visible: false,
            imagePngBase64: _validPngBase64,
            cropLeft: 0.2,
          ),
        ],
      );

      final String svg = exporter.exportProject(project);

      expect(svg, isNot(contains('<script>')));
      expect(svg, isNot(contains('onclick="evil()"')));
      expect(
        svg,
        contains('&lt;script&gt;&amp;&quot;&apos;hello'),
      );
      expect(
        svg,
        contains('data-group-id="grp&lt;1&gt;&amp;&quot;2&quot;&apos;3&apos;"'),
      );
      expect(svg, isNot(contains('id="hidden-cropped"')));
      expect(svg, isNot(contains('crop-hidden-cropped')));
      expect(svg, isNot(contains('selection-outline')));
      expect(svg, isNot(contains('resize-handle')));
      expect(svg, isNot(contains('snap-guide')));
    });
  });

  group('LayeredCanvas Build 1.0 (7) widget rendering', () {
    testWidgets('renders opacity, flip H/V, typography, and cropped image', (
      WidgetTester tester,
    ) async {
      final StudioProject project = _buildTestProject(
        const <CanvasLayer>[
          CanvasLayer(
            id: 'layer-text',
            name: 'Styled Text',
            type: LayerType.text,
            x: 40,
            y: 40,
            width: 400,
            height: 120,
            text: 'Peel Studio',
            opacity: 0.6,
            flipHorizontal: true,
            flipVertical: false,
            fontFamily: 'Georgia',
            fontSize: 48,
            isItalic: true,
            isUnderline: true,
            lineHeight: 1.4,
            letterSpacing: 2.0,
          ),
          CanvasLayer(
            id: 'layer-cropped-img',
            name: 'Cropped Asset',
            type: LayerType.image,
            x: 100,
            y: 220,
            width: 300,
            height: 200,
            imagePngBase64: _validPngBase64,
            cropLeft: 0.1,
            cropTop: 0.2,
            cropRight: 0.1,
            cropBottom: 0.0,
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 540,
              height: 540,
              child: LayeredCanvas(
                project: project,
                selectedLayerId: 'layer-text',
                repaintKey: null,
                onSelectLayer: (_) {},
                onBeginGesture: () {},
                onMoveLayer: (_, __, ___) {},
                onResizeLayer: (_, __, ___) {},
                onRotateLayer: (_, __) {},
              ),
            ),
          ),
        ),
      );

      final Text textWidget = tester.widget<Text>(find.text('Peel Studio'));
      expect(textWidget.style?.fontFamily, 'Georgia');
      expect(textWidget.style?.fontStyle, FontStyle.italic);
      expect(textWidget.style?.decoration, TextDecoration.underline);
      expect(textWidget.style?.height, 1.4);
      expect(textWidget.style?.letterSpacing, closeTo(1.0, 0.01));

      final Opacity opacityWidget = tester
          .widgetList<Opacity>(
            find.descendant(
              of: find.byType(LayeredCanvas),
              matching: find.byType(Opacity),
            ),
          )
          .firstWhere((Opacity o) => (o.opacity - 0.6).abs() < 0.001);
      expect(opacityWidget.opacity, closeTo(0.6, 0.001));

      final bool hasHorizontalFlip = tester
          .widgetList<Transform>(
            find.descendant(
              of: find.byType(LayeredCanvas),
              matching: find.byType(Transform),
            ),
          )
          .any((Transform t) => t.transform.storage[0] == -1.0);
      expect(hasHorizontalFlip, isTrue);

      expect(
        find.descendant(
          of: find.byType(LayeredCanvas),
          matching: find.byType(FractionallySizedBox),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byType(LayeredCanvas),
          matching: find.byType(ClipRect),
        ),
        findsAtLeastNWidgets(1),
      );
      expect(
        find.byKey(const ValueKey<String>('selection-outline-layer-text')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('resize-handle-layer-text')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('rotate-handle-layer-text')),
        findsOneWidget,
      );
    });

    testWidgets('renders multi-select outlines and routes multi-drag + transform callbacks', (
      WidgetTester tester,
    ) async {
      final StudioProject project = _buildTestProject(
        const <CanvasLayer>[
          CanvasLayer(
            id: 'a',
            name: 'Layer A',
            type: LayerType.shape,
            x: 100,
            y: 100,
            width: 200,
            height: 200,
          ),
          CanvasLayer(
            id: 'b',
            name: 'Layer B',
            type: LayerType.shape,
            x: 400,
            y: 400,
            width: 200,
            height: 200,
          ),
        ],
      );

      int transformStarts = 0;
      int transformEnds = 0;
      double movedDx = 0;
      double movedDy = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 540,
              height: 540,
              child: LayeredCanvas(
                project: project,
                selectedLayerId: 'a',
                selectedLayerIds: const <String>{'a', 'b'},
                repaintKey: null,
                onSelectLayer: (_) {},
                onBeginGesture: () {},
                onMoveLayer: (_, __, ___) {},
                onResizeLayer: (_, __, ___) {},
                onRotateLayer: (_, __) {},
                onMoveSelectedLayers: (double dx, double dy) {
                  movedDx += dx;
                  movedDy += dy;
                },
                onTransformStart: () => transformStarts++,
                onTransformEnd: () => transformEnds++,
              ),
            ),
          ),
        ),
      );

      expect(
        find.byKey(const ValueKey<String>('selection-outline-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('selection-outline-b')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey<String>('resize-handle-a')),
        findsNothing,
      );

      final TestGesture gesture = await tester.startGesture(
        tester.getCenter(find.bySemanticsLabel('Layer A layer')),
      );
      await gesture.moveBy(const Offset(30, 20));
      await tester.pump();
      await gesture.moveBy(const Offset(30, 20));
      await tester.pump();
      await gesture.up();
      await tester.pumpAndSettle();

      expect(transformStarts, 1);
      expect(transformEnds, 1);
      expect(movedDx, greaterThan(0));
      expect(movedDy, greaterThan(0));
    });

    testWidgets('exportMode: true renders zero selection borders, handles, or snap guides', (
      WidgetTester tester,
    ) async {
      final StudioProject project = _buildTestProject(
        const <CanvasLayer>[
          CanvasLayer(
            id: 'hero',
            name: 'Hero Shape',
            type: LayerType.shape,
            x: 200,
            y: 200,
            width: 300,
            height: 300,
          ),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 540,
              height: 540,
              child: LayeredCanvas(
                project: project,
                selectedLayerId: 'hero',
                selectedLayerIds: const <String>{'hero'},
                repaintKey: null,
                interactive: true,
                exportMode: true,
                onSelectLayer: (_) {},
                onBeginGesture: () {},
                onMoveLayer: (_, __, ___) {},
                onResizeLayer: (_, __, ___) {},
                onRotateLayer: (_, __) {},
              ),
            ),
          ),
        ),
      );

      expect(
        find.byKey(const ValueKey<String>('selection-outline-hero')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('resize-handle-hero')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey<String>('rotate-handle-hero')),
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
}
