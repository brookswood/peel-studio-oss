import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/main.dart';
import 'package:peel_studio/models/layer_model.dart';
import 'package:peel_studio/models/project_model.dart';
import 'package:peel_studio/screens/intake_screen.dart';
import 'package:peel_studio/screens/projects_home_screen.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/state/studio_controller.dart';
import 'package:peel_studio/theme/peel_theme.dart';

/// Valid 1x1 transparent PNG encoded as base64.
const String _samplePngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

class _RecordingJobTransport implements AuthHttpTransport {
  _RecordingJobTransport(this.handler);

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
        // Ignore non-JSON body in test recording.
      }
    }
    return handler(method, uri, headers, body);
  }
}

AuthSession _googleSession({
  String userId = 'google:creator-1',
  String email = 'creator-1@example.com',
  String token = 'google-token-1',
}) {
  return AuthSession(
    userId: userId,
    tenantId: 'tenant:$userId',
    role: 'beta_creator',
    isAdmin: false,
    authProvider: 'google',
    displayName: 'Studio Creator',
    email: email,
    accessToken: token,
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
    accessToken: 'review-token-1',
    expiresAt: '2026-12-25T00:00:00Z',
  );
}

AuthHttpResponse _quotaStatusResponse({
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

Map<String, Object?> _jobSummaryMap({
  required String jobId,
  required String status,
  String idempotencyKey = 'peel-test-key-01',
  String mode = 'svg_layering',
  String aspectRatio = '1:1',
  String promptPreview = 'Minimal coffee cup promo',
  bool hasUpload = false,
  int? layerCount,
  String? errorCode,
  String? errorMessage,
  Map<String, Object?>? quota,
}) {
  return <String, Object?>{
    'job_id': jobId,
    'idempotency_key': idempotencyKey,
    'status': status,
    'mode': mode,
    'aspect_ratio': aspectRatio,
    'prompt_preview': promptPreview,
    'style_preset': 'studio_clean',
    'has_upload': hasUpload,
    'created_at': '2026-12-24T04:10:00Z',
    'updated_at': '2026-12-24T04:10:05Z',
    'started_at': status == 'queued' ? null : '2026-12-24T04:10:01Z',
    'completed_at':
        (status == 'succeeded' || status == 'failed') ? '2026-12-24T04:10:05Z' : null,
    'expires_at': '2026-12-25T04:10:00Z',
    'duration_ms': status == 'succeeded' ? 4200 : null,
    'layer_count': layerCount,
    'error_code': errorCode,
    'error_message': errorMessage,
    'quota': quota,
  };
}

Map<String, Object?> _sampleGenerateResultMap({
  String headline = 'Background Ready Headline',
  int dailyUsed = 3,
  int dailyRemaining = 12,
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
        'id': 'bg-img-1',
        'name': 'Background Art',
        'type': 'image',
        'x': 0.0,
        'y': 0.0,
        'width': 1080.0,
        'height': 1080.0,
        'z_index': 0,
        'image_png_base64': _samplePngBase64,
      },
      <String, Object?>{
        'id': 'bg-txt-1',
        'name': 'Main Headline',
        'type': 'text',
        'x': 120.0,
        'y': 160.0,
        'width': 840.0,
        'height': 150.0,
        'z_index': 1,
        'text': headline,
        'font_size': 68.0,
        'text_color_hex': '#111827',
        'text_align': 'center',
      },
    ],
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

void main() {
  group('Build 1.0 (5) Background Generation Jobs & Recovery', () {
    test(
      'service timeouts, idempotency key format, and 429/404 error mapping match contract',
      () async {
        expect(GenerateService.jobSubmitTimeout, const Duration(seconds: 30));
        expect(GenerateService.jobListTimeout, const Duration(seconds: 15));
        expect(GenerateService.jobDetailTimeout, const Duration(seconds: 30));

        final String key = GenerateService.generateIdempotencyKey();
        expect(RegExp(r'^[A-Za-z0-9._:-]{8,128}$').hasMatch(key), isTrue);

        final GenerateService rateLimitedService = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _RecordingJobTransport(
            (String method, Uri uri, Map<String, String> headers,
                String? body) async {
              if (method == 'POST') {
                return const AuthHttpResponse(
                  statusCode: 429,
                  body: '{"detail":"Too many active jobs"}',
                );
              }
              return const AuthHttpResponse(
                statusCode: 404,
                body: '{"detail":"Not found"}',
              );
            },
          ),
        );

        final GenerateJobResult rateLimited =
            await rateLimitedService.submitGenerateJob(
          accessToken: 'google-token-1',
          mode: GenerateMode.svgLayering,
          prompt: 'Poster design',
          aspectPreset: AspectPreset.square1x1,
        );
        expect(rateLimited.isSuccess, isFalse);
        expect(rateLimited.statusCode, 429);
        expect(rateLimited.message, contains('background generations'));

        final GenerateJobResult notFound =
            await rateLimitedService.fetchGenerateJob(
          accessToken: 'google-token-1',
          jobId: 'job_other_user',
        );
        expect(notFound.isSuccess, isFalse);
        expect(notFound.statusCode, 404);
      },
    );

    testWidgets(
      'submits POST /api/v1/generate/jobs ONCE with idempotency_key, shows safe app-switch/lock copy, polls GET without re-POST, and opens Editor on succeeded',
      (WidgetTester tester) async {
        int pollCount = 0;
        final _RecordingJobTransport transport = _RecordingJobTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (method == 'GET' && uri.path == '/api/v1/quota/status') {
              return _quotaStatusResponse(
                dailyUsed: pollCount >= 2 ? 3 : 2,
                dailyRemaining: pollCount >= 2 ? 12 : 13,
              );
            }
            if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
              return AuthHttpResponse(
                statusCode: 202,
                body: jsonEncode(
                  _jobSummaryMap(
                    jobId: 'job_bg_1',
                    status: 'queued',
                    promptPreview: 'Warm studio launch poster',
                    quota: <String, Object?>{
                      'daily_used': 3,
                      'daily_limit': 15,
                      'daily_remaining': 12,
                      'reset_at': '2026-12-25T00:00:00Z',
                      'monthly_used': 13,
                      'monthly_limit': 100,
                      'monthly_remaining': 87,
                    },
                  ),
                ),
              );
            }
            if (method == 'GET' &&
                uri.path == '/api/v1/generate/jobs/job_bg_1') {
              pollCount += 1;
              if (pollCount == 1) {
                return AuthHttpResponse(
                  statusCode: 200,
                  body: jsonEncode(<String, Object?>{
                    ..._jobSummaryMap(
                      jobId: 'job_bg_1',
                      status: 'running',
                      promptPreview: 'Warm studio launch poster',
                    ),
                    'result': null,
                  }),
                );
              }
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  ..._jobSummaryMap(
                    jobId: 'job_bg_1',
                    status: 'succeeded',
                    promptPreview: 'Warm studio launch poster',
                    layerCount: 2,
                  ),
                  'result': _sampleGenerateResultMap(
                    headline: 'Launch Day Live',
                    dailyUsed: 3,
                    dailyRemaining: 12,
                  ),
                }),
              );
            }
            return const AuthHttpResponse(statusCode: 404, body: '{}');
          },
        );

        final StudioController controller = StudioController(
          jobPollDelays: const <Duration>[
            Duration(milliseconds: 50),
            Duration(milliseconds: 50),
          ],
        )..setAuthenticatedSession(_googleSession());

        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );

        bool openedEditor = false;
        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: IntakeScreen(
              controller: controller,
              generateService: service,
              onBackToProjects: () {},
              onOpenEditor: () => openedEditor = true,
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('intake-prompt-field')),
          'Warm studio launch poster',
        );
        await tester.pump();

        // Tap Generate once (pump without waiting for poll timer yet).
        final Finder submitBtn = find.byKey(const Key('intake-generate-button'));
        await tester.ensureVisible(submitBtn);
        await tester.tap(submitBtn);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 10));

        // 202 Accepted: safe app-switch / lock messaging + Back to Projects >= 44x44
        expect(
          find.byKey(const Key('intake-background-job-card')),
          findsOneWidget,
        );
        expect(
          find.textContaining('switch apps, lock your screen'),
          findsOneWidget,
        );
        expect(
          find.textContaining('available for 24 hours'),
          findsOneWidget,
        );
        final Finder backBtn =
            find.byKey(const Key('intake-job-back-to-projects-button'));
        expect(backBtn, findsOneWidget);
        final Size backSize = tester.getSize(backBtn);
        expect(backSize.width, greaterThanOrEqualTo(44.0));
        expect(backSize.height, greaterThanOrEqualTo(44.0));

        // Let backoff polling advance through running -> succeeded
        await tester.pump(const Duration(milliseconds: 60));
        await tester.pump(const Duration(milliseconds: 60));
        await tester.pumpAndSettle();

        // POST /api/v1/generate/jobs was called EXACTLY ONCE with valid idempotency_key
        final int postCalls = transport.requests
            .where((String r) => r == 'POST /api/v1/generate/jobs')
            .length;
        expect(postCalls, 1);
        expect(transport.postBodies.length, 1);
        expect(
          RegExp(r'^[A-Za-z0-9._:-]{8,128}$')
              .hasMatch(transport.postBodies.first['idempotency_key'] as String),
          isTrue,
        );

        // Polled GET /api/v1/generate/jobs/job_bg_1 and opened Editor with real layers
        expect(pollCount, greaterThanOrEqualTo(2));
        expect(openedEditor, isTrue);
        expect(controller.activeProject, isNotNull);
        expect(controller.activeProject!.layers.length, 2);
        expect(controller.activeProject!.layers[0].type, LayerType.image);
        expect(controller.activeProject!.layers[1].text, 'Launch Day Live');

        // Quota status was refreshed after job completion
        final int quotaCalls = transport.requests
            .where((String r) => r == 'GET /api/v1/quota/status')
            .length;
        expect(quotaCalls, greaterThanOrEqualTo(2));
      },
    );

    testWidgets(
      'ProjectsHomeScreen rediscovers pending, failed, and ready jobs from server and opens ready job in Editor without duplicating on reopen',
      (WidgetTester tester) async {
        int detailCalls = 0;
        final _RecordingJobTransport transport = _RecordingJobTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (method == 'GET' && uri.path == '/api/v1/quota/status') {
              return _quotaStatusResponse();
            }
            if (method == 'GET' && uri.path == '/api/v1/generate/jobs') {
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  'jobs': <Map<String, Object?>>[
                    _jobSummaryMap(
                      jobId: 'job_running_1',
                      status: 'running',
                      promptPreview: 'Podcast cover in progress',
                    ),
                    _jobSummaryMap(
                      jobId: 'job_ready_1',
                      status: 'succeeded',
                      promptPreview: 'Coffee promo ready to edit',
                      layerCount: 2,
                    ),
                    _jobSummaryMap(
                      jobId: 'job_failed_1',
                      status: 'failed',
                      promptPreview: 'Interrupted flyer',
                      errorCode: 'timeout',
                      errorMessage:
                          'Generation timed out before layers were ready.',
                    ),
                  ],
                }),
              );
            }
            if (method == 'GET' &&
                uri.path == '/api/v1/generate/jobs/job_ready_1') {
              detailCalls += 1;
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  ..._jobSummaryMap(
                    jobId: 'job_ready_1',
                    status: 'succeeded',
                    promptPreview: 'Coffee promo ready to edit',
                    layerCount: 2,
                  ),
                  'result': _sampleGenerateResultMap(
                    headline: 'Rediscovered Design',
                  ),
                }),
              );
            }
            if (method == 'GET' &&
                uri.path == '/api/v1/generate/jobs/job_running_1') {
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  ..._jobSummaryMap(
                    jobId: 'job_running_1',
                    status: 'running',
                    promptPreview: 'Podcast cover in progress',
                  ),
                  'result': null,
                }),
              );
            }
            return const AuthHttpResponse(statusCode: 404, body: '{}');
          },
        );

        final StudioController controller = StudioController(
          jobPollDelays: const <Duration>[Duration(seconds: 30)],
        )..setAuthenticatedSession(_googleSession());
        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );

        int editorOpens = 0;
        int intakeOpens = 0;

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: ProjectsHomeScreen(
              controller: controller,
              generateService: service,
              onOpenEditor: () => editorOpens += 1,
              onOpenIntake: () => intakeOpens += 1,
              onSignOut: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('projects-background-jobs-section')),
          findsOneWidget,
        );
        expect(find.text('Background Generations'), findsOneWidget);
        expect(
          find.textContaining('available for 24 hours'),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('projects-job-card-job_running_1')),
          findsOneWidget,
        );
        expect(
          find.text('Safe to switch apps or lock screen'),
          findsOneWidget,
        );
        expect(
          find.byKey(const Key('projects-job-card-job_ready_1')),
          findsOneWidget,
        );
        expect(find.text('Ready to edit'), findsOneWidget);
        expect(
          find.byKey(const Key('projects-job-card-job_failed_1')),
          findsOneWidget,
        );
        expect(
          find.text('Generation timed out before layers were ready.'),
          findsOneWidget,
        );

        final int initialProjectCount = controller.projects.length;

        // Open ready job in Editor (fetches detail and adds project)
        final Finder openBtn =
            find.byKey(const Key('projects-job-open-job_ready_1'));
        final Size openSize = tester.getSize(openBtn);
        expect(openSize.width, greaterThanOrEqualTo(44.0));
        expect(openSize.height, greaterThanOrEqualTo(44.0));

        await _tapScrollable(tester, openBtn);

        expect(detailCalls, 1);
        expect(editorOpens, 1);
        expect(controller.projects.length, initialProjectCount + 1);
        expect(controller.activeProject!.layers.length, 2);
        expect(controller.activeProject!.layers[1].text, 'Rediscovered Design');

        // Reopening the same completed job reuses existing project (NO duplicate!)
        await _tapScrollable(tester, openBtn);
        expect(editorOpens, 2);
        expect(controller.projects.length, initialProjectCount + 1);

        // Try Again on failed job opens Intake (zero POST calls!)
        await _tapScrollable(
          tester,
          find.byKey(const Key('projects-job-retry-job_failed_1')),
        );
        expect(intakeOpens, 1);
        expect(
          transport.requests
              .where((String r) => r.startsWith('POST '))
              .isEmpty,
          isTrue,
        );

        // Dismiss removes failed job card locally
        await _tapScrollable(
          tester,
          find.byKey(const Key('projects-job-dismiss-job_failed_1')),
        );
        expect(
          find.byKey(const Key('projects-job-card-job_failed_1')),
          findsNothing,
        );

        await tester.pumpWidget(const SizedBox.shrink());
        controller.dispose();
      },
    );

    test(
      'sign-out and identity switch cancel polling and discard stale in-flight job list/detail responses',
      () async {
        final Completer<AuthHttpResponse> slowUserAList =
            Completer<AuthHttpResponse>();
        final Completer<AuthHttpResponse> slowUserADetail =
            Completer<AuthHttpResponse>();

        final _RecordingJobTransport transport = _RecordingJobTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (headers['Authorization'] == 'Bearer token-a') {
              if (uri.path == '/api/v1/generate/jobs') {
                return slowUserAList.future;
              }
              if (uri.path == '/api/v1/generate/jobs/job_user_a') {
                return slowUserADetail.future;
              }
            }
            if (uri.path == '/api/v1/generate/jobs') {
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  'jobs': <Map<String, Object?>>[
                    _jobSummaryMap(
                      jobId: 'job_user_b',
                      status: 'succeeded',
                      promptPreview: 'User B private design',
                    ),
                  ],
                }),
              );
            }
            return _quotaStatusResponse();
          },
        );

        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );
        final StudioController controller = StudioController(
          jobPollDelays: const <Duration>[Duration(milliseconds: 20)],
        );

        // 1. Race against sign-out:
        controller.setAuthenticatedSession(
          _googleSession(
            userId: 'google:user-a',
            email: 'a@example.com',
            token: 'token-a',
          ),
        );
        final Future<void> pendingList = controller.syncBackgroundJobs(service);
        final Future<GenerateJobResult> pendingDetail =
            controller.pollBackgroundJob(service, 'job_user_a');

        controller.signOut();

        slowUserAList.complete(
          AuthHttpResponse(
            statusCode: 200,
            body: jsonEncode(<String, Object?>{
              'jobs': <Map<String, Object?>>[
                _jobSummaryMap(
                  jobId: 'job_user_a',
                  status: 'running',
                  promptPreview: 'User A secret prompt',
                ),
              ],
            }),
          ),
        );
        slowUserADetail.complete(
          AuthHttpResponse(
            statusCode: 200,
            body: jsonEncode(<String, Object?>{
              ..._jobSummaryMap(
                jobId: 'job_user_a',
                status: 'succeeded',
                promptPreview: 'User A secret prompt',
              ),
              'result': _sampleGenerateResultMap(headline: 'User A Secret'),
            }),
          ),
        );
        await Future.wait<Object?>(<Future<Object?>>[pendingList, pendingDetail]);

        expect(controller.backgroundJobs, isEmpty);
        expect(controller.cachedJobResults, isEmpty);

        // 2. Race against identity switch (User A -> User B):
        final Completer<AuthHttpResponse> slowUserA2 =
            Completer<AuthHttpResponse>();
        final GenerateService switchService = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _RecordingJobTransport(
            (String method, Uri uri, Map<String, String> headers,
                String? body) async {
              if (headers['Authorization'] == 'Bearer token-a') {
                return slowUserA2.future;
              }
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  'jobs': <Map<String, Object?>>[
                    _jobSummaryMap(
                      jobId: 'job_user_b',
                      status: 'succeeded',
                      promptPreview: 'User B private design',
                    ),
                  ],
                }),
              );
            },
          ),
        );

        controller.setAuthenticatedSession(
          _googleSession(
            userId: 'google:user-a',
            email: 'a@example.com',
            token: 'token-a',
          ),
        );
        final Future<void> slowA = controller.syncBackgroundJobs(switchService);

        controller.setAuthenticatedSession(
          _googleSession(
            userId: 'google:user-b',
            email: 'b@example.com',
            token: 'token-b',
          ),
        );
        await controller.syncBackgroundJobs(switchService);
        expect(controller.backgroundJobs.length, 1);
        expect(controller.backgroundJobs.first.jobId, 'job_user_b');

        // Stale User A response arrives late — must be discarded!
        slowUserA2.complete(
          AuthHttpResponse(
            statusCode: 200,
            body: jsonEncode(<String, Object?>{
              'jobs': <Map<String, Object?>>[
                _jobSummaryMap(
                  jobId: 'job_user_a_stale',
                  status: 'succeeded',
                  promptPreview: 'Stale User A',
                ),
              ],
            }),
          ),
        );
        await slowA;

        expect(controller.backgroundJobs.length, 1);
        expect(controller.backgroundJobs.first.jobId, 'job_user_b');
        controller.dispose();
      },
    );

    testWidgets(
      'signedOut and reviewer_demo sessions make ZERO calls to /api/v1/generate/jobs*',
      (WidgetTester tester) async {
        final _RecordingJobTransport transport = _RecordingJobTransport(
          (String method, Uri uri, Map<String, String> headers,
                  String? body) async =>
              const AuthHttpResponse(statusCode: 200, body: '{"jobs":[]}'),
        );
        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );

        // 1. Signed-out controller boundary
        final StudioController signedOutController = StudioController();
        await signedOutController.syncBackgroundJobs(service);
        await signedOutController.pollBackgroundJob(service, 'job_1');

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: ProjectsHomeScreen(
              key: const ValueKey<String>('signed-out-projects'),
              controller: signedOutController,
              generateService: service,
              onOpenEditor: () {},
              onOpenIntake: () {},
              onSignOut: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(transport.requests, isEmpty);

        // 2. Reviewer Demo session
        final StudioController reviewerController = StudioController()
          ..setAuthenticatedSession(_reviewerSession());
        await reviewerController.syncBackgroundJobs(service);
        await reviewerController.pollBackgroundJob(service, 'job_1');

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: ProjectsHomeScreen(
              key: const ValueKey<String>('reviewer-projects'),
              controller: reviewerController,
              generateService: service,
              onOpenEditor: () {},
              onOpenIntake: () {},
              onSignOut: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(transport.requests, isEmpty);
      },
    );

    test(
      'temporary network error during polling keeps active job running and recovers cleanly on retry',
      () async {
        int pollAttempt = 0;
        final _RecordingJobTransport transport = _RecordingJobTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (method == 'GET' && uri.path == '/api/v1/quota/status') {
              return _quotaStatusResponse(dailyUsed: 3, dailyRemaining: 12);
            }
            if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
              return AuthHttpResponse(
                statusCode: 202,
                body: jsonEncode(
                  _jobSummaryMap(
                    jobId: 'job_flaky_1',
                    status: 'running',
                    promptPreview: 'Resilient card',
                  ),
                ),
              );
            }
            if (method == 'GET' &&
                uri.path == '/api/v1/generate/jobs/job_flaky_1') {
              pollAttempt += 1;
              if (pollAttempt == 1) {
                throw Exception('Simulated offline socket drop');
              }
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  ..._jobSummaryMap(
                    jobId: 'job_flaky_1',
                    status: 'succeeded',
                    promptPreview: 'Resilient card',
                    layerCount: 2,
                  ),
                  'result': _sampleGenerateResultMap(headline: 'Recovered!'),
                }),
              );
            }
            return const AuthHttpResponse(statusCode: 404, body: '{}');
          },
        );

        final StudioController controller = StudioController(
          jobPollDelays: const <Duration>[Duration(seconds: 60)],
        )..setAuthenticatedSession(_googleSession());
        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );

        final GenerateJobResult submitted =
            await controller.submitBackgroundJob(
          service,
          mode: GenerateMode.svgLayering,
          prompt: 'Resilient card',
          aspectPreset: AspectPreset.square1x1,
        );
        expect(submitted.isSuccess, isTrue);

        // First poll throws network exception -> job MUST remain running (NOT failed!)
        await controller.pollBackgroundJob(service, 'job_flaky_1', manual: true);
        expect(
          controller.jobById('job_flaky_1')?.status,
          GenerateJobStatus.running,
        );
        expect(
          controller.jobsError,
          contains('Connection paused'),
        );

        // Retry poll succeeds -> clears error, caches result, refreshes quota
        await controller.pollBackgroundJob(service, 'job_flaky_1', manual: true);
        expect(
          controller.jobById('job_flaky_1')?.status,
          GenerateJobStatus.succeeded,
        );
        expect(controller.jobsError, isNull);
        expect(controller.cachedJobResults['job_flaky_1'], isNotNull);

        controller.dispose();
      },
    );

    testWidgets(
      'AppLifecycleState.resumed triggers syncBackgroundJobs and quota refresh for Google sessions',
      (WidgetTester tester) async {
        int listCalls = 0;
        int quotaCalls = 0;

        final AuthService authService = AuthService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _RecordingJobTransport(
            (String method, Uri uri, Map<String, String> headers,
                    String? body) async =>
                AuthHttpResponse(
              statusCode: 200,
              body: jsonEncode(<String, Object?>{
                'access_token': 'google-resume-token',
                'token_type': 'bearer',
                'expires_at': '2026-12-25T00:00:00Z',
                'session': <String, Object?>{
                  'user_id': 'google:resume-1',
                  'tenant_id': 'tenant:resume-1',
                  'role': 'beta_creator',
                  'is_admin': false,
                  'auth_provider': 'google',
                  'display_name': 'Resume Creator',
                  'email': 'resume@example.com',
                  'expires_at': '2026-12-25T00:00:00Z',
                },
              }),
            ),
          ),
        );

        final GenerateService generateService = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _RecordingJobTransport(
            (String method, Uri uri, Map<String, String> headers,
                String? body) async {
              if (uri.path == '/api/v1/quota/status') {
                quotaCalls += 1;
                return _quotaStatusResponse();
              }
              if (uri.path == '/api/v1/generate/jobs') {
                listCalls += 1;
                return AuthHttpResponse(
                  statusCode: 200,
                  body: jsonEncode(<String, Object?>{
                    'jobs': <Map<String, Object?>>[
                      if (listCalls >= 2)
                        _jobSummaryMap(
                          jobId: 'job_resumed_1',
                          status: 'succeeded',
                          promptPreview: 'Finished while locked',
                          layerCount: 2,
                        ),
                    ],
                  }),
                );
              }
              return const AuthHttpResponse(statusCode: 404, body: '{}');
            },
          ),
        );

        final StudioController controller = StudioController();

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: authService,
            generateService: generateService,
            googleIdTokenProvider: () async => 'verified-google-token',
          ),
        );

        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'resume@example.com',
        );
        await tester.pump();
        await _tapScrollable(
          tester,
          find.byKey(const Key('signin-continue-button')),
        );

        final int listCallsAfterSignIn = listCalls;
        final int quotaCallsAfterSignIn = quotaCalls;
        expect(listCallsAfterSignIn, greaterThanOrEqualTo(1));

        // Simulate app switch / screen unlock -> AppLifecycleState.resumed
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.paused,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();

        expect(listCalls, greaterThan(listCallsAfterSignIn));
        expect(quotaCalls, greaterThan(quotaCallsAfterSignIn));
        expect(
          find.byKey(const Key('projects-job-card-job_resumed_1')),
          findsOneWidget,
        );
      },
    );
  });
}
