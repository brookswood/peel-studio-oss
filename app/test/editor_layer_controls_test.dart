import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/models/layer_model.dart';
import 'package:peel_studio/models/project_model.dart';
import 'package:peel_studio/screens/editor_screen.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/state/studio_controller.dart';
import 'package:peel_studio/theme/peel_theme.dart';

/// Valid 1x1 transparent PNG.
const String _samplePngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

/// Valid 1x1 opaque red PNG.
const String _altPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC';

class _StubEditorTransport implements AuthHttpTransport {
  _StubEditorTransport(this.handler);

  final Future<AuthHttpResponse> Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) handler;

  int postCount = 0;

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) {
    if (method == 'POST') postCount += 1;
    return handler(method, uri, headers, body);
  }
}

StudioProject _buildRichTestProject() {
  final Uint8List pngBytes = base64Decode(_samplePngBase64);
  return StudioProject(
    id: 'proj-b7-test',
    title: 'B7 Layer Controls Project',
    preset: AspectPreset.square1x1,
    backgroundColor: const Color(0xFFFFFFFF),
    updatedAt: DateTime.utc(2026, 12, 24, 7, 0),
    layers: <CanvasLayer>[
      const CanvasLayer(
        id: 'layer-shape-1',
        name: 'Backdrop Card',
        type: LayerType.shape,
        shapeKind: ShapeKind.roundedCard,
        x: 60,
        y: 60,
        width: 320,
        height: 240,
        fillColor: Color(0xFFF5B800),
        strokeColor: Color(0xFF111827),
        strokeWidth: 4,
        cornerRadius: 24,
      ),
      CanvasLayer(
        id: 'layer-image-1',
        name: 'Hero Subject',
        type: LayerType.image,
        x: 240,
        y: 260,
        width: 400,
        height: 300,
        imagePngBase64: _samplePngBase64,
        imageBytes: pngBytes,
      ),
      const CanvasLayer(
        id: 'layer-text-1',
        name: 'Promo Headline',
        type: LayerType.text,
        x: 120,
        y: 120,
        width: 600,
        height: 140,
        text: 'LAYERED DESIGN',
        fontSize: 64,
        fillColor: Color(0xFF111827),
      ),
    ],
  );
}

AuthSession _googleCreatorSession() {
  return const AuthSession(
    userId: 'google:creator-b7',
    tenantId: 'tenant:creator-b7',
    role: 'beta_creator',
    isAdmin: false,
    authProvider: 'google',
    displayName: 'Beta Creator',
    email: 'creator@example.com',
    accessToken: 'google-token-b7',
    expiresAt: '2026-12-25T00:00:00Z',
  );
}

