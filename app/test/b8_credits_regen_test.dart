import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/screens/intake_screen.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/state/studio_controller.dart';
import 'package:peel_studio/theme/peel_theme.dart';

/// Valid 1x1 transparent PNG encoded as base64.
const String _samplePngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

class _RecordingTransport implements AuthHttpTransport {
  _RecordingTransport(this.handler);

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
      final Object? decoded = jsonDecode(body);
      if (decoded is Map<String, dynamic>) {
        postBodies.add(decoded);
      }
    }
    return handler(method, uri, headers, body);
  }
}

AuthSession _googleSession() {
  return const AuthSession(
    userId: 'google:b8-creator-1',
    tenantId: 'tenant:b8-creator-1',
    role: 'beta_creator',
    isAdmin: false,
    authProvider: 'google',
    displayName: 'B8 Creator',
    email: 'b8-creator@example.com',
    accessToken: 'google-access-token-b8',
    expiresAt: '2026-12-25T00:00:00Z',
  );
}

AuthHttpResponse _quotaStatusResponse({
  int dailyLimit = 15,
  int dailyUsed = 2,
  int dailyRemaining = 13,
  int monthlyCap = 100,
  int monthlyUsed = 10,
  int monthlyRemaining = 90,
  bool generationEnabled = true,
  String? failClosedReason,
}) {
  return AuthHttpResponse(
    statusCode: 200,
    body: jsonEncode(<String, Object?>{
      'daily_limit': dailyLimit,
      'daily_used': dailyUsed,
      'daily_remaining': dailyRemaining,
      'reset_at': '2026-12-25T00:00:00Z',
      'monthly_global_cap': monthlyCap,
      'monthly_global_used': monthlyUsed,
      'monthly_remaining': monthlyRemaining,
      'unit_price_configured': true,
      'generation_enabled': generationEnabled,
      'fail_closed_reason': failClosedReason,
    }),
  );
}

Map<String, Object?> _jobResultPayload({
  required int dailyUsed,
  required int dailyRemaining,
  required int monthlyUsed,
  required int monthlyRemaining,
}) {
  return <String, Object?>{
    'mode': 'svg_layering',
    'aspect_ratio': '1:1',
    'canvas_width': 1080,
    'canvas_height': 1080,
    'svg_markup': '<svg></svg>',
    'preview_png_base64': _samplePngBase64,
    'layers': <Map<String, Object?>>[
      <String, Object?>{
        'id': 'ai-layer-1',
        'name': 'Hero Graphic',
        'type': 'image',
        'x': 0.0,
        'y': 0.0,
        'width': 1080.0,
        'height': 1080.0,
        'z_index': 0,
        'image_png_base64': _samplePngBase64,
      },
    ],
    'quota': <String, Object?>{
      'daily_used': dailyUsed,
      'daily_limit': 15,
      'daily_remaining': dailyRemaining,
      'reset_at': '2026-12-25T00:00:00Z',
      'monthly_used': monthlyUsed,
      'monthly_limit': 100,
      'monthly_remaining': monthlyRemaining,
    },
  };
}

Future<void> _scrollTo(WidgetTester tester, Finder target) async {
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
}

