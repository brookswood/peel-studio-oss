import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/models/layer_model.dart';
import 'package:peel_studio/models/project_model.dart';
import 'package:peel_studio/screens/editor_screen.dart';
import 'package:peel_studio/screens/projects_home_screen.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/state/studio_controller.dart';
import 'package:peel_studio/theme/peel_theme.dart';

/// Valid 1x1 transparent PNG (original layer).
const String _originalPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

/// Valid 1x1 opaque red PNG (edited layer result, distinct bytes from original).
const String _editedPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC';

class _RecordingLayerEditTransport implements AuthHttpTransport {
  _RecordingLayerEditTransport(this.handler);

  final Future<AuthHttpResponse> Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) handler;

  final List<String> requests = <String>[];
  final List<Map<String, dynamic>> postBodies = <Map<String, dynamic>>[];

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) {
    requests.add('$method ${uri.path}');
    if (method == 'POST' && body != null) {
      try {
        final Object? decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) {
          postBodies.add(decoded);
        }
      } catch (_) {
        // Ignore non-JSON body in tests.
      }
    }
    return handler(method, uri, headers, body);
  }
}

AuthSession _googleSession({
  String userId = 'google:creator-a',
  String email = 'creator-a@example.com',
  String token = 'google-token-a',
}) {
  return AuthSession(
    userId: userId,
    tenantId: 'tenant:$userId',
    role: 'beta_creator',
    isAdmin: false,
    authProvider: 'google',
    displayName: 'Creator A',
    email: email,
    accessToken: token,
    expiresAt: '2026-12-25T00:00:00Z',
  );
}

AuthHttpResponse _quotaStatusOk({
  int dailyUsed = 2,
  int dailyRemaining = 13,
  int monthlyUsed = 12,
  int monthlyRemaining = 88,
}) {
  return AuthHttpResponse(
    statusCode: 200,
    body: jsonEncode(<String, Object?>{
      'daily_limit': 15,
      'daily_used': dailyUsed,
      'daily_remaining': dailyRemaining,
      'reset_at': '2026-12-25T00:00:00Z',
      'monthly_global_cap': 100,
      'monthly_global_used': monthlyUsed,
      'monthly_remaining': monthlyRemaining,
      'unit_price_configured': true,
      'generation_enabled': true,
      'fail_closed_reason': null,
    }),
  );
}

StudioProject _multiLayerImageProject({
  String id = 'proj-ai-1234',
  bool imageLocked = false,
}) {
  final Uint8List originalBytes = base64Decode(_originalPngBase64);
  return StudioProject(
    id: id,
    title: 'Layered Car Promo',
    preset: AspectPreset.square1x1,
    backgroundColor: const Color(0xFFFFFFFF),
    updatedAt: DateTime.utc(2026, 12, 24, 5, 0),
    layers: <CanvasLayer>[
      const CanvasLayer(
        id: 'layer-bg-shape',
        name: 'Backdrop Card',
        type: LayerType.shape,
        shapeKind: ShapeKind.roundedCard,
        x: 40,
        y: 40,
        width: 1000,
        height: 1000,
        fillColor: Color(0xFFF5B800),
      ),
      CanvasLayer(
        id: 'layer-subject-car',
        name: 'Car',
        type: LayerType.image,
        x: 120,
        y: 220,
        width: 640,
        height: 480,
        rotation: 12.5,
        visible: true,
        locked: imageLocked,
        opacity: 0.95,
        imagePngBase64: _originalPngBase64,
        imageBytes: originalBytes,
      ),
      const CanvasLayer(
        id: 'layer-headline-text',
        name: 'Promo Headline',
        type: LayerType.text,
        x: 100,
        y: 80,
        width: 880,
        height: 120,
        text: 'SUMMER DROP',
        fontSize: 72,
      ),
    ],
  );
}

