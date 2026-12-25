import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/main.dart';
import 'package:peel_studio/models/layer_model.dart';
import 'package:peel_studio/screens/intake_screen.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/state/studio_controller.dart';

/// Valid 1x1 transparent PNG encoded as base64.
const String _samplePngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

class _StubTransport implements AuthHttpTransport {
  _StubTransport(this.responder);

  final Future<AuthHttpResponse> Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) responder;

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) {
    return responder(method, uri, headers, body);
  }
}

Future<void> _tapScrollable(WidgetTester tester, Finder target) async {
  if (find.byType(Scrollable).evaluate().isNotEmpty) {
    await tester.scrollUntilVisible(
      target,
      150.0,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
  }
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

AuthSession _googleSession() {
  return const AuthSession(
    userId: 'google:creator-1',
    tenantId: 'tenant:creator-1',
    role: 'beta_creator',
    isAdmin: false,
    authProvider: 'google',
    displayName: 'Maya Creator',
    email: 'maya@example.com',
    accessToken: 'google-access-token-1',
    expiresAt: '2026-12-25T00:00:00Z',
  );
}

AuthSession _reviewerSession() {
  return const AuthSession(
    userId: 'demo-apple-review',
    tenantId: 'demo-apple-review',
    role: 'reviewer_demo',
    isAdmin: false,
    authProvider: 'review_password',
    displayName: 'App Review Demo',
    email: null,
    accessToken: 'review-access-token-1',
    expiresAt: '2026-12-25T00:00:00Z',
  );
}

AuthHttpResponse _readyQuotaResponse({
  int dailyUsed = 1,
  int dailyLimit = 15,
  int dailyRemaining = 14,
  int monthlyUsed = 4,
  int monthlyCap = 100,
  int monthlyRemaining = 96,
  String resetAt = '2026-12-25T00:00:00Z',
}) {
  return AuthHttpResponse(
    statusCode: 200,
    body: jsonEncode(<String, Object?>{
      'policy': 'option_b',
      'daily_limit': dailyLimit,
      'daily_used': dailyUsed,
      'daily_remaining': dailyRemaining,
      'reset_at': resetAt,
      'allowed_resolutions': <String>['1K'],
      'resolution_4k_enabled': false,
      'single_call_decomposition_only': true,
      'monthly_global_cap': monthlyCap,
      'monthly_global_used': monthlyUsed,
      'monthly_remaining': monthlyRemaining,
      'monthly_budget_cap_usd': 20.0,
      'unit_price_configured': true,
      'generation_enabled': true,
      'fail_closed_reason': null,
    }),
  );
}

void main() {
  group('IntakeScreen — Live AI Generate & Upload-to-Peel flows', () {
    testWidgets(
      'live Google session generates SVG + PNG + text layers and opens Editor',
      (WidgetTester tester) async {
        final StudioController controller = StudioController(
          jobPollDelays: const <Duration>[Duration(milliseconds: 10)],
        )..setAuthenticatedSession(_googleSession());

        final GenerateService generateService = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _StubTransport(
            (String method, Uri uri, Map<String, String> headers,
                String? body) async {
              if (method == 'GET' && uri.path.endsWith('/api/v1/quota/status')) {
                return _readyQuotaResponse(dailyUsed: 2, dailyRemaining: 13);
              }
              if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
                return AuthHttpResponse(
                  statusCode: 202,
                  body: jsonEncode(<String, Object?>{
                    'job_id': 'job_gen_1',
                    'idempotency_key': 'peel-gen-1',
                    'status': 'queued',
                    'mode': 'svg_layering',
                    'aspect_ratio': '1:1',
                    'prompt_preview': 'Warm coffee shop promo card',
                    'style_preset': 'studio_clean',
                    'has_upload': false,
                    'created_at': '2026-12-24T04:10:00Z',
                    'updated_at': '2026-12-24T04:10:00Z',
                    'quota': <String, Object?>{
                      'daily_used': 2,
                      'daily_limit': 15,
                      'daily_remaining': 13,
                      'reset_at': '2026-12-25T00:00:00Z',
                      'monthly_used': 5,
                      'monthly_limit': 100,
                      'monthly_remaining': 95,
                    },
                  }),
                );
              }
              if (method == 'GET' &&
                  uri.path == '/api/v1/generate/jobs/job_gen_1') {
                return AuthHttpResponse(
                  statusCode: 200,
                  body: jsonEncode(<String, Object?>{
                    'job_id': 'job_gen_1',
                    'idempotency_key': 'peel-gen-1',
                    'status': 'succeeded',
                    'mode': 'svg_layering',
                    'aspect_ratio': '1:1',
                    'prompt_preview': 'Warm coffee shop promo card',
                    'style_preset': 'studio_clean',
                    'has_upload': false,
                    'created_at': '2026-12-24T04:10:00Z',
                    'updated_at': '2026-12-24T04:10:05Z',
                    'layer_count': 2,
                    'quota': <String, Object?>{
                      'daily_used': 2,
                      'daily_limit': 15,
                      'daily_remaining': 13,
                      'reset_at': '2026-12-25T00:00:00Z',
                      'monthly_used': 5,
                      'monthly_limit': 100,
                      'monthly_remaining': 95,
                    },
                    'result': <String, Object?>{
                      'mode': 'svg_layering',
                      'aspect_ratio': '1:1',
                      'canvas_width': 1080,
                      'canvas_height': 1080,
                      'svg_markup': '<svg></svg>',
                      'preview_png_base64': _samplePngBase64,
                      'layers': <Map<String, Object?>>[
                        <String, Object?>{
                          'id': 'ai-bg-1',
                          'name': 'Background Illustration',
                          'type': 'image',
                          'x': 0.0,
                          'y': 0.0,
                          'width': 1080.0,
                          'height': 1080.0,
                          'z_index': 0,
                          'image_png_base64': _samplePngBase64,
                        },
                        <String, Object?>{
                          'id': 'ai-text-1',
                          'name': 'Promo Headline',
                          'type': 'text',
                          'x': 120.0,
                          'y': 200.0,
                          'width': 840.0,
                          'height': 160.0,
                          'z_index': 1,
                          'text': 'Roast Weekend',
                          'font_size': 72.0,
                          'text_color_hex': '#111827',
                          'text_align': 'center',
                        },
                      ],
                      'quota': <String, Object?>{
                        'daily_used': 2,
                        'daily_limit': 15,
                        'daily_remaining': 13,
                        'reset_at': '2026-12-25T00:00:00Z',
                        'monthly_used': 5,
                        'monthly_limit': 100,
                        'monthly_remaining': 95,
                      },
                    },
                  }),
                );
              }
              return const AuthHttpResponse(statusCode: 404, body: '{}');
            },
          ),
        );

        bool openedEditor = false;
        await tester.pumpWidget(
          MaterialApp(
            home: IntakeScreen(
              controller: controller,
              generateService: generateService,
              onBackToProjects: () {},
              onOpenEditor: () => openedEditor = true,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('intake-prompt-field')),
          'Warm coffee shop promo card',
        );
        await tester.pump();

        await _tapScrollable(
          tester,
          find.byKey(const Key('intake-generate-button')),
        );

        expect(openedEditor, isTrue);
        expect(controller.dailyAiRemaining, 13);
        expect(controller.activeProject, isNotNull);
        expect(controller.activeProject!.layers.length, 2);
        expect(controller.activeProject!.layers[0].type, LayerType.image);
        expect(controller.activeProject!.layers[1].type, LayerType.text);
        expect(controller.activeProject!.layers[1].text, 'Roast Weekend');
      },
    );

    testWidgets(
      'live Google session peels uploaded PNG into transparent layers and opens Editor',
      (WidgetTester tester) async {
        final StudioController controller = StudioController(
          jobPollDelays: const <Duration>[Duration(milliseconds: 10)],
        )..setAuthenticatedSession(_googleSession());
        final Uint8List samplePng = base64Decode(_samplePngBase64);

        final GenerateService generateService = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _StubTransport(
            (String method, Uri uri, Map<String, String> headers,
                String? body) async {
              if (method == 'GET' && uri.path.endsWith('/api/v1/quota/status')) {
                return _readyQuotaResponse();
              }
              if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
                final Map<String, dynamic> req =
                    jsonDecode(body!) as Map<String, dynamic>;
                expect(req['mode'], 'raster_decompose');
                expect(req['image_mime_type'], 'image/png');
                expect(req['image_base64'], _samplePngBase64);
                expect(req['idempotency_key'], isA<String>());
                return AuthHttpResponse(
                  statusCode: 202,
                  body: jsonEncode(<String, Object?>{
                    'job_id': 'job_peel_1',
                    'idempotency_key': req['idempotency_key'],
                    'status': 'queued',
                    'mode': 'raster_decompose',
                    'aspect_ratio': '1:1',
                    'prompt_preview': 'Peel this image',
                    'has_upload': true,
                    'created_at': '2026-12-24T04:10:00Z',
                    'updated_at': '2026-12-24T04:10:00Z',
                    'quota': <String, Object?>{
                      'daily_used': 1,
                      'daily_limit': 15,
                      'daily_remaining': 14,
                      'reset_at': '2026-12-25T00:00:00Z',
                      'monthly_used': 1,
                      'monthly_limit': 100,
                      'monthly_remaining': 99,
                    },
                  }),
                );
              }
              if (method == 'GET' &&
                  uri.path == '/api/v1/generate/jobs/job_peel_1') {
                return AuthHttpResponse(
                  statusCode: 200,
                  body: jsonEncode(<String, Object?>{
                    'job_id': 'job_peel_1',
                    'idempotency_key': 'peel-key-1',
                    'status': 'succeeded',
                    'mode': 'raster_decompose',
                    'aspect_ratio': '1:1',
                    'prompt_preview': 'Peel this image',
                    'has_upload': true,
                    'created_at': '2026-12-24T04:10:00Z',
                    'updated_at': '2026-12-24T04:10:04Z',
                    'layer_count': 3,
                    'result': <String, Object?>{
                      'mode': 'raster_decompose',
                      'aspect_ratio': '1:1',
                      'canvas_width': 1080,
                      'canvas_height': 1080,
                      'svg_markup': null,
                      'preview_png_base64': null,
                      'layers': <Map<String, Object?>>[
                        <String, Object?>{
                          'id': 'peel-0',
                          'name': 'Background',
                          'type': 'image',
                          'x': 0.0,
                          'y': 0.0,
                          'width': 1080.0,
                          'height': 1080.0,
                          'z_index': 0,
                          'image_png_base64': _samplePngBase64,
                        },
                        <String, Object?>{
                          'id': 'peel-1',
                          'name': 'Product Subject',
                          'type': 'image',
                          'x': 200.0,
                          'y': 180.0,
                          'width': 680.0,
                          'height': 720.0,
                          'z_index': 1,
                          'image_png_base64': _samplePngBase64,
                        },
                        <String, Object?>{
                          'id': 'peel-2',
                          'name': 'Sticker Overlay',
                          'type': 'image',
                          'x': 720.0,
                          'y': 80.0,
                          'width': 240.0,
                          'height': 240.0,
                          'z_index': 2,
                          'image_png_base64': _samplePngBase64,
                        },
                      ],
                      'quota': <String, Object?>{
                        'daily_used': 1,
                        'daily_limit': 15,
                        'daily_remaining': 14,
                        'reset_at': '2026-12-25T00:00:00Z',
                        'monthly_used': 1,
                        'monthly_limit': 100,
                        'monthly_remaining': 99,
                      },
                    },
                  }),
                );
              }
              return const AuthHttpResponse(statusCode: 404, body: '{}');
            },
          ),
        );

        bool openedEditor = false;
        await tester.pumpWidget(
          MaterialApp(
            home: IntakeScreen(
              controller: controller,
              generateService: generateService,
              imagePickerCallback: () async => PickedImageData(
                bytes: samplePng,
                fileName: 'coffee-cup.png',
                mimeType: 'image/png',
              ),
              onBackToProjects: () {},
              onOpenEditor: () => openedEditor = true,
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Switch to Upload Image to Peel tab
        await tester.tap(find.byKey(const Key('intake-tab-upload')));
        await tester.pumpAndSettle();

        // Select PNG Layers mode
        await tester.tap(find.text('PNG Layers'));
        await tester.pumpAndSettle();

        // Pick mocked PNG image
        await _tapScrollable(
          tester,
          find.byKey(const Key('intake-pick-image-button')),
        );
        expect(
          find.byKey(const Key('intake-selected-image-card')),
          findsOneWidget,
        );
        expect(find.text('coffee-cup.png'), findsOneWidget);

        // Submit Peel
        await _tapScrollable(
          tester,
          find.byKey(const Key('intake-peel-submit-button')),
        );

        expect(openedEditor, isTrue);
        expect(controller.activeProject!.layers.length, 3);
        expect(controller.activeProject!.layers[0].type, LayerType.image);
      },
    );

    testWidgets(
      'gates AI actions honestly for reviewer demo and signed-out / unavailable cloud AI state',
      (WidgetTester tester) async {
        final GenerateService configuredService = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _StubTransport(
            (String method, Uri uri, Map<String, String> headers,
                    String? body) async =>
                const AuthHttpResponse(statusCode: 500, body: '{}'),
          ),
        );

        // 1. Reviewer demo session -> AI Generate gated
        final StudioController reviewerController = StudioController()
          ..setAuthenticatedSession(_reviewerSession());

        await tester.pumpWidget(
          MaterialApp(
            home: IntakeScreen(
              controller: reviewerController,
              generateService: configuredService,
              onBackToProjects: () {},
              onOpenEditor: () {},
            ),
          ),
        );

        expect(
          find.byKey(const Key('intake-generate-gated-banner')),
          findsOneWidget,
        );
        expect(find.textContaining('Local Studio'), findsNothing);
        final FilledButton gatedBtn = tester.widget<FilledButton>(
          find.byKey(const Key('intake-generate-gated-button')),
        );
        expect(gatedBtn.onPressed, isNull);

        // 2. Signed-out / Cloud AI unavailable boundary -> AI Generate gated
        final StudioController signedOutController = StudioController();

        await tester.pumpWidget(
          MaterialApp(
            home: IntakeScreen(
              key: const ValueKey<String>('signed-out-intake'),
              controller: signedOutController,
              generateService: GenerateService(apiBaseUrl: ''),
              onBackToProjects: () {},
              onOpenEditor: () {},
            ),
          ),
        );

        expect(
          find.byKey(const Key('intake-generate-gated-banner')),
          findsOneWidget,
        );
        expect(find.textContaining('Local Studio'), findsNothing);
        final FilledButton gatedUnavailableBtn = tester.widget<FilledButton>(
          find.byKey(const Key('intake-generate-gated-button')),
        );
        expect(gatedUnavailableBtn.onPressed, isNull);
      },
    );

    testWidgets(
      'renders generated LayerType.image + live text inside full PeelStudioApp Editor',
      (WidgetTester tester) async {
        final StudioController controller = StudioController(
          jobPollDelays: const <Duration>[Duration(milliseconds: 10)],
        );
        final AuthService authService = AuthService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _StubTransport(
            (String method, Uri uri, Map<String, String> headers,
                    String? body) async =>
                AuthHttpResponse(
              statusCode: 200,
              body: jsonEncode(<String, Object?>{
                'access_token': 'google-e2e-token',
                'token_type': 'bearer',
                'expires_at': '2026-12-25T00:00:00Z',
                'session': <String, Object?>{
                  'user_id': 'google:e2e-1',
                  'tenant_id': 'tenant:e2e-1',
                  'role': 'beta_creator',
                  'is_admin': false,
                  'auth_provider': 'google',
                  'display_name': 'E2E Creator',
                  'email': 'e2e@example.com',
                  'expires_at': '2026-12-25T00:00:00Z',
                },
              }),
            ),
          ),
        );
        final GenerateService generateService = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _StubTransport(
            (String method, Uri uri, Map<String, String> headers,
                String? body) async {
              if (method == 'GET' && uri.path.endsWith('/api/v1/quota/status')) {
                return _readyQuotaResponse();
              }
              if (method == 'GET' && uri.path == '/api/v1/generate/jobs') {
                return AuthHttpResponse(
                  statusCode: 200,
                  body: jsonEncode(<String, Object?>{'jobs': <Object?>[]}),
                );
              }
              if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
                return AuthHttpResponse(
                  statusCode: 202,
                  body: jsonEncode(<String, Object?>{
                    'job_id': 'job_e2e_1',
                    'idempotency_key': 'peel-e2e-1',
                    'status': 'queued',
                    'mode': 'svg_layering',
                    'aspect_ratio': '1:1',
                    'prompt_preview': 'E2E layered graphic',
                    'has_upload': false,
                    'created_at': '2026-12-24T04:10:00Z',
                    'updated_at': '2026-12-24T04:10:00Z',
                  }),
                );
              }
              if (method == 'GET' &&
                  uri.path == '/api/v1/generate/jobs/job_e2e_1') {
                return AuthHttpResponse(
                  statusCode: 200,
                  body: jsonEncode(<String, Object?>{
                    'job_id': 'job_e2e_1',
                    'idempotency_key': 'peel-e2e-1',
                    'status': 'succeeded',
                    'mode': 'svg_layering',
                    'aspect_ratio': '1:1',
                    'prompt_preview': 'E2E layered graphic',
                    'has_upload': false,
                    'created_at': '2026-12-24T04:10:00Z',
                    'updated_at': '2026-12-24T04:10:04Z',
                    'layer_count': 2,
                    'result': <String, Object?>{
                      'mode': 'svg_layering',
                      'aspect_ratio': '1:1',
                      'canvas_width': 1080,
                      'canvas_height': 1080,
                      'svg_markup': '<svg></svg>',
                      'preview_png_base64': _samplePngBase64,
                      'layers': <Map<String, Object?>>[
                        <String, Object?>{
                          'id': 'e2e-bg',
                          'name': 'Hero PNG',
                          'type': 'image',
                          'x': 0.0,
                          'y': 0.0,
                          'width': 1080.0,
                          'height': 1080.0,
                          'z_index': 0,
                          'image_png_base64': _samplePngBase64,
                        },
                        <String, Object?>{
                          'id': 'e2e-txt',
                          'name': 'Hero Title',
                          'type': 'text',
                          'x': 100.0,
                          'y': 140.0,
                          'width': 880.0,
                          'height': 160.0,
                          'z_index': 1,
                          'text': 'Peel Studio Live',
                          'font_size': 76.0,
                          'text_color_hex': '#111827',
                          'text_align': 'center',
                        },
                      ],
                      'quota': <String, Object?>{
                        'daily_used': 1,
                        'daily_limit': 15,
                        'daily_remaining': 14,
                        'reset_at': '2026-12-25T00:00:00Z',
                        'monthly_used': 1,
                        'monthly_limit': 100,
                        'monthly_remaining': 99,
                      },
                    },
                  }),
                );
              }
              return const AuthHttpResponse(statusCode: 404, body: '{}');
            },
          ),
        );

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: authService,
            generateService: generateService,
            googleIdTokenProvider: () async => 'verified-e2e-google-token',
          ),
        );

        // Sign in with Google
        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'e2e@example.com',
        );
        await tester.pump();
        await _tapScrollable(
          tester,
          find.byKey(const Key('signin-continue-button')),
        );
        expect(find.text('Your Projects'), findsOneWidget);

        // Open Intake -> Generate -> lands in Editor with Image + live text
        await _tapScrollable(
          tester,
          find.byKey(const Key('home-open-intake-button')),
        );
        await tester.enterText(
          find.byKey(const Key('intake-prompt-field')),
          'E2E layered graphic',
        );
        await tester.pump();
        await _tapScrollable(
          tester,
          find.byKey(const Key('intake-generate-button')),
        );

        expect(find.byKey(const Key('editor-export-button')), findsOneWidget);
        expect(find.text('Peel Studio Live'), findsWidgets);
        expect(find.byType(Image), findsWidgets);
      },
    );
  });
}