void main() {
  group('Build 1.0 (8) Intake AI Credits & Regeneration UX', () {
    testWidgets(
      'displays visible 1 credit cost on Generate and Upload-to-Peel tabs and distinguishes Refresh status (0 credits)',
      (WidgetTester tester) async {
        final Completer<AuthHttpResponse> pollCompleter =
            Completer<AuthHttpResponse>();
        final StudioController controller = StudioController(
          jobPollDelays: const <Duration>[Duration(seconds: 60)],
        )..setAuthenticatedSession(_googleSession());

        int chargedCount = 0;
        final _RecordingTransport transport = _RecordingTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (method == 'GET' && uri.path == '/api/v1/quota/status') {
              final int dailyUsed = 2 + chargedCount;
              final int monthlyUsed = 10 + chargedCount;
              return _quotaStatusResponse(
                dailyUsed: dailyUsed,
                dailyRemaining: 15 - dailyUsed,
                monthlyUsed: monthlyUsed,
                monthlyRemaining: 100 - monthlyUsed,
              );
            }
            if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
              chargedCount += 1;
              final int dailyUsed = 2 + chargedCount;
              final int monthlyUsed = 10 + chargedCount;
              final Map<String, dynamic> req =
                  jsonDecode(body!) as Map<String, dynamic>;
              return AuthHttpResponse(
                statusCode: 202,
                body: jsonEncode(<String, Object?>{
                  'job_id': 'job_b8_copy_1',
                  'idempotency_key': req['idempotency_key'],
                  'status': 'queued',
                  'mode': 'svg_layering',
                  'aspect_ratio': '1:1',
                  'prompt_preview': 'Minimal studio promo poster',
                  'has_upload': false,
                  'created_at': '2026-12-24T04:10:00Z',
                  'updated_at': '2026-12-24T04:10:00Z',
                  'quota': <String, Object?>{
                    'daily_used': dailyUsed,
                    'daily_limit': 15,
                    'daily_remaining': 15 - dailyUsed,
                    'reset_at': '2026-12-25T00:00:00Z',
                    'monthly_used': monthlyUsed,
                    'monthly_limit': 100,
                    'monthly_remaining': 100 - monthlyUsed,
                  },
                }),
              );
            }
            return pollCompleter.future;
          },
        );

        final GenerateService generateService = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: IntakeScreen(
              controller: controller,
              generateService: generateService,
              imagePickerCallback: () async => PickedImageData(
                bytes: Uint8List.fromList(base64Decode(_samplePngBase64)),
                fileName: 'sample.png',
                mimeType: 'image/png',
              ),
              onBackToProjects: () {},
              onOpenEditor: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Generate tab shows explicit 1 credit cost before spending
        expect(find.text('Generate Layered Design (1 credit)'), findsOneWidget);
        expect(find.text('Regenerate Variant (1 credit)'), findsOneWidget);
        expect(find.textContaining('1 credit'), findsWidgets);

        // Switch to Upload Image to Peel tab and verify 1 credit cost there too
        await tester.tap(find.byKey(const Key('intake-tab-upload')));
        await tester.pumpAndSettle();
        expect(find.text('Peel Image into Layers (1 credit)'), findsOneWidget);
        expect(find.text('Regenerate Variant (1 credit)'), findsOneWidget);

        // Switch back to Generate tab, submit a job, and verify active card shows
        // "Refresh status (0 credits)" and immediate 202 counter decrement.
        await tester.tap(find.byKey(const Key('intake-tab-generate')));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const Key('intake-prompt-field')),
          'Minimal studio promo poster',
        );
        await tester.pump();
        final Finder genBtn = find.byKey(const Key('intake-generate-button'));
        await _scrollTo(tester, genBtn);
        await tester.tap(genBtn);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(controller.dailyAiRemaining, 12);
        expect(controller.monthlyAiRemaining, 89);
        expect(find.text('Refresh status (0 credits)'), findsOneWidget);
        expect(find.textContaining('12/15'), findsWidgets);
        expect(find.textContaining('89'), findsWidgets);

        controller.dispose();
      },
    );

    testWidgets(
      'deliberate Regenerate Variant (1 credit) sends a fresh idempotency_key and decrements daily + shared pool immediately on 202',
      (WidgetTester tester) async {
        final Set<String> chargedKeys = <String>{};
        int submitCount = 0;
        final StudioController controller = StudioController(
          jobPollDelays: const <Duration>[Duration(milliseconds: 10)],
        )..setAuthenticatedSession(_googleSession());

        final _RecordingTransport transport = _RecordingTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (method == 'GET' && uri.path == '/api/v1/quota/status') {
              final int dailyUsed = 2 + chargedKeys.length;
              final int monthlyUsed = 10 + chargedKeys.length;
              return _quotaStatusResponse(
                dailyUsed: dailyUsed,
                dailyRemaining: 15 - dailyUsed,
                monthlyUsed: monthlyUsed,
                monthlyRemaining: 100 - monthlyUsed,
              );
            }
            if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
              submitCount += 1;
              final Map<String, dynamic> req =
                  jsonDecode(body!) as Map<String, dynamic>;
              final String key = req['idempotency_key'] as String;
              chargedKeys.add(key);
              final int dailyUsed = 2 + chargedKeys.length;
              final int dailyRemaining = 15 - dailyUsed;
              final int monthlyUsed = 10 + chargedKeys.length;
              final int monthlyRemaining = 100 - monthlyUsed;
              return AuthHttpResponse(
                statusCode: 202,
                body: jsonEncode(<String, Object?>{
                  'job_id': 'job_b8_variant_$submitCount',
                  'idempotency_key': key,
                  'status': 'queued',
                  'mode': 'svg_layering',
                  'aspect_ratio': '1:1',
                  'prompt_preview': req['prompt'],
                  'has_upload': false,
                  'created_at': '2026-12-24T04:10:00Z',
                  'updated_at': '2026-12-24T04:10:00Z',
                  'quota': <String, Object?>{
                    'daily_used': dailyUsed,
                    'daily_limit': 15,
                    'daily_remaining': dailyRemaining,
                    'reset_at': '2026-12-25T00:00:00Z',
                    'monthly_used': monthlyUsed,
                    'monthly_limit': 100,
                    'monthly_remaining': monthlyRemaining,
                  },
                }),
              );
            }
            if (method == 'GET' &&
                uri.path.startsWith('/api/v1/generate/jobs/job_b8_variant_')) {
              final int idx = int.parse(uri.path.split('_').last);
              final int dailyUsed = 2 + idx;
              final int dailyRemaining = 15 - dailyUsed;
              final int monthlyUsed = 10 + idx;
              final int monthlyRemaining = 100 - monthlyUsed;
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  'job_id': 'job_b8_variant_$idx',
                  'idempotency_key': 'key-$idx',
                  'status': 'succeeded',
                  'mode': 'svg_layering',
                  'aspect_ratio': '1:1',
                  'prompt_preview': 'Bold geometric launch badge',
                  'has_upload': false,
                  'created_at': '2026-12-24T04:10:00Z',
                  'updated_at': '2026-12-24T04:10:02Z',
                  'layer_count': 1,
                  'quota': <String, Object?>{
                    'daily_used': dailyUsed,
                    'daily_limit': 15,
                    'daily_remaining': dailyRemaining,
                    'reset_at': '2026-12-25T00:00:00Z',
                    'monthly_used': monthlyUsed,
                    'monthly_limit': 100,
                    'monthly_remaining': monthlyRemaining,
                  },
                  'result': _jobResultPayload(
                    dailyUsed: dailyUsed,
                    dailyRemaining: dailyRemaining,
                    monthlyUsed: monthlyUsed,
                    monthlyRemaining: monthlyRemaining,
                  ),
                }),
              );
            }
            return const AuthHttpResponse(statusCode: 404, body: '{}');
          },
        );

        final GenerateService generateService = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: IntakeScreen(
              controller: controller,
              generateService: generateService,
              onBackToProjects: () {},
              onOpenEditor: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('intake-prompt-field')),
          'Bold geometric launch badge',
        );
        await tester.pump();

        // First generation (1 credit)
        final Finder genBtn = find.byKey(const Key('intake-generate-button'));
        await _scrollTo(tester, genBtn);
        await tester.tap(genBtn);
        await tester.pumpAndSettle();

        expect(transport.postBodies.length, 1);
        expect(controller.dailyAiRemaining, 12);
        expect(controller.monthlyAiRemaining, 89);

        // Deliberate Regenerate Variant (1 credit) with same prompt -> fresh idempotency_key
        final Finder regenBtn =
            find.byKey(const Key('intake-regenerate-button'));
        await _scrollTo(tester, regenBtn);
        await tester.tap(regenBtn);
        await tester.pumpAndSettle();

        expect(transport.postBodies.length, 2);
        final String key1 =
            transport.postBodies[0]['idempotency_key'] as String;
        final String key2 =
            transport.postBodies[1]['idempotency_key'] as String;
        expect(key1, isNotEmpty);
        expect(key2, isNotEmpty);
        expect(key2, isNot(equals(key1)));
        expect(
          transport.postBodies[1]['prompt'],
          transport.postBodies[0]['prompt'],
        );
        expect(controller.dailyAiRemaining, 11);
        expect(controller.monthlyAiRemaining, 88);
        expect(find.textContaining('11/15'), findsWidgets);
        expect(find.textContaining('88'), findsWidgets);
      },
    );

    testWidgets(
      'double-submit protection prevents duplicate POST calls while submission is in flight',
      (WidgetTester tester) async {
        final Completer<AuthHttpResponse> submitCompleter =
            Completer<AuthHttpResponse>();
        final StudioController controller = StudioController(
          jobPollDelays: const <Duration>[Duration(seconds: 60)],
        )..setAuthenticatedSession(_googleSession());

        int chargedCount = 0;
        final _RecordingTransport transport = _RecordingTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (method == 'GET' && uri.path == '/api/v1/quota/status') {
              final int dailyUsed = 2 + chargedCount;
              final int monthlyUsed = 10 + chargedCount;
              return _quotaStatusResponse(
                dailyUsed: dailyUsed,
                dailyRemaining: 15 - dailyUsed,
                monthlyUsed: monthlyUsed,
                monthlyRemaining: 100 - monthlyUsed,
              );
            }
            if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
              chargedCount += 1;
              return submitCompleter.future;
            }
            return const AuthHttpResponse(statusCode: 200, body: '{}');
          },
        );

        final GenerateService generateService = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: IntakeScreen(
              controller: controller,
              generateService: generateService,
              onBackToProjects: () {},
              onOpenEditor: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('intake-prompt-field')),
          'Double tap guard test poster',
        );
        await tester.pump();

        final Finder regenBtn =
            find.byKey(const Key('intake-regenerate-button'));
        await _scrollTo(tester, regenBtn);

        // Rapid double-tap on Regenerate Variant while POST is still pending
        await tester.tap(regenBtn);
        await tester.pump();
        await tester.tap(regenBtn, warnIfMissed: false);
        await tester.pump();

        expect(transport.postBodies.length, 1);

        // Complete the pending 202 and verify counters decrement once
        submitCompleter.complete(
          AuthHttpResponse(
            statusCode: 202,
            body: jsonEncode(<String, Object?>{
              'job_id': 'job_b8_double_1',
              'idempotency_key': transport.postBodies.first['idempotency_key'],
              'status': 'queued',
              'mode': 'svg_layering',
              'aspect_ratio': '1:1',
              'prompt_preview': 'Double tap guard test poster',
              'has_upload': false,
              'created_at': '2026-12-24T04:10:00Z',
              'updated_at': '2026-12-24T04:10:00Z',
              'quota': <String, Object?>{
                'daily_used': 3,
                'daily_limit': 15,
                'daily_remaining': 12,
                'reset_at': '2026-12-25T00:00:00Z',
                'monthly_used': 11,
                'monthly_limit': 100,
                'monthly_remaining': 89,
              },
            }),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        expect(transport.postBodies.length, 1);
        expect(controller.dailyAiRemaining, 12);
        expect(controller.monthlyAiRemaining, 89);

        controller.dispose();
      },
    );

    testWidgets(
      'blocks both Generate and Regenerate Variant before any network call when daily or shared pool credits are 0',
      (WidgetTester tester) async {
        // Case 1: Daily exhausted (0/15), shared pool > 0
        final StudioController dailyController = StudioController()
          ..setAuthenticatedSession(_googleSession());
        final _RecordingTransport dailyTransport = _RecordingTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            return _quotaStatusResponse(
              dailyUsed: 15,
              dailyRemaining: 0,
              monthlyUsed: 15,
              monthlyRemaining: 85,
              generationEnabled: false,
              failClosedReason: 'Daily generation limit reached.',
            );
          },
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: IntakeScreen(
              controller: dailyController,
              generateService: GenerateService(
                apiBaseUrl: 'https://api.peelstudio.example',
                transport: dailyTransport,
              ),
              onBackToProjects: () {},
              onOpenEditor: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        final FilledButton dailyGenBtn = tester.widget<FilledButton>(
          find.byKey(const Key('intake-generate-gated-button')),
        );
        final OutlinedButton dailyRegenBtn = tester.widget<OutlinedButton>(
          find.byKey(const Key('intake-regenerate-button')),
        );
        expect(dailyGenBtn.onPressed, isNull);
        expect(dailyRegenBtn.onPressed, isNull);
        expect(dailyTransport.postBodies, isEmpty);

        // Case 2: Shared pool exhausted (0 remaining), daily > 0
        final StudioController sharedController = StudioController()
          ..setAuthenticatedSession(_googleSession());
        final _RecordingTransport sharedTransport = _RecordingTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            return _quotaStatusResponse(
              dailyUsed: 2,
              dailyRemaining: 13,
              monthlyUsed: 100,
              monthlyRemaining: 0,
              generationEnabled: false,
              failClosedReason: 'Shared beta capacity reached.',
            );
          },
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: IntakeScreen(
              controller: sharedController,
              generateService: GenerateService(
                apiBaseUrl: 'https://api.peelstudio.example',
                transport: sharedTransport,
              ),
              onBackToProjects: () {},
              onOpenEditor: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        final FilledButton sharedGenBtn = tester.widget<FilledButton>(
          find.byKey(const Key('intake-generate-gated-button')),
        );
        final OutlinedButton sharedRegenBtn = tester.widget<OutlinedButton>(
          find.byKey(const Key('intake-regenerate-button')),
        );
        expect(sharedGenBtn.onPressed, isNull);
        expect(sharedRegenBtn.onPressed, isNull);
        expect(sharedTransport.postBodies, isEmpty);
      },
    );
  });
}
