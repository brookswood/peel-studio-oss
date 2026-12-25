import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/models/layer_model.dart';
import 'package:peel_studio/models/project_model.dart';
import 'package:peel_studio/screens/editor_screen.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/state/studio_controller.dart';
import 'package:peel_studio/theme/peel_theme.dart';

/// Valid 64x64 RGBA PNG containing two separated opaque squares (Indigo left,
/// Peel Gold right) with a 16px transparent gap between them.
const String _twoObjectPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAAYklEQVR42u3QsQ0AIAwDwUxHy7os'
    'xAjUgR1Il3vJvXURkiRJkvSaY2flfv+cFVk5AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAAAAoDOAJEmSpBZd4kwUkQWTqhwAAAAASUVORK5CYII=';

/// Valid 64x64 RGBA PNG containing a single solid opaque Indigo square centered
/// inside a transparent margin.
const String _singleSolidPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAEAAAABACAYAAACqaXHeAAAAY0lEQVR42u3QQREAMAjAMNTxnX8B'
    '6AABcwDpXQ0kQpKkr5fVmwYAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAAAAAAAA4DqAJOlAAwFvH5cWZeh4AAAAAElFTkSuQmCC';

class _RecordingB9Transport implements AuthHttpTransport {
  final List<String> requests = <String>[];

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    requests.add('$method ${uri.path}');
    if (method == 'GET' && uri.path.endsWith('/api/v1/quota/status')) {
      return AuthHttpResponse(
        statusCode: 200,
        body: jsonEncode(<String, Object?>{
          'daily_limit': 15,
          'daily_used': 2,
          'daily_remaining': 13,
          'reset_at': '2026-12-25T00:00:00Z',
          'monthly_global_cap': 100,
          'monthly_global_used': 12,
          'monthly_remaining': 88,
          'unit_price_configured': true,
          'generation_enabled': true,
          'fail_closed_reason': null,
        }),
      );
    }
    return const AuthHttpResponse(statusCode: 200, body: '{}');
  }
}

AuthSession _googleSession() {
  return const AuthSession(
    userId: 'google:creator-b9',
    tenantId: 'tenant:creator-b9',
    role: 'beta_creator',
    isAdmin: false,
    authProvider: 'google',
    displayName: 'B9 Creator',
    email: 'creator-b9@example.com',
    accessToken: 'google-token-b9',
    expiresAt: '2026-12-25T00:00:00Z',
  );
}

StudioProject _buildB9TestProject({
  required String imageBase64,
  bool imageLocked = false,
  String textContent = 'Line One\nLine Two\nLine Three',
}) {
  final Uint8List decodedBytes = base64Decode(imageBase64);
  return StudioProject(
    id: 'proj-b9-editor',
    title: 'B9 Split Studio Project',
    preset: AspectPreset.square1x1,
    backgroundColor: const Color(0xFFFFFFFF),
    updatedAt: DateTime.utc(2026, 12, 24, 18, 0),
    layers: <CanvasLayer>[
      // Placed at index 0 so addGeneratedProject does not auto-split on import,
      // keeping the single image layer intact for explicit Split Layer UI tests.
      CanvasLayer(
        id: 'layer-image-1',
        name: 'Hero Graphic',
        type: LayerType.image,
        x: 180,
        y: 180,
        width: 400,
        height: 400,
        locked: imageLocked,
        imagePngBase64: imageBase64,
        imageBytes: decodedBytes,
      ),
      const CanvasLayer(
        id: 'layer-shape-bg',
        name: 'Backdrop Card',
        type: LayerType.shape,
        shapeKind: ShapeKind.roundedCard,
        x: 40,
        y: 40,
        width: 300,
        height: 220,
        fillColor: Color(0xFFF5B800),
      ),
      CanvasLayer(
        id: 'layer-text-1',
        name: 'Multi Line Copy',
        type: LayerType.text,
        x: 100,
        y: 80,
        width: 560,
        height: 200,
        text: textContent,
        fontSize: 42,
        fillColor: const Color(0xFF111827),
      ),
    ],
  );
}