void main() {
  group('Build 1.0 (7) EditorScreen Layer Controls & Quota-Clear AI UX', () {
    testWidgets(
      'renders with zero overflow on phone (375x812) and desktop (1280x800) with reactive mobile sheets',
      (WidgetTester tester) async {
        final List<FlutterErrorDetails> flutterErrors = <FlutterErrorDetails>[];
        final void Function(FlutterErrorDetails)? originalOnError =
            FlutterError.onError;
        FlutterError.onError = (FlutterErrorDetails details) {
          flutterErrors.add(details);
        };
        addTearDown(() {
          FlutterError.onError = originalOnError;
        });

        final StudioProject project = _buildRichTestProject();
        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
        );
        addTearDown(controller.dispose);
        controller.openProject(project.id);
        controller.selectLayer('layer-text-1');

        // 1. Phone viewport (375x812)
        tester.view.physicalSize = const Size(375, 812);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('mobile-nav-layers')), findsOneWidget);
        expect(find.byKey(const Key('mobile-nav-style')), findsOneWidget);
        expect(find.byKey(const Key('mobile-nav-arrange')), findsOneWidget);
        expect(flutterErrors, isEmpty);

        // Open reactive mobile Layers sheet and mutate controller while open.
        await tester.tap(find.byKey(const Key('mobile-nav-layers')));
        await tester.pumpAndSettle();
        expect(find.text('Layers (3)'), findsOneWidget);

        await tester.tap(find.byKey(const Key('layers-duplicate-button')));
        await tester.pumpAndSettle();
        expect(find.text('Layers (4)'), findsOneWidget);
        expect(controller.activeProject!.layers.length, 4);

        // Undo while sheet is open -> sheet updates live back to Layers (3).
        controller.undo();
        await tester.pumpAndSettle();
        expect(find.text('Layers (3)'), findsOneWidget);
        expect(flutterErrors, isEmpty);

        Navigator.of(tester.element(find.byKey(const Key('mobile-layers-sheet'))))
            .pop();
        await tester.pumpAndSettle();

        // 2. Desktop viewport (1280x800)
        tester.view.physicalSize = const Size(1280, 800);
        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('editor-contextual-bar')), findsOneWidget);
        expect(find.byKey(const Key('right-tab-inspector')), findsOneWidget);
        expect(find.byKey(const Key('right-tab-layers')), findsOneWidget);
        expect(find.byKey(const Key('right-tab-arrange')), findsOneWidget);
        expect(flutterErrors, isEmpty);
      },
    );

    testWidgets(
      'supports multi-select, group/ungroup, align (to page vs selection), and distribute (3+ unlocked)',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final StudioProject project = _buildRichTestProject();
        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
        );
        addTearDown(controller.dispose);
        controller.openProject(project.id);
        controller.selectLayer('layer-shape-1');

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Arrange tab with 1 selected -> "Align to Page" & Distribute disabled.
        await tester.tap(find.byKey(const Key('right-tab-arrange')));
        await tester.pumpAndSettle();
        expect(find.text('Align to Page'), findsOneWidget);

        final OutlinedButton distDisabled = tester.widget<OutlinedButton>(
          find.byKey(const Key('distribute-horizontal')),
        );
        expect(distDisabled.onPressed, isNull);

        await tester.tap(find.byKey(const Key('align-left')));
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.x, 0);

        // Switch to Layers tab, enable multi-select, select all 3 layers.
        await tester.tap(find.byKey(const Key('right-tab-layers')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('layers-select-all')));
        await tester.pumpAndSettle();

        expect(controller.selectedLayerIds.length, 3);
        expect(controller.canGroupSelection, isTrue);

        // Group & Ungroup.
        await tester.tap(find.byKey(const Key('layers-group-button')));
        await tester.pumpAndSettle();
        expect(
          controller.selectedLayers.every((CanvasLayer l) => l.groupId != null),
          isTrue,
        );
        expect(controller.canUngroupSelection, isTrue);

        await tester.tap(find.byKey(const Key('layers-ungroup-button')));
        await tester.pumpAndSettle();
        expect(
          controller.selectedLayers.every((CanvasLayer l) => l.groupId == null),
          isTrue,
        );

        // Arrange tab with 3 unlocked layers selected -> "Align Selection" & Distribute enabled.
        await tester.tap(find.byKey(const Key('right-tab-arrange')));
        await tester.pumpAndSettle();
        expect(find.text('Align Selection'), findsOneWidget);

        final OutlinedButton distEnabled = tester.widget<OutlinedButton>(
          find.byKey(const Key('distribute-horizontal')),
        );
        expect(distEnabled.onPressed, isNotNull);
        await tester.tap(find.byKey(const Key('distribute-horizontal')));
        await tester.pumpAndSettle();
      },
    );

    testWidgets(
      'supports text, shape, image crop, local PNG replace, opacity, flip, and exact geometry controls',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final StudioProject project = _buildRichTestProject();
        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
        );
        addTearDown(controller.dispose);
        controller.openProject(project.id);
        controller.selectLayer('layer-text-1');

        final Uint8List altPngBytes = base64Decode(_altPngBase64);

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
              imagePickerCallback: () async => EditorPickedImage(
                bytes: altPngBytes,
                fileName: 'replacement.png',
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Text Inspector: Italic, Underline, Hex Color.
        await tester.ensureVisible(find.byKey(const Key('inspector-text-italic')));
        await tester.tap(find.byKey(const Key('inspector-text-italic')));
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.isItalic, isTrue);

        await tester.tap(find.byKey(const Key('inspector-text-underline')));
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.isUnderline, isTrue);

        final Finder textHex = find.byKey(const Key('inspector-text-color-hex'));
        await tester.ensureVisible(textHex);
        await tester.enterText(textHex, '#4F46E5');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.fillColor, const Color(0xFF4F46E5));

        // Flip H & Aspect Ratio Lock + Exact Geometry stepper.
        final Finder flipH = find.byKey(const Key('inspector-flip-h'));
        await tester.ensureVisible(flipH);
        await tester.tap(flipH);
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.flipHorizontal, isTrue);

        final Finder xInc = find.byKey(const Key('geometry-x-inc'));
        final double beforeX = controller.selectedLayer!.x;
        await tester.ensureVisible(xInc);
        await tester.tap(xInc);
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.x, beforeX + 10);

        // Shape Inspector: Fill Hex.
        controller.selectLayer('layer-shape-1');
        await tester.pumpAndSettle();
        final Finder fillHex = find.byKey(const Key('inspector-fill-color-hex'));
        await tester.ensureVisible(fillHex);
        await tester.enterText(fillHex, '#10B981');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.fillColor, const Color(0xFF10B981));

        // Image Inspector: Crop slider + Reset Crop + Replace Image (PNG).
        controller.selectLayer('layer-image-1');
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('inspector-crop-left-slider')),
          findsOneWidget,
        );
        controller.setLayerImageCrop('layer-image-1', left: 0.2);
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.hasCrop, isTrue);

        final Finder resetCrop =
            find.byKey(const Key('inspector-reset-crop-button'));
        await tester.ensureVisible(resetCrop);
        await tester.tap(resetCrop);
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.hasCrop, isFalse);

        final Finder replaceBtn =
            find.byKey(const Key('inspector-replace-image-button'));
        await tester.ensureVisible(replaceBtn);
        await tester.tap(replaceBtn);
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.imageBytes, altPngBytes);
      },
    );

    testWidgets(
      'guards keyboard shortcuts when a TextField has focus',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final StudioProject project = _buildRichTestProject();
        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
        );
        addTearDown(controller.dispose);
        controller.openProject(project.id);
        controller.selectLayer('layer-text-1');

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        final double initialX = controller.selectedLayer!.x;
        final int initialCount = controller.activeProject!.layers.length;

        // Focus text field and press Backspace & ArrowRight -> must NOT delete or nudge layer!
        await tester.tap(find.byKey(const Key('inspector-text-field')));
        await tester.pumpAndSettle();

        await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.pumpAndSettle();

        expect(controller.activeProject!.layers.length, initialCount);
        expect(controller.selectedLayer!.x, initialX);
      },
    );

    testWidgets(
      'AI Re-Prompt sheet shows shared quota notice, decrements live on 202 Accepted, and offers deliberate new prompt after discard',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final _StubEditorTransport transport = _StubEditorTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (method == 'GET' && uri.path == '/api/v1/quota/status') {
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
            if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
              return AuthHttpResponse(
                statusCode: 202,
                body: jsonEncode(<String, Object?>{
                  'job_id': 'job_b7_reprompt_1',
                  'idempotency_key': 'peel-b7-key-1',
                  'status': 'succeeded',
                  'mode': 'layer_edit',
                  'aspect_ratio': '1:1',
                  'prompt_preview': 'Make subject matte obsidian',
                  'has_upload': true,
                  'created_at': '2026-12-24T07:00:00Z',
                  'updated_at': '2026-12-24T07:00:02Z',
                  'completed_at': '2026-12-24T07:00:02Z',
                  'expires_at': '2026-12-25T07:00:00Z',
                  'target_project_id': 'proj-b7-test',
                  'target_layer_id': 'layer-image-1',
                  'target_layer_name': 'Hero Subject',
                  'quota': <String, Object?>{
                    'daily_used': 3,
                    'daily_limit': 15,
                    'daily_remaining': 12,
                    'reset_at': '2026-12-25T00:00:00Z',
                    'monthly_used': 13,
                    'monthly_limit': 100,
                    'monthly_remaining': 87,
                  },
                }),
              );
            }
            if (method == 'GET' &&
                uri.path == '/api/v1/generate/jobs/job_b7_reprompt_1') {
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  'job_id': 'job_b7_reprompt_1',
                  'idempotency_key': 'peel-b7-key-1',
                  'status': 'succeeded',
                  'mode': 'layer_edit',
                  'aspect_ratio': '1:1',
                  'prompt_preview': 'Make subject matte obsidian',
                  'has_upload': true,
                  'created_at': '2026-12-24T07:00:00Z',
                  'updated_at': '2026-12-24T07:00:02Z',
                  'completed_at': '2026-12-24T07:00:02Z',
                  'expires_at': '2026-12-25T07:00:00Z',
                  'target_project_id': 'proj-b7-test',
                  'target_layer_id': 'layer-image-1',
                  'target_layer_name': 'Hero Subject',
                  'result': <String, Object?>{
                    'mode': 'layer_edit',
                    'aspect_ratio': '1:1',
                    'canvas_width': 1024,
                    'canvas_height': 1024,
                    'preview_png_base64': _altPngBase64,
                    'layers': <Map<String, Object?>>[
                      <String, Object?>{
                        'id': 'edited-1',
                        'name': 'Hero Subject',
                        'type': 'image',
                        'x': 0.0,
                        'y': 0.0,
                        'width': 1024.0,
                        'height': 1024.0,
                        'image_png_base64': _altPngBase64,
                      },
                    ],
                  },
                }),
              );
            }
            return const AuthHttpResponse(statusCode: 404, body: '{}');
          },
        );

        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );
        final StudioProject project = _buildRichTestProject();
        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
        );
        addTearDown(controller.dispose);
        controller.setAuthenticatedSession(_googleCreatorSession());
        await controller.syncQuotaStatus(service);
        controller.openProject(project.id);
        controller.selectLayer('layer-image-1');

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              generateService: service,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        final Finder openAiBtn =
            find.byKey(const Key('editor-open-layer-reprompt-button'));
        await tester.ensureVisible(openAiBtn);
        await tester.tap(openAiBtn);
        await tester.pumpAndSettle();

        // Explicit shared quota explanation before submit.
        expect(
          find.textContaining(
            'Uses 1 generation — shared with your daily (13/15 left) and shared beta (88 left) AI generation allowance.',
          ),
          findsOneWidget,
        );

        // Submit once -> 202 Accepted updates live counters to 12/15 and 87 shared.
        await tester.enterText(
          find.byKey(const Key('editor-layer-reprompt-field')),
          'Make subject matte obsidian',
        );
        await tester.pump();
        await tester.tap(find.byKey(const Key('editor-layer-reprompt-submit')));
        await tester.pumpAndSettle();

        expect(transport.postCount, 1);
        expect(controller.dailyAiRemaining, 12);
        expect(controller.monthlyAiRemaining, 87);
        expect(
          find.byKey(const Key('editor-layer-reprompt-edit-again')),
          findsOneWidget,
        );

        // Discard -> stays transparent, offers deliberate "Edit Again with New Prompt (1 generation)" with zero auto-retry.
        await tester.tap(find.byKey(const Key('editor-layer-reprompt-discard')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('editor-layer-reprompt-discarded-state')),
          findsOneWidget,
        );
        expect(
          find.text('Edit Again with New Prompt (1 generation)'),
          findsOneWidget,
        );
        expect(transport.postCount, 1);

        // Tap "Edit Again with New Prompt (1 generation)" -> returns to clean prompt form (no auto-retry).
        await tester.tap(
          find.byKey(const Key('editor-layer-reprompt-edit-again')),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('editor-layer-reprompt-field')),
          findsOneWidget,
        );
        expect(
          find.textContaining('12/15 left'),
          findsOneWidget,
        );
        expect(transport.postCount, 1);
      },
    );

    testWidgets(
      'Arrange Scale Selection (-10%, +10%, 50%, 200%) scales multi-select and grouped layers around center on desktop and phone and disables when locked',
      (WidgetTester tester) async {
        final StudioProject project = _buildRichTestProject();
        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
        );
        addTearDown(controller.dispose);
        controller.openProject(project.id);
        controller.selectLayer('layer-shape-1');
        controller.selectLayer('layer-image-1', additive: true);

        // 1. Desktop (1280x800) multi-selection & grouped scaling
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('right-tab-arrange')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('arrange-scale-down-10')), findsOneWidget);
        expect(find.byKey(const Key('arrange-scale-up-10')), findsOneWidget);
        expect(find.byKey(const Key('arrange-scale-50')), findsOneWidget);
        expect(find.byKey(const Key('arrange-scale-200')), findsOneWidget);

        // Verify center-anchored 50% scale on multi-selection.
        final List<CanvasLayer> before50 = controller.selectedLayers;
        final double beforeCenterX =
            ((before50[0].x < before50[1].x ? before50[0].x : before50[1].x) +
                    ((before50[0].x + before50[0].width >
                            before50[1].x + before50[1].width)
                        ? before50[0].x + before50[0].width
                        : before50[1].x + before50[1].width)) /
                2.0;
        final double beforeShapeWidth = before50.first.width;

        await tester.ensureVisible(find.byKey(const Key('arrange-scale-50')));
        await tester.tap(find.byKey(const Key('arrange-scale-50')));
        await tester.pumpAndSettle();

        final List<CanvasLayer> after50 = controller.selectedLayers;
        expect(after50.first.width, closeTo(beforeShapeWidth * 0.5, 0.5));
        final double afterCenterX =
            ((after50[0].x < after50[1].x ? after50[0].x : after50[1].x) +
                    ((after50[0].x + after50[0].width >
                            after50[1].x + after50[1].width)
                        ? after50[0].x + after50[0].width
                        : after50[1].x + after50[1].width)) /
                2.0;
        expect(afterCenterX, closeTo(beforeCenterX, 0.5));

        // Group selection and scale 200%, -10%, +10%.
        controller.groupSelectedLayers();
        await tester.pumpAndSettle();

        final double groupedW = controller.selectedLayers.first.width;
        await tester.ensureVisible(find.byKey(const Key('arrange-scale-200')));
        await tester.tap(find.byKey(const Key('arrange-scale-200')));
        await tester.pumpAndSettle();
        expect(
          controller.selectedLayers.first.width,
          closeTo(groupedW * 2.0, 0.5),
        );

        final double wBeforeDown = controller.selectedLayers.first.width;
        await tester.tap(find.byKey(const Key('arrange-scale-down-10')));
        await tester.pumpAndSettle();
        expect(
          controller.selectedLayers.first.width,
          closeTo(wBeforeDown * 0.9, 0.5),
        );

        final double wBeforeUp = controller.selectedLayers.first.width;
        await tester.tap(find.byKey(const Key('arrange-scale-up-10')));
        await tester.pumpAndSettle();
        expect(
          controller.selectedLayers.first.width,
          closeTo(wBeforeUp * 1.1, 0.5),
        );

        // Lock ANY layer in a 3-layer selection -> all 4 buttons disabled to avoid distorting partially locked groups.
        controller.selectAllLayers();
        controller.toggleLayerLock('layer-shape-1');
        await tester.pumpAndSettle();
        for (final String keyName in const <String>[
          'arrange-scale-down-10',
          'arrange-scale-up-10',
          'arrange-scale-50',
          'arrange-scale-200',
        ]) {
          final OutlinedButton btn = tester.widget<OutlinedButton>(
            find.byKey(Key(keyName)),
          );
          expect(btn.onPressed, isNull);
        }
        expect(tester.takeException(), isNull);

        // 2. Phone (375x812) Arrange bottom sheet renders Scale Selection cleanly.
        controller.toggleLayerLock('layer-shape-1');
        controller.selectLayer('layer-shape-1');
        expect(controller.selectedLayers.length, 2);
        tester.view.physicalSize = const Size(375, 812);
        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('mobile-nav-arrange')));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.byKey(const Key('arrange-scale-up-10')),
          200,
          scrollable: find.descendant(
            of: find.byKey(const Key('mobile-arrange-sheet')),
            matching: find.byType(Scrollable),
          ).first,
        );
        await tester.ensureVisible(find.byKey(const Key('arrange-scale-up-10')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('arrange-scale-up-10')), findsOneWidget);
        final double phoneW = controller.selectedLayers.first.width;
        await tester.tap(find.byKey(const Key('arrange-scale-up-10')));
        await tester.pumpAndSettle();
        expect(
          controller.selectedLayers.first.width,
          closeTo(phoneW * 1.1, 0.5),
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'Inspector sliders wire onChangeStart and onChangeEnd transform gestures across text, shape, image, opacity, and rotation',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final StudioProject project = _buildRichTestProject();
        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
        );
        addTearDown(controller.dispose);
        controller.openProject(project.id);
        controller.selectLayer('layer-text-1');

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Text layer sliders + common opacity & rotation sliders.
        for (final String sliderKey in const <String>[
          'inspector-font-size-slider',
          'inspector-line-height-slider',
          'inspector-letter-spacing-slider',
          'inspector-opacity-slider',
          'inspector-rotation-slider',
        ]) {
          final Slider slider = tester.widget<Slider>(
            find.byKey(Key(sliderKey)),
          );
          expect(slider.onChangeStart, isNotNull);
          expect(slider.onChangeEnd, isNotNull);
        }

        // Exercise a full drag gesture on Opacity slider cleanly.
        final Finder opacitySlider =
            find.byKey(const Key('inspector-opacity-slider'));
        await tester.ensureVisible(opacitySlider);
        await tester.drag(opacitySlider, const Offset(-40, 0));
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.opacity, lessThan(1.0));
        expect(tester.takeException(), isNull);

        // Shape layer sliders.
        controller.selectLayer('layer-shape-1');
        await tester.pumpAndSettle();
        for (final String sliderKey in const <String>[
          'inspector-stroke-width-slider',
          'inspector-corner-radius-slider',
        ]) {
          final Slider slider = tester.widget<Slider>(
            find.byKey(Key(sliderKey)),
          );
          expect(slider.onChangeStart, isNotNull);
          expect(slider.onChangeEnd, isNotNull);
        }

        // Image crop sliders.
        controller.selectLayer('layer-image-1');
        await tester.pumpAndSettle();
        for (final String sliderKey in const <String>[
          'inspector-crop-left-slider',
          'inspector-crop-top-slider',
          'inspector-crop-right-slider',
          'inspector-crop-bottom-slider',
        ]) {
          final Slider slider = tester.widget<Slider>(
            find.byKey(Key(sliderKey)),
          );
          expect(slider.onChangeStart, isNotNull);
          expect(slider.onChangeEnd, isNotNull);
        }
        expect(tester.takeException(), isNull);
      },
    );
  });
}