Map<String, Object?> _layerEditJobSummaryMap({
  required String jobId,
  required String status,
  String targetProjectId = 'proj-ai-1234',
  String targetLayerId = 'layer-subject-car',
  String targetLayerName = 'Car',
  String promptPreview = 'Recolor to matte midnight blue',
  int dailyUsed = 3,
  int dailyRemaining = 12,
}) {
  return <String, Object?>{
    'job_id': jobId,
    'idempotency_key': 'peel-layer-edit-01',
    'status': status,
    'mode': 'layer_edit',
    'aspect_ratio': '1:1',
    'prompt_preview': promptPreview,
    'style_preset': null,
    'has_upload': true,
    'created_at': '2026-12-24T06:00:00Z',
    'updated_at': '2026-12-24T06:00:05Z',
    'started_at': status == 'queued' ? null : '2026-12-24T06:00:01Z',
    'completed_at': (status == 'succeeded' || status == 'failed')
        ? '2026-12-24T06:00:05Z'
        : null,
    'expires_at': '2026-12-25T06:00:00Z',
    'duration_ms': status == 'succeeded' ? 3100 : null,
    'layer_count': status == 'succeeded' ? 1 : null,
    'error_code': null,
    'error_message': null,
    'target_project_id': targetProjectId,
    'target_layer_id': targetLayerId,
    'target_layer_name': targetLayerName,
    'quota': <String, Object?>{
      'daily_used': dailyUsed,
      'daily_limit': 15,
      'daily_remaining': dailyRemaining,
      'reset_at': '2026-12-25T00:00:00Z',
      'monthly_used': 13,
      'monthly_limit': 100,
      'monthly_remaining': 87,
    },
  };
}

Map<String, Object?> _layerEditResultMap({
  String layerName = 'Car',
  String editedPngBase64 = _editedPngBase64,
}) {
  return <String, Object?>{
    'mode': 'layer_edit',
    'aspect_ratio': '1:1',
    'canvas_width': 1024,
    'canvas_height': 1024,
    'svg_markup': null,
    'preview_png_base64': editedPngBase64,
    'layers': <Map<String, Object?>>[
      <String, Object?>{
        'id': 'layer-edit-1',
        'name': layerName,
        'type': 'image',
        'x': 0.0,
        'y': 0.0,
        'width': 1024.0,
        'height': 1024.0,
        'rotation': 0.0,
        'visible': true,
        'locked': false,
        'z_index': 0,
        'image_png_base64': editedPngBase64,
      },
    ],
    'quota': <String, Object?>{
      'daily_used': 3,
      'daily_limit': 15,
      'daily_remaining': 12,
      'reset_at': '2026-12-25T00:00:00Z',
      'monthly_used': 13,
      'monthly_limit': 100,
      'monthly_remaining': 87,
    },
  };
}