Future<void> _pumpEditor(
  WidgetTester tester, {
  required StudioController controller,
  required Size viewportSize,
  GenerateService? generateService,
}) async {
  tester.view.physicalSize = viewportSize;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    MaterialApp(
      theme: PeelTheme.light(),
      home: EditorScreen(
        controller: controller,
        generateService: generateService,
        onBackToProjects: () {},
        onReturnToSignIn: () {},
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

/// Taps a button that triggers a real `compute(...)` isolate (e.g. local raster
/// splitting) and polls under `tester.runAsync` until [isDone] returns true.
Future<void> _tapAndWaitForAsyncSplit(
  WidgetTester tester,
  Finder buttonFinder,
  bool Function() isDone, {
  Duration timeout = const Duration(seconds: 8),
}) async {
  await tester.ensureVisible(buttonFinder);
  await tester.pumpAndSettle();
  await tester.tap(buttonFinder);
  await tester.pump();

  final DateTime deadline = DateTime.now().add(timeout);
  while (!isDone() && DateTime.now().isBefore(deadline)) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump();
  }
  await tester.pumpAndSettle();
}

/// Performs a multi-step drag gesture across the cutout preview canvas so
/// Flutter's gesture arena resolves cleanly without slop cancellation.
Future<void> _dragNormalizedPath(
  WidgetTester tester,
  Finder canvasFinder,
  List<Offset> normalizedWaypoints,
) async {
  assert(normalizedWaypoints.length >= 2);
  await tester.ensureVisible(canvasFinder);
  await tester.pumpAndSettle();
  final Rect canvasRect = tester.getRect(canvasFinder);

  Offset toGlobal(Offset normalized) => Offset(
        canvasRect.left + canvasRect.width * normalized.dx,
        canvasRect.top + canvasRect.height * normalized.dy,
      );

  final TestGesture gesture =
      await tester.startGesture(toGlobal(normalizedWaypoints.first));
  await tester.pump();
  for (int i = 1; i < normalizedWaypoints.length; i++) {
    final Offset prev = normalizedWaypoints[i - 1];
    final Offset next = normalizedWaypoints[i];
    // Interpolate 4 intermediate steps per segment to clear touch slop cleanly.
    for (int step = 1; step <= 4; step++) {
      final double t = step / 4.0;
      final Offset interp = Offset.lerp(prev, next, t)!;
      await gesture.moveTo(toGlobal(interp));
      await tester.pump();
    }
  }
  await gesture.up();
  await tester.pumpAndSettle();
}

void main() {
  group('Build 1.0 (9) Split Layer Sheet & Editor Controls', () {
    testWidgets(
      'renders Split Layer controls and sheet with zero overflow on desktop (1280x800), phone (375x812), and narrow phone (320x640)',
      (WidgetTester tester) async {
        final List<Size> viewports = <Size>[
          const Size(1280, 800),
          const Size(375, 812),
          const Size(320, 640),
        ];

        for (final Size viewport in viewports) {
          final StudioController controller = StudioController()
            ..setAuthenticatedSession(_googleSession());
          addTearDown(controller.dispose);
          final StudioProject project =
              _buildB9TestProject(imageBase64: _twoObjectPngBase64);
          controller
            ..addGeneratedProject(project)
            ..openProject(project.id)
            ..selectLayer('layer-image-1');

          await _pumpEditor(
            tester,
            controller: controller,
            viewportSize: viewport,
          );
          expect(tester.takeException(), isNull);

          expect(
            find.byKey(const Key('editor-split-layer-button')),
            findsOneWidget,
            reason: 'Split Layer button missing on viewport $viewport',
          );

          await _tapVisible(
            tester,
            find.byKey(const Key('editor-split-layer-button')),
          );
          expect(tester.takeException(), isNull);
          expect(find.byKey(const Key('layer-split-sheet')), findsOneWidget);
          expect(find.text('0 credits (local)'), findsOneWidget);
          expect(find.byKey(const Key('split-mode-auto')), findsOneWidget);
          expect(find.byKey(const Key('split-mode-manual')), findsOneWidget);

          await _tapVisible(tester, find.byKey(const Key('split-mode-manual')));
          expect(tester.takeException(), isNull);
          expect(find.byKey(const Key('split-tool-rect')), findsOneWidget);
          expect(find.byKey(const Key('split-tool-lasso')), findsOneWidget);
          expect(find.byKey(const Key('split-cutout-canvas')), findsOneWidget);

          await _tapVisible(tester, find.byKey(const Key('split-tool-lasso')));
          expect(tester.takeException(), isNull);
          expect(find.byKey(const Key('split-undo-point')), findsOneWidget);

          await _tapVisible(
            tester,
            find.byKey(const Key('split-cancel-button')),
          );
          expect(tester.takeException(), isNull);
          expect(find.byKey(const Key('layer-split-sheet')), findsNothing);
        }
      },
    );

    testWidgets(
      'disables Split Layer when image layer is locked or multi-selected',
      (WidgetTester tester) async {
        final StudioController controller = StudioController()
          ..setAuthenticatedSession(_googleSession());
        addTearDown(controller.dispose);
        final StudioProject lockedProject = _buildB9TestProject(
          imageBase64: _twoObjectPngBase64,
          imageLocked: true,
        );
        controller
          ..addGeneratedProject(lockedProject)
          ..openProject(lockedProject.id)
          ..selectLayer('layer-image-1');

        await _pumpEditor(
          tester,
          controller: controller,
          viewportSize: const Size(1280, 800),
        );

        final TextButton toolbarBtn = tester.widget<TextButton>(
          find.byKey(const Key('editor-split-layer-button')),
        );
        expect(toolbarBtn.onPressed, isNull);

        final FilledButton inspectorBtn = tester.widget<FilledButton>(
          find.byKey(const Key('inspector-split-layer-button')),
        );
        expect(inspectorBtn.onPressed, isNull);

        // Unlock layer -> enabled, then multi-select -> disabled again.
        controller.toggleLayerLock('layer-image-1');
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<TextButton>(
                find.byKey(const Key('editor-split-layer-button')),
              )
              .onPressed,
          isNotNull,
        );

        controller.selectLayer('layer-shape-bg', additive: true);
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<TextButton>(
                find.byKey(const Key('editor-split-layer-button')),
              )
              .onPressed,
          isNull,
        );
      },
    );

    testWidgets(
      'Auto Separate splits disconnected objects for 0 credits with 0 network calls and single-step Undo/Redo',
      (WidgetTester tester) async {
        final _RecordingB9Transport transport = _RecordingB9Transport();
        final GenerateService generateService = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.test',
          transport: transport,
        );
        final StudioController controller = StudioController()
          ..setAuthenticatedSession(_googleSession());
        addTearDown(controller.dispose);
        await controller.syncQuotaStatus(generateService);
        transport.requests.clear();

        final StudioProject project =
            _buildB9TestProject(imageBase64: _twoObjectPngBase64);
        controller
          ..addGeneratedProject(project)
          ..openProject(project.id)
          ..selectLayer('layer-image-1');

        final int initialLayerCount = controller.activeProject!.layers.length;
        expect(controller.dailyAiCallsUsed, 2);
        expect(controller.dailyAiRemaining, 13);

        await _pumpEditor(
          tester,
          controller: controller,
          viewportSize: const Size(1280, 800),
          generateService: generateService,
        );

        await _tapVisible(
          tester,
          find.byKey(const Key('editor-split-layer-button')),
        );
        await _tapAndWaitForAsyncSplit(
          tester,
          find.byKey(const Key('split-run-auto-button')),
          () => find.byKey(const Key('layer-split-sheet')).evaluate().isEmpty,
        );

        expect(find.byKey(const Key('layer-split-sheet')), findsNothing);
        expect(
          controller.activeProject!.layers.length,
          initialLayerCount + 1,
        );
        expect(transport.requests, isEmpty);
        expect(controller.dailyAiCallsUsed, 2);
        expect(controller.dailyAiRemaining, 13);

        // Single-step Undo restores the original unsplit layer; Redo restores split.
        controller.undo();
        await tester.pumpAndSettle();
        expect(controller.activeProject!.layers.length, initialLayerCount);

        controller.redo();
        await tester.pumpAndSettle();
        expect(
          controller.activeProject!.layers.length,
          initialLayerCount + 1,
        );
      },
    );

    testWidgets(
      'Auto Separate shows inline feedback on single solid subject and guides user to Manual Cutout',
      (WidgetTester tester) async {
        final StudioController controller = StudioController()
          ..setAuthenticatedSession(_googleSession());
        addTearDown(controller.dispose);
        final StudioProject project =
            _buildB9TestProject(imageBase64: _singleSolidPngBase64);
        controller
          ..addGeneratedProject(project)
          ..openProject(project.id)
          ..selectLayer('layer-image-1');

        final int initialLayerCount = controller.activeProject!.layers.length;

        await _pumpEditor(
          tester,
          controller: controller,
          viewportSize: const Size(1280, 800),
        );

        await _tapVisible(
          tester,
          find.byKey(const Key('editor-split-layer-button')),
        );
        await _tapAndWaitForAsyncSplit(
          tester,
          find.byKey(const Key('split-run-auto-button')),
          () => find
              .byKey(const Key('split-feedback-banner'))
              .evaluate()
              .isNotEmpty,
        );

        expect(find.byKey(const Key('layer-split-sheet')), findsOneWidget);
        expect(find.byKey(const Key('split-feedback-banner')), findsOneWidget);
        expect(controller.activeProject!.layers.length, initialLayerCount);

        await _tapVisible(tester, find.text('Switch to Manual Cutout'));
        expect(find.byKey(const Key('split-cutout-canvas')), findsOneWidget);
      },
    );

    testWidgets(
      'Manual Rectangle drag lifts pixels into a new layer with Clear, Cancel safety, Undo/Redo, and 0 credits',
      (WidgetTester tester) async {
        final StudioController controller = StudioController()
          ..setAuthenticatedSession(_googleSession());
        addTearDown(controller.dispose);
        final StudioProject project =
            _buildB9TestProject(imageBase64: _singleSolidPngBase64);
        controller
          ..addGeneratedProject(project)
          ..openProject(project.id)
          ..selectLayer('layer-image-1');

        final int initialLayerCount = controller.activeProject!.layers.length;

        await _pumpEditor(
          tester,
          controller: controller,
          viewportSize: const Size(1280, 800),
        );

        await _tapVisible(
          tester,
          find.byKey(const Key('editor-split-layer-button')),
        );
        await _tapVisible(tester, find.byKey(const Key('split-mode-manual')));

        // Lift button is disabled before drawing.
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const Key('split-apply-cutout')),
              )
              .onPressed,
          isNull,
        );

        final Finder canvasFinder =
            find.byKey(const Key('split-cutout-canvas'));

        await _dragNormalizedPath(
          tester,
          canvasFinder,
          const <Offset>[
            Offset(0.15, 0.15),
            Offset(0.55, 0.55),
          ],
        );

        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const Key('split-apply-cutout')),
              )
              .onPressed,
          isNotNull,
        );

        // Clear resets selection cleanly.
        await _tapVisible(
          tester,
          find.byKey(const Key('split-clear-selection')),
        );
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const Key('split-apply-cutout')),
              )
              .onPressed,
          isNull,
        );

        // Draw again, then Cancel safely without mutating state.
        await _dragNormalizedPath(
          tester,
          canvasFinder,
          const <Offset>[
            Offset(0.15, 0.15),
            Offset(0.55, 0.55),
          ],
        );
        await _tapVisible(
          tester,
          find.byKey(const Key('split-cancel-button')),
        );
        expect(find.byKey(const Key('layer-split-sheet')), findsNothing);
        expect(controller.activeProject!.layers.length, initialLayerCount);

        // Re-open, draw rectangle, and lift into new layer.
        await _tapVisible(
          tester,
          find.byKey(const Key('editor-split-layer-button')),
        );
        await _tapVisible(tester, find.byKey(const Key('split-mode-manual')));
        await _dragNormalizedPath(
          tester,
          canvasFinder,
          const <Offset>[
            Offset(0.15, 0.15),
            Offset(0.55, 0.55),
          ],
        );

        await _tapAndWaitForAsyncSplit(
          tester,
          find.byKey(const Key('split-apply-cutout')),
          () => find.byKey(const Key('layer-split-sheet')).evaluate().isEmpty,
        );

        expect(find.byKey(const Key('layer-split-sheet')), findsNothing);
        expect(
          controller.activeProject!.layers.length,
          greaterThan(initialLayerCount),
        );

        controller.undo();
        await tester.pumpAndSettle();
        expect(controller.activeProject!.layers.length, initialLayerCount);

        controller.redo();
        await tester.pumpAndSettle();
        expect(
          controller.activeProject!.layers.length,
          greaterThan(initialLayerCount),
        );
      },
    );

    testWidgets(
      'Manual Polygon / Lasso supports tap-to-place + Undo Point and freehand drag cutout',
      (WidgetTester tester) async {
        final StudioController controller = StudioController()
          ..setAuthenticatedSession(_googleSession());
        addTearDown(controller.dispose);
        final StudioProject project =
            _buildB9TestProject(imageBase64: _singleSolidPngBase64);
        controller
          ..addGeneratedProject(project)
          ..openProject(project.id)
          ..selectLayer('layer-image-1');

        final int initialLayerCount = controller.activeProject!.layers.length;

        await _pumpEditor(
          tester,
          controller: controller,
          viewportSize: const Size(1280, 800),
        );

        await _tapVisible(
          tester,
          find.byKey(const Key('editor-split-layer-button')),
        );
        await _tapVisible(tester, find.byKey(const Key('split-mode-manual')));
        await _tapVisible(tester, find.byKey(const Key('split-tool-lasso')));

        final Finder canvasFinder =
            find.byKey(const Key('split-cutout-canvas'));
        await tester.ensureVisible(canvasFinder);
        await tester.pumpAndSettle();
        final Rect canvasRect = tester.getRect(canvasFinder);

        // Tap 3 polygon vertices strictly inside opaque square -> Lift enabled.
        await tester.tapAt(
          Offset(
            canvasRect.left + canvasRect.width * 0.20,
            canvasRect.top + canvasRect.height * 0.20,
          ),
        );
        await tester.tapAt(
          Offset(
            canvasRect.left + canvasRect.width * 0.70,
            canvasRect.top + canvasRect.height * 0.20,
          ),
        );
        await tester.tapAt(
          Offset(
            canvasRect.left + canvasRect.width * 0.45,
            canvasRect.top + canvasRect.height * 0.70,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const Key('split-apply-cutout')),
              )
              .onPressed,
          isNotNull,
        );

        // Undo Point steps back to 2 points -> Lift disabled.
        await _tapVisible(tester, find.byKey(const Key('split-undo-point')));
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const Key('split-apply-cutout')),
              )
              .onPressed,
          isNull,
        );

        await _tapVisible(
          tester,
          find.byKey(const Key('split-clear-selection')),
        );

        // Freehand drag polygon cutout strictly enclosing opaque center pixels.
        await _dragNormalizedPath(
          tester,
          canvasFinder,
          const <Offset>[
            Offset(0.20, 0.20),
            Offset(0.75, 0.20),
            Offset(0.50, 0.75),
          ],
        );

        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const Key('split-apply-cutout')),
              )
              .onPressed,
          isNotNull,
        );

        await _tapAndWaitForAsyncSplit(
          tester,
          find.byKey(const Key('split-apply-cutout')),
          () => find.byKey(const Key('layer-split-sheet')).evaluate().isEmpty,
        );

        expect(find.byKey(const Key('layer-split-sheet')), findsNothing);
        expect(
          controller.activeProject!.layers.length,
          greaterThan(initialLayerCount),
        );

        controller.undo();
        await tester.pumpAndSettle();
        expect(controller.activeProject!.layers.length, initialLayerCount);
      },
    );

    testWidgets(
      'Multiline Text Split Lines separates lines for 0 credits with single-step Undo',
      (WidgetTester tester) async {
        final StudioController controller = StudioController()
          ..setAuthenticatedSession(_googleSession());
        addTearDown(controller.dispose);
        final StudioProject project = _buildB9TestProject(
          imageBase64: _singleSolidPngBase64,
          textContent: 'First Line\nSecond Line\nThird Line',
        );
        controller
          ..addGeneratedProject(project)
          ..openProject(project.id)
          ..selectLayer('layer-text-1');

        final int initialLayerCount = controller.activeProject!.layers.length;

        await _pumpEditor(
          tester,
          controller: controller,
          viewportSize: const Size(1280, 800),
        );

        expect(
          find.byKey(const Key('editor-split-text-lines-button')),
          findsOneWidget,
        );

        await _tapVisible(
          tester,
          find.byKey(const Key('editor-split-text-lines-button')),
        );

        expect(
          controller.activeProject!.layers.length,
          initialLayerCount + 2,
        );

        // Single-line text layer should not show Split Lines button.
        expect(
          find.byKey(const Key('editor-split-text-lines-button')),
          findsNothing,
        );

        controller.undo();
        await tester.pumpAndSettle();
        expect(controller.activeProject!.layers.length, initialLayerCount);
      },
    );
  });
}