void main() {
  group('Build 1.0 (6) Single-Image-Layer AI Re-Prompt (layer_edit)', () {
    test(
      'GenerateMode.layerEdit, GenerateResponse.fromJson, and submitGenerateJob target metadata match contract',
      () async {
        expect(GenerateMode.layerEdit.apiValue, 'layer_edit');
        expect(GenerateMode.layerEdit.displayLabel, 'Layer Edit');
        expect(
          GenerateMode.fromApiValue('layer_edit'),
          GenerateMode.layerEdit,
        );

        final GenerateResponse parsed = GenerateResponse.fromJson(
          _layerEditResultMap(),
        );
        expect(parsed.mode, GenerateMode.layerEdit);
        expect(parsed.layers.length, 1);
        expect(parsed.layers.first.type, LayerType.image);
        expect(parsed.layers.first.imagePngBase64, _editedPngBase64);

        final _RecordingLayerEditTransport transport =
            _RecordingLayerEditTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
              return AuthHttpResponse(
                statusCode: 202,
                body: jsonEncode(
                  _layerEditJobSummaryMap(
                    jobId: 'job_layer_1',
                    status: 'queued',
                  ),
                ),
              );
            }
            return AuthHttpResponse(
              statusCode: 200,
              body: jsonEncode(<String, Object?>{
                ..._layerEditJobSummaryMap(
                  jobId: 'job_layer_1',
                  status: 'succeeded',
                ),
                'result': _layerEditResultMap(),
              }),
            );
          },
        );
        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );

        // Missing imageBytes fails closed for layer_edit without sending HTTP.
        final GenerateJobResult missingImg = await service.submitGenerateJob(
          accessToken: 'google-token-a',
          mode: GenerateMode.layerEdit,
          prompt: 'Make it matte blue',
          aspectPreset: AspectPreset.square1x1,
        );
        expect(missingImg.isSuccess, isFalse);
        expect(transport.requests, isEmpty);

        // Valid PNG submission sends target metadata and parses it back.
        final GenerateJobResult accepted = await service.submitGenerateJob(
          accessToken: 'google-token-a',
          mode: GenerateMode.layerEdit,
          prompt: 'Recolor to matte midnight blue',
          aspectPreset: AspectPreset.square1x1,
          imageBytes: base64Decode(_originalPngBase64),
          imageMimeType: 'image/png',
          targetProjectId: 'proj-ai-1234',
          targetLayerId: 'layer-subject-car',
          targetLayerName: 'Car',
        );
        expect(accepted.isSuccess, isTrue);
        expect(accepted.job?.mode, GenerateMode.layerEdit);
        expect(accepted.job?.targetProjectId, 'proj-ai-1234');
        expect(accepted.job?.targetLayerId, 'layer-subject-car');
        expect(accepted.job?.targetLayerName, 'Car');

        expect(transport.postBodies.length, 1);
        final Map<String, dynamic> sent = transport.postBodies.first;
        expect(sent['mode'], 'layer_edit');
        expect(sent['image_base64'], _originalPngBase64);
        expect(sent['image_mime_type'], 'image/png');
        expect(sent['target_project_id'], 'proj-ai-1234');
        expect(sent['target_layer_id'], 'layer-subject-car');
        expect(sent['target_layer_name'], 'Car');

        final GenerateJobResult detail = await service.fetchGenerateJob(
          accessToken: 'google-token-a',
          jobId: 'job_layer_1',
        );
        expect(detail.isSuccess, isTrue);
        expect(detail.detail?.targetProjectId, 'proj-ai-1234');
        expect(detail.detail?.targetLayerId, 'layer-subject-car');
        expect(detail.detail?.targetLayerName, 'Car');
        expect(detail.detail?.result?.mode, GenerateMode.layerEdit);
      },
    );

    testWidgets(
      'EditorScreen removes all hardcoded paused/gated copy and handles locked, text, and shape layers',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final StudioProject project = _multiLayerImageProject(
          imageLocked: true,
        );
        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
        );
        addTearDown(controller.dispose);
        controller.openProject(project.id);
        controller.selectLayer('layer-subject-car');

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

        // Hardcoded gated/paused strings are completely gone.
        expect(find.text('AI Re-Prompt Layer (Gated)'), findsNothing);
        expect(find.text('AI Re-Prompt Layer'), findsOneWidget);

        // 1. Locked image layer blocks submit and shows unlock guidance.
        await tester.tap(find.byKey(const Key('editor-open-layer-reprompt-button')));
        await tester.pumpAndSettle();

        expect(find.textContaining('Single-Layer AI Re-Prompt is paused'), findsNothing);
        expect(find.text('AI Re-Prompt Not Yet Connected'), findsNothing);
        expect(
          find.text(
            'This layer is locked. Unlock it in the Layers list to edit or use AI Re-Prompt.',
          ),
          findsOneWidget,
        );
        final FilledButton lockedSubmit = tester.widget<FilledButton>(
          find.byKey(const Key('editor-layer-reprompt-submit')),
        );
        expect(lockedSubmit.onPressed, isNull);

        // Locked layer cannot be mutated by applyLayerEditToProject either.
        expect(
          controller.applyLayerEditToProject(
            projectId: project.id,
            layerId: 'layer-subject-car',
            editedPngBase64: _editedPngBase64,
          ),
          isFalse,
        );

        await tester.tap(find.byTooltip('Close AI Re-Prompt sheet'));
        await tester.pumpAndSettle();

        // 2. Text layer shows manual editing guidance.
        controller.selectLayer('layer-headline-text');
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('editor-open-layer-reprompt-button')));
        await tester.pumpAndSettle();
        expect(
          find.text(
            'Edit text copy, font size, alignment, and color directly in the inspector. AI Re-Prompt is for PNG image layers.',
          ),
          findsOneWidget,
        );
        await tester.tap(find.byTooltip('Close AI Re-Prompt sheet'));
        await tester.pumpAndSettle();

        // 3. Shape layer shows manual editing guidance.
        controller.selectLayer('layer-bg-shape');
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('editor-open-layer-reprompt-button')));
        await tester.pumpAndSettle();
        expect(
          find.text(
            'Adjust fill, stroke, size, and rotation directly in the inspector. AI Re-Prompt is for PNG image layers.',
          ),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'Submitting layer_edit sends ONLY selected layer PNG, polls GET only, previews Before/After, applies to target layer only with Undo/Redo',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        int detailPolls = 0;
        final _RecordingLayerEditTransport transport =
            _RecordingLayerEditTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (method == 'GET' && uri.path == '/api/v1/quota/status') {
              return _quotaStatusOk(
                dailyUsed: detailPolls >= 2 ? 3 : 2,
                dailyRemaining: detailPolls >= 2 ? 12 : 13,
                monthlyRemaining: detailPolls >= 2 ? 87 : 88,
              );
            }
            if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
              return AuthHttpResponse(
                statusCode: 202,
                body: jsonEncode(
                  _layerEditJobSummaryMap(
                    jobId: 'job_car_edit_1',
                    status: 'queued',
                  ),
                ),
              );
            }
            if (method == 'GET' &&
                uri.path == '/api/v1/generate/jobs/job_car_edit_1') {
              detailPolls += 1;
              if (detailPolls == 1) {
                return AuthHttpResponse(
                  statusCode: 200,
                  body: jsonEncode(
                    _layerEditJobSummaryMap(
                      jobId: 'job_car_edit_1',
                      status: 'running',
                    ),
                  ),
                );
              }
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  ..._layerEditJobSummaryMap(
                    jobId: 'job_car_edit_1',
                    status: 'succeeded',
                  ),
                  'result': _layerEditResultMap(),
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
        final StudioProject project = _multiLayerImageProject();
        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
          jobPollDelays: const <Duration>[
            Duration(milliseconds: 25),
            Duration(milliseconds: 25),
          ],
        );
        addTearDown(controller.dispose);

        controller.setAuthenticatedSession(_googleSession());
        await controller.syncQuotaStatus(service);
        controller.openProject(project.id);
        controller.selectLayer('layer-subject-car');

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

        await tester.tap(find.byKey(const Key('editor-open-layer-reprompt-button')));
        await tester.pumpAndSettle();

        // Shows 1-generation cost notice and live quota.
        expect(find.textContaining('Uses 1 generation'), findsOneWidget);
        expect(find.textContaining('13/15 today'), findsOneWidget);
        expect(find.textContaining('88 shared left'), findsOneWidget);

        await tester.enterText(
          find.byKey(const Key('editor-layer-reprompt-field')),
          'Recolor to matte midnight blue with soft shadows',
        );
        await tester.pump();

        await tester.tap(find.byKey(const Key('editor-layer-reprompt-submit')));
        await tester.pump();

        // Shows background-safe progress state.
        expect(
          find.byKey(const Key('editor-layer-reprompt-progress')),
          findsOneWidget,
        );
        expect(find.textContaining('Working in the background'), findsOneWidget);
        expect(find.textContaining('24 hours'), findsOneWidget);

        // Advance timers for backoff polling until succeeded (GET only, zero re-POST).
        await tester.pump(const Duration(milliseconds: 30));
        await tester.pump(const Duration(milliseconds: 30));
        await tester.pumpAndSettle();

        final int postCount = transport.requests
            .where((String r) => r == 'POST /api/v1/generate/jobs')
            .length;
        expect(postCount, 1);
        expect(
          transport.requests
              .where((String r) => r == 'GET /api/v1/generate/jobs/job_car_edit_1')
              .length,
          greaterThanOrEqualTo(2),
        );

        // Verify POST body sent ONLY the selected layer PNG + target metadata.
        expect(transport.postBodies.length, 1);
        final Map<String, dynamic> postBody = transport.postBodies.first;
        expect(postBody['mode'], 'layer_edit');
        expect(postBody['image_base64'], _originalPngBase64);
        expect(postBody['image_mime_type'], 'image/png');
        expect(postBody['target_project_id'], 'proj-ai-1234');
        expect(postBody['target_layer_id'], 'layer-subject-car');
        expect(postBody['target_layer_name'], 'Car');
        expect(
          RegExp(r'^[A-Za-z0-9._:-]{8,128}$')
              .hasMatch(postBody['idempotency_key'].toString()),
          isTrue,
        );

        // Before / After preview is rendered with Apply & Discard buttons.
        expect(
          find.byKey(const Key('editor-layer-reprompt-preview')),
          findsOneWidget,
        );
        expect(find.text('Before'), findsOneWidget);
        expect(find.text('After'), findsOneWidget);
        expect(
          find.byKey(const Key('editor-layer-reprompt-apply')),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('editor-layer-reprompt-discard')),
          findsOneWidget,
        );

        // Apply to Layer!
        await tester.ensureVisible(
          find.byKey(const Key('editor-layer-reprompt-apply')),
        );
        await tester.tap(find.byKey(const Key('editor-layer-reprompt-apply')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('editor-layer-edit-applied-banner')),
          findsOneWidget,
        );

        final StudioProject afterApply = controller.activeProject!;
        expect(afterApply.layers.length, 3);
        // Untouched layers and z-index order preserved.
        expect(afterApply.layers[0].id, 'layer-bg-shape');
        expect(afterApply.layers[1].id, 'layer-subject-car');
        expect(afterApply.layers[2].id, 'layer-headline-text');
        expect(afterApply.layers[2].text, 'SUMMER DROP');

        final CanvasLayer editedCar = afterApply.layers[1];
        expect(editedCar.name, 'Car');
        expect(editedCar.x, 120);
        expect(editedCar.y, 220);
        expect(editedCar.width, 640);
        expect(editedCar.height, 480);
        expect(editedCar.rotation, 12.5);
        expect(editedCar.visible, isTrue);
        expect(editedCar.locked, isFalse);
        expect(editedCar.opacity, 0.95);
        expect(editedCar.imagePngBase64, _editedPngBase64);
        expect(editedCar.imageBytes, base64Decode(_editedPngBase64));

        // Duplicate apply of same jobId is blocked.
        expect(
          controller.applyLayerEditToProject(
            projectId: project.id,
            layerId: 'layer-subject-car',
            editedPngBase64: _editedPngBase64,
            jobId: 'job_car_edit_1',
          ),
          isFalse,
        );

        // Undo restores original PNG bytes & base64; Redo reapplies edited PNG.
        expect(controller.canUndo, isTrue);
        controller.undo();
        final CanvasLayer undoneCar = controller.activeProject!.layers[1];
        expect(undoneCar.imagePngBase64, _originalPngBase64);
        expect(undoneCar.imageBytes, base64Decode(_originalPngBase64));

        expect(controller.canRedo, isTrue);
        controller.redo();
        final CanvasLayer redoneCar = controller.activeProject!.layers[1];
        expect(redoneCar.imagePngBase64, _editedPngBase64);
        expect(redoneCar.imageBytes, base64Decode(_editedPngBase64));
      },
    );

    testWidgets(
      'Discard leaves original image layer untouched',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final _RecordingLayerEditTransport transport =
            _RecordingLayerEditTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (method == 'GET' && uri.path == '/api/v1/generate/jobs') {
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  'jobs': <Map<String, Object?>>[
                    _layerEditJobSummaryMap(
                      jobId: 'job_discard_1',
                      status: 'succeeded',
                    ),
                  ],
                }),
              );
            }
            if (method == 'GET' &&
                uri.path == '/api/v1/generate/jobs/job_discard_1') {
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  ..._layerEditJobSummaryMap(
                    jobId: 'job_discard_1',
                    status: 'succeeded',
                  ),
                  'result': _layerEditResultMap(),
                }),
              );
            }
            return _quotaStatusOk();
          },
        );

        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );
        final StudioProject project = _multiLayerImageProject();
        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
        );
        addTearDown(controller.dispose);

        controller.setAuthenticatedSession(_googleSession());
        await controller.syncBackgroundJobs(service);
        controller.openProject(project.id);
        controller.selectLayer('layer-subject-car');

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

        // Editor shows non-blocking ready banner for completed layer edit.
        expect(
          find.byKey(const Key('editor-layer-edit-ready-banner')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const Key('editor-layer-edit-ready-review-job_discard_1')),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('editor-layer-reprompt-discard')),
          findsOneWidget,
        );
        await tester.tap(find.byKey(const Key('editor-layer-reprompt-discard')));
        await tester.pumpAndSettle();

        final CanvasLayer car = controller.activeProject!.layers[1];
        expect(car.imagePngBase64, _originalPngBase64);
        expect(car.imageBytes, base64Decode(_originalPngBase64));
        expect(controller.dismissedJobIds.contains('job_discard_1'), isTrue);
      },
    );

    testWidgets(
      'ProjectsHomeScreen labels layer_edit cards, refuses openCompletedJobInEditor, and offers safe Orphan Recovery without overwriting existing projects',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final _RecordingLayerEditTransport transport =
            _RecordingLayerEditTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (method == 'GET' && uri.path == '/api/v1/generate/jobs') {
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  'jobs': <Map<String, Object?>>[
                    _layerEditJobSummaryMap(
                      jobId: 'job_orphan_1',
                      status: 'succeeded',
                      targetProjectId: 'proj-deleted-999',
                      targetLayerId: 'layer-missing-car',
                      targetLayerName: 'Deleted Car',
                    ),
                  ],
                }),
              );
            }
            if (method == 'GET' &&
                uri.path == '/api/v1/generate/jobs/job_orphan_1') {
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  ..._layerEditJobSummaryMap(
                    jobId: 'job_orphan_1',
                    status: 'succeeded',
                    targetProjectId: 'proj-deleted-999',
                    targetLayerId: 'layer-missing-car',
                    targetLayerName: 'Deleted Car',
                  ),
                  'result': _layerEditResultMap(layerName: 'Deleted Car'),
                }),
              );
            }
            return _quotaStatusOk();
          },
        );

        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);

        controller.setAuthenticatedSession(_googleSession());
        final int initialProjectCount = controller.projects.length;
        final List<String> initialProjectIds =
            controller.projects.map((StudioProject p) => p.id).toList();

        bool editorOpened = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: ProjectsHomeScreen(
              controller: controller,
              generateService: service,
              onOpenEditor: () => editorOpened = true,
              onOpenIntake: () {},
              onSignOut: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Card is clearly labeled with Layer Edit + targetLayerName.
        expect(find.textContaining('Layer Edit • Deleted Car'), findsOneWidget);

        // Generic openCompletedJobInEditor strictly refuses layer_edit jobs.
        expect(
          await controller.openCompletedJobInEditor(service, 'job_orphan_1'),
          isNull,
        );
        expect(controller.projects.length, initialProjectCount);

        // Tapping Review & Apply triggers safe orphan recovery dialog.
        await tester.tap(find.byKey(const Key('projects-job-open-job_orphan_1')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('projects-orphan-layer-edit-dialog')),
          findsOneWidget,
        );
        expect(editorOpened, isFalse);

        // Choose "Open as Standalone Design".
        await tester.tap(
          find.byKey(const Key('projects-orphan-standalone-button')),
        );
        await tester.pumpAndSettle();

        expect(editorOpened, isTrue);
        expect(controller.projects.length, initialProjectCount + 1);
        for (final String existingId in initialProjectIds) {
          expect(
            controller.projects.any((StudioProject p) => p.id == existingId),
            isTrue,
          );
        }
      },
    );

    test(
      'Sign-out and account switch clear previous user AI projects and block stale layer_edit callbacks',
      () async {
        final Completer<AuthHttpResponse> slowUserAEdit =
            Completer<AuthHttpResponse>();
        final _RecordingLayerEditTransport transport =
            _RecordingLayerEditTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
              return slowUserAEdit.future;
            }
            return _quotaStatusOk();
          },
        );
        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );

        final StudioController controller = StudioController();
        addTearDown(controller.dispose);

        // User A signs in and creates a private AI project.
        controller.setAuthenticatedSession(
          _googleSession(
            userId: 'google:user-a',
            email: 'user-a@example.com',
            token: 'token-user-a',
          ),
        );
        final StudioProject userAProject = controller.addGeneratedProject(
          _multiLayerImageProject(id: 'proj-user-a-secret'),
        );
        expect(
          controller.projects.any((StudioProject p) => p.id == userAProject.id),
          isTrue,
        );

        // Start in-flight layer_edit for User A, then sign out before response returns.
        final Future<GenerateJobResult> inFlight = controller.submitLayerEditJob(
          service,
          projectId: userAProject.id,
          layerId: 'layer-subject-car',
          prompt: 'User A secret edit',
        );

        controller.signOut();

        // User A's AI project is immediately cleared from memory on sign-out!
        expect(
          controller.projects.any((StudioProject p) => p.id == userAProject.id),
          isFalse,
        );
        expect(controller.activeProject, isNull);
        expect(controller.canUndo, isFalse);
        expect(controller.canRedo, isFalse);

        // User B signs in.
        controller.setAuthenticatedSession(
          _googleSession(
            userId: 'google:user-b',
            email: 'user-b@example.com',
            token: 'token-user-b',
          ),
        );

        // Complete User A's stale response -> must be rejected and never leak into User B.
        slowUserAEdit.complete(
          AuthHttpResponse(
            statusCode: 202,
            body: jsonEncode(
              _layerEditJobSummaryMap(
                jobId: 'job_stale_user_a',
                status: 'queued',
                targetProjectId: userAProject.id,
              ),
            ),
          ),
        );
        final GenerateJobResult staleResult = await inFlight;
        expect(staleResult.isSuccess, isFalse);
        expect(controller.backgroundJobs, isEmpty);
        expect(controller.cachedJobResults, isEmpty);

        // Direct account switch (User B -> User C without explicit signOut) also clears projects.
        controller.addGeneratedProject(
          _multiLayerImageProject(id: 'proj-user-b-secret'),
        );
        expect(
          controller.projects
              .any((StudioProject p) => p.id == 'proj-user-b-secret'),
          isTrue,
        );
        controller.setAuthenticatedSession(
          _googleSession(
            userId: 'google:user-c',
            email: 'user-c@example.com',
            token: 'token-user-c',
          ),
        );
        expect(
          controller.projects
              .any((StudioProject p) => p.id == 'proj-user-b-secret'),
          isFalse,
        );
      },
    );

    test(
      'Stable proj-job-<jobId> survives app relaunch for layer_edit targeting and NEVER targets a different project with the same generic layer ID',
      () async {
        const String originJobId = 'job_peel_origin_42';
        const String stableProjectId = 'proj-job-job_peel_origin_42';
        const String layerEditJobId = 'job_layer_edit_42';

        final Map<String, Object?> originJobDetail = <String, Object?>{
          'job_id': originJobId,
          'idempotency_key': 'peel-origin-key-42',
          'status': 'succeeded',
          'mode': 'raster_decompose',
          'aspect_ratio': '1:1',
          'prompt_preview': 'Peel sneaker photo into layers',
          'style_preset': null,
          'has_upload': true,
          'created_at': '2026-12-24T05:00:00Z',
          'updated_at': '2026-12-24T05:00:05Z',
          'completed_at': '2026-12-24T05:00:05Z',
          'expires_at': '2026-12-25T05:00:00Z',
          'layer_count': 1,
          'result': <String, Object?>{
            'mode': 'raster_decompose',
            'aspect_ratio': '1:1',
            'canvas_width': 1024,
            'canvas_height': 1024,
            'svg_markup': null,
            'preview_png_base64': _originalPngBase64,
            'layers': <Map<String, Object?>>[
              <String, Object?>{
                'id': 'layer-1',
                'name': 'Sneaker Subject',
                'type': 'image',
                'x': 80.0,
                'y': 140.0,
                'width': 600.0,
                'height': 500.0,
                'rotation': 5.0,
                'visible': true,
                'locked': false,
                'z_index': 0,
                'image_png_base64': _originalPngBase64,
              },
            ],
          },
        };

        final _RecordingLayerEditTransport transport =
            _RecordingLayerEditTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (method == 'GET' &&
                uri.path == '/api/v1/generate/jobs/$originJobId') {
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(originJobDetail),
              );
            }
            if (method == 'GET' &&
                uri.path == '/api/v1/generate/jobs/$layerEditJobId') {
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  ..._layerEditJobSummaryMap(
                    jobId: layerEditJobId,
                    status: 'succeeded',
                    targetProjectId: stableProjectId,
                    targetLayerId: 'layer-1',
                    targetLayerName: 'Sneaker Subject',
                  ),
                  'result': _layerEditResultMap(layerName: 'Sneaker Subject'),
                }),
              );
            }
            return _quotaStatusOk();
          },
        );

        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );

        // Session 1: open origin job -> deterministic proj-job-<jobId>, deduplicated on reopen.
        final StudioController session1 = StudioController();
        addTearDown(session1.dispose);
        session1.setAuthenticatedSession(_googleSession());

        final StudioProject? opened1 =
            await session1.openCompletedJobInEditor(service, originJobId);
        expect(opened1, isNotNull);
        expect(opened1!.id, stableProjectId);
        final int countAfterFirstOpen = session1.projects.length;

        final StudioProject? reopened1 =
            await session1.openCompletedJobInEditor(service, originJobId);
        expect(reopened1?.id, stableProjectId);
        expect(session1.projects.length, countAfterFirstOpen);

        // Simulated app relaunch (fresh StudioController):
        // Add an unrelated project that ALSO has a generic image layer id 'layer-1'.
        final StudioProject unrelatedOtherProject = StudioProject(
          id: 'proj-job-other_unrelated_job',
          title: 'Unrelated Other Design',
          preset: AspectPreset.square1x1,
          backgroundColor: const Color(0xFFFFFFFF),
          updatedAt: DateTime.utc(2026, 12, 24, 5, 30),
          layers: <CanvasLayer>[
            CanvasLayer(
              id: 'layer-1',
              name: 'Other Product',
              type: LayerType.image,
              x: 0,
              y: 0,
              width: 512,
              height: 512,
              imagePngBase64: _originalPngBase64,
              imageBytes: base64Decode(_originalPngBase64),
            ),
          ],
        );

        final StudioController session2 = StudioController(
          initialProjects: <StudioProject>[unrelatedOtherProject],
        );
        addTearDown(session2.dispose);
        session2.setAuthenticatedSession(_googleSession());

        // Before reopening the origin job, strict targeting MUST NOT match the unrelated project's 'layer-1'!
        expect(
          session2.findTargetImageLayer(
            projectId: stableProjectId,
            layerId: 'layer-1',
          ),
          isNull,
        );
        expect(
          session2.applyLayerEditToProject(
            projectId: stableProjectId,
            layerId: 'layer-1',
            editedPngBase64: _editedPngBase64,
            jobId: layerEditJobId,
          ),
          isFalse,
        );
        expect(
          session2.projects.first.layers.first.imagePngBase64,
          _originalPngBase64,
        );

        // Reopen the origin job after relaunch -> produces exact same stable 'proj-job-<originJobId>'.
        final StudioProject? restored =
            await session2.openCompletedJobInEditor(service, originJobId);
        expect(restored, isNotNull);
        expect(restored!.id, stableProjectId);

        // Now the layer_edit job matches exact (target_project_id, target_layer_id) and applies cleanly!
        final String? editedPng = await session2.fetchLayerEditResultPngBase64(
          service,
          layerEditJobId,
        );
        expect(editedPng, _editedPngBase64);

        final bool applied = session2.applyLayerEditToProject(
          projectId: stableProjectId,
          layerId: 'layer-1',
          editedPngBase64: editedPng!,
          jobId: layerEditJobId,
        );
        expect(applied, isTrue);

        // Origin project's 'layer-1' updated; unrelated project's 'layer-1' completely untouched!
        final StudioProject updatedOrigin = session2.projects
            .firstWhere((StudioProject p) => p.id == stableProjectId);
        final StudioProject untouchedOther = session2.projects
            .firstWhere((StudioProject p) => p.id == 'proj-job-other_unrelated_job');
        expect(updatedOrigin.layers.first.imagePngBase64, _editedPngBase64);
        expect(untouchedOther.layers.first.imagePngBase64, _originalPngBase64);
      },
    );
  });
}
