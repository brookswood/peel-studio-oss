import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/main.dart';
import 'package:peel_studio/screens/intake_screen.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/state/studio_controller.dart';
import 'package:peel_studio/theme/peel_theme.dart';
import 'package:peel_studio/widgets/quota_badge.dart';

class _MockTransport implements AuthHttpTransport {
  _MockTransport(this.handler);

  final Future<AuthHttpResponse> Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) handler;

  final List<String> recordedRequests = <String>[];

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) {
    recordedRequests.add('$method ${uri.path}');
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
    displayName: 'Creator',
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

AuthHttpResponse _quotaStatusJson({
  int dailyLimit = 15,
  int dailyUsed = 4,
  int dailyRemaining = 11,
  int monthlyCap = 100,
  int monthlyUsed = 28,
  int? monthlyRemaining = 72,
  bool generationEnabled = true,
  String? failClosedReason,
  String resetAt = '2026-12-25T00:00:00Z',
}) {
  final Map<String, Object?> payload = <String, Object?>{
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
    'monthly_budget_cap_usd': 20.0,
    'unit_price_configured': true,
    'generation_enabled': generationEnabled,
    'fail_closed_reason': failClosedReason,
  };
  if (monthlyRemaining != null) {
    payload['monthly_remaining'] = monthlyRemaining;
  }
  return AuthHttpResponse(statusCode: 200, body: jsonEncode(payload));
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
  group('Live Quota Status Sync & Race Safety (Build 1.0 (4))', () {
    testWidgets(
      'fresh Google sign-in never shows false 15 ready before quota response; transitions to true counts on 200',
      (WidgetTester tester) async {
        final Completer<AuthHttpResponse> quotaCompleter =
            Completer<AuthHttpResponse>();

        final AuthService authService = AuthService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _MockTransport(
            (String method, Uri uri, Map<String, String> headers,
                    String? body) async =>
                AuthHttpResponse(
              statusCode: 200,
              body: jsonEncode(<String, Object?>{
                'access_token': 'google-fresh-token',
                'token_type': 'bearer',
                'expires_at': '2026-12-25T00:00:00Z',
                'session': <String, Object?>{
                  'user_id': 'google:fresh-1',
                  'tenant_id': 'tenant:fresh-1',
                  'role': 'beta_creator',
                  'is_admin': false,
                  'auth_provider': 'google',
                  'display_name': 'Fresh Creator',
                  'email': 'fresh@example.com',
                  'expires_at': '2026-12-25T00:00:00Z',
                },
              }),
            ),
          ),
        );

        final _MockTransport quotaTransport = _MockTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            expect(method, 'GET');
            expect(headers['Authorization'], 'Bearer google-fresh-token');
            if (uri.path == '/api/v1/generate/jobs') {
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{'jobs': <Object?>[]}),
              );
            }
            expect(uri.path, '/api/v1/quota/status');
            return quotaCompleter.future;
          },
        );
        final GenerateService generateService = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: quotaTransport,
        );
        final StudioController controller = StudioController();

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: authService,
            generateService: generateService,
            googleIdTokenProvider: () async => 'verified-google-id-token',
          ),
        );

        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'fresh@example.com',
        );
        await tester.pump();
        await _tapScrollable(
          tester,
          find.byKey(const Key('signin-continue-button')),
        );

        // Immediately after sign-in while /api/v1/quota/status is still in flight:
        // Must show "Checking AI quota…" and NEVER "15/15" or "AI Ready".
        expect(controller.quotaUiState, QuotaUiState.loading);
        expect(find.textContaining('Checking AI quota'), findsWidgets);
        expect(find.textContaining('15/15'), findsNothing);
        expect(find.textContaining('AI Ready'), findsNothing);
        expect(find.textContaining('Option B'), findsNothing);

        // Complete the quota status request with true server values.
        quotaCompleter.complete(
          _quotaStatusJson(
            dailyUsed: 4,
            dailyRemaining: 11,
            monthlyUsed: 38,
            monthlyRemaining: 62,
            resetAt: '2026-12-25T00:00:00Z',
          ),
        );
        await tester.pumpAndSettle();

        expect(controller.quotaUiState, QuotaUiState.ready);
        expect(controller.dailyAiRemaining, 11);
        expect(controller.monthlyAiRemaining, 62);
        expect(find.textContaining('11/15'), findsWidgets);
        expect(find.textContaining('62 shared'), findsWidgets);
      },
    );

    testWidgets(
      'quota outage blocks submit and shows accessible Retry that recovers on retry',
      (WidgetTester tester) async {
        int attempt = 0;
        final _MockTransport transport = _MockTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            attempt += 1;
            if (attempt == 1) {
              return const AuthHttpResponse(
                statusCode: 503,
                body: '{"detail":"Service unavailable"}',
              );
            }
            return _quotaStatusJson(
              dailyUsed: 2,
              dailyRemaining: 13,
              monthlyUsed: 15,
              monthlyRemaining: 85,
            );
          },
        );

        final StudioController controller = StudioController()
          ..setAuthenticatedSession(_googleSession());
        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: IntakeScreen(
              controller: controller,
              generateService: service,
              onBackToProjects: () {},
              onOpenEditor: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Outage state blocks submit and displays Retry button (>= 44x44).
        expect(controller.quotaUiState, QuotaUiState.error);
        expect(
          find.byKey(const Key('intake-quota-error-banner')),
          findsOneWidget,
        );
        expect(find.text('AI status unavailable'), findsWidgets);
        final FilledButton blockedBtn = tester.widget<FilledButton>(
          find.byKey(const Key('intake-generate-gated-button')),
        );
        expect(blockedBtn.onPressed, isNull);

        final Finder retryFinder =
            find.byKey(const Key('intake-quota-retry-button'));
        expect(retryFinder, findsOneWidget);
        final Size retrySize = tester.getSize(retryFinder);
        expect(retrySize.width, greaterThanOrEqualTo(44.0));
        expect(retrySize.height, greaterThanOrEqualTo(44.0));

        // Tapping Retry recovers to verified ready state.
        await tester.tap(retryFinder);
        await tester.pumpAndSettle();

        expect(attempt, 2);
        expect(controller.quotaUiState, QuotaUiState.ready);
        expect(
          find.byKey(const Key('intake-generate-button')),
          findsOneWidget,
        );
        expect(find.textContaining('13/15'), findsWidgets);
        expect(find.textContaining('85'), findsWidgets);
        expect(find.textContaining('Dec 25, 00:00 UTC'), findsWidgets);
      },
    );

    testWidgets(
      'blocks submit and shows clear copy for daily exhausted, monthly exhausted, and disabled states',
      (WidgetTester tester) async {
        final List<({String name, AuthHttpResponse response, String expected})>
            scenarios =
            <({String name, AuthHttpResponse response, String expected})>[
          (
            name: 'daily-exhausted',
            response: _quotaStatusJson(
              dailyUsed: 15,
              dailyRemaining: 0,
              monthlyUsed: 15,
              monthlyRemaining: 85,
              generationEnabled: false,
              failClosedReason:
                  'Daily generation limit reached. Resets at next UTC midnight.',
            ),
            expected: 'Daily AI limit reached',
          ),
          (
            name: 'monthly-exhausted',
            response: _quotaStatusJson(
              dailyUsed: 2,
              dailyRemaining: 13,
              monthlyUsed: 100,
              monthlyRemaining: 0,
              generationEnabled: false,
              failClosedReason:
                  'Monthly beta generation capacity has been reached.',
            ),
            expected: 'Shared beta capacity reached',
          ),
          (
            name: 'disabled-removed-access',
            response: _quotaStatusJson(
              dailyUsed: 0,
              dailyRemaining: 15,
              monthlyUsed: 10,
              monthlyRemaining: 90,
              generationEnabled: false,
              failClosedReason:
                  'Beta access for this account is currently paused.',
            ),
            expected: 'Beta access for this account is currently paused.',
          ),
        ];

        for (final scenario in scenarios) {
          final StudioController controller = StudioController()
            ..setAuthenticatedSession(_googleSession());
          final GenerateService service = GenerateService(
            apiBaseUrl: 'https://api.peelstudio.example',
            transport: _MockTransport(
              (String method, Uri uri, Map<String, String> headers,
                      String? body) async =>
                  scenario.response,
            ),
          );

          await tester.pumpWidget(
            MaterialApp(
              theme: PeelTheme.light(),
              home: IntakeScreen(
                key: ValueKey<String>(scenario.name),
                controller: controller,
                generateService: service,
                onBackToProjects: () {},
                onOpenEditor: () {},
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(
            find.byKey(const Key('intake-quota-disabled-banner')),
            findsOneWidget,
          );
          expect(find.textContaining(scenario.expected), findsWidgets);
          expect(
            find.byKey(const Key('intake-quota-refresh-button')),
            findsOneWidget,
          );
          final FilledButton submitBtn = tester.widget<FilledButton>(
            find.byKey(const Key('intake-generate-gated-button')),
          );
          expect(submitBtn.onPressed, isNull);
        }
      },
    );

    testWidgets(
      'refreshes quota after a failed generate request (502 that debited quota) and updates remaining count',
      (WidgetTester tester) async {
        int statusCalls = 0;
        final _MockTransport transport = _MockTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (method == 'GET' && uri.path == '/api/v1/quota/status') {
              statusCalls += 1;
              if (statusCalls == 1) {
                return _quotaStatusJson(
                  dailyUsed: 3,
                  dailyRemaining: 12,
                  monthlyUsed: 20,
                  monthlyRemaining: 80,
                );
              }
              // Post-502 debited quota truth:
              return _quotaStatusJson(
                dailyUsed: 4,
                dailyRemaining: 11,
                monthlyUsed: 21,
                monthlyRemaining: 79,
              );
            }
            // POST /api/v1/generate returns 502 after debiting quota
            return const AuthHttpResponse(
              statusCode: 502,
              body: '{"detail":"Upstream error"}',
            );
          },
        );

        final StudioController controller = StudioController()
          ..setAuthenticatedSession(_googleSession());
        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: IntakeScreen(
              controller: controller,
              generateService: service,
              onBackToProjects: () {},
              onOpenEditor: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(controller.dailyAiRemaining, 12);
        expect(controller.monthlyAiRemaining, 80);

        await tester.enterText(
          find.byKey(const Key('intake-prompt-field')),
          'Bold poster design',
        );
        await tester.pump();
        await _tapScrollable(
          tester,
          find.byKey(const Key('intake-generate-button')),
        );

        expect(statusCalls, 2);
        expect(controller.dailyAiRemaining, 11);
        expect(controller.monthlyAiRemaining, 79);
        expect(
          find.byKey(const Key('intake-generate-error-banner')),
          findsOneWidget,
        );
      },
    );

    test(
      'async race safety: discards slow quota response arriving after sign-out or identity switch',
      () async {
        final Completer<AuthHttpResponse> slowUserAResponse =
            Completer<AuthHttpResponse>();
        final Completer<AuthHttpResponse> fastUserBResponse =
            Completer<AuthHttpResponse>();

        final _MockTransport transport = _MockTransport(
          (String method, Uri uri, Map<String, String> headers,
              String? body) async {
            if (headers['Authorization'] == 'Bearer token-user-a') {
              return slowUserAResponse.future;
            }
            return fastUserBResponse.future;
          },
        );
        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );
        final StudioController controller = StudioController();

        // 1. Race against sign-out:
        controller.setAuthenticatedSession(
          _googleSession(
            userId: 'google:user-a',
            email: 'a@example.com',
            token: 'token-user-a',
          ),
        );
        final Future<void> pendingSignOutRace =
            controller.syncQuotaStatus(service);
        expect(controller.quotaUiState, QuotaUiState.loading);

        controller.signOut();
        expect(controller.quotaUiState, QuotaUiState.offline);

        slowUserAResponse.complete(
          _quotaStatusJson(dailyRemaining: 14, monthlyRemaining: 90),
        );
        await pendingSignOutRace;

        // Signed-out state must NOT be overwritten by User A's stale response.
        expect(controller.quotaUiState, QuotaUiState.offline);
        expect(controller.quotaSnapshot, isNull);

        // 2. Race against identity switch (User A -> User B):
        final Completer<AuthHttpResponse> slowUserAResponse2 =
            Completer<AuthHttpResponse>();
        final GenerateService service2 = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _MockTransport(
            (String method, Uri uri, Map<String, String> headers,
                String? body) async {
              if (headers['Authorization'] == 'Bearer token-user-a') {
                return slowUserAResponse2.future;
              }
              return fastUserBResponse.future;
            },
          ),
        );

        controller.setAuthenticatedSession(
          _googleSession(
            userId: 'google:user-a',
            email: 'a@example.com',
            token: 'token-user-a',
          ),
        );
        final Future<void> pendingUserA = controller.syncQuotaStatus(service2);

        // Switch to User B before User A's request returns.
        controller.setAuthenticatedSession(
          _googleSession(
            userId: 'google:user-b',
            email: 'b@example.com',
            token: 'token-user-b',
          ),
        );
        final Future<void> pendingUserB = controller.syncQuotaStatus(service2);
        fastUserBResponse.complete(
          _quotaStatusJson(dailyRemaining: 7, monthlyRemaining: 55),
        );
        await pendingUserB;

        expect(controller.dailyAiRemaining, 7);
        expect(controller.monthlyAiRemaining, 55);

        // Now User A's stale response finally arrives — must be ignored!
        slowUserAResponse2.complete(
          _quotaStatusJson(dailyRemaining: 15, monthlyRemaining: 99),
        );
        await pendingUserA;

        expect(controller.dailyAiRemaining, 7);
        expect(controller.monthlyAiRemaining, 55);
      },
    );

    testWidgets(
      'signedOut and reviewer_demo sessions make ZERO calls to /api/v1/quota/status and render updated B12 QuotaBadge copy',
      (WidgetTester tester) async {
        final _MockTransport transport = _MockTransport(
          (String method, Uri uri, Map<String, String> headers,
                  String? body) async =>
              _quotaStatusJson(),
        );
        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );

        // 1. Signed-out / Cloud AI unavailable boundary
        final StudioController signedOutController = StudioController();
        await signedOutController.syncQuotaStatus(service);

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: IntakeScreen(
              key: const ValueKey<String>('signed-out-zero-calls'),
              controller: signedOutController,
              generateService: service,
              onBackToProjects: () {},
              onOpenEditor: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(transport.recordedRequests, isEmpty);
        expect(signedOutController.quotaUiState, QuotaUiState.offline);
        expect(find.textContaining('Local Studio'), findsNothing);

        // 2. Reviewer Demo session
        final StudioController reviewerController = StudioController()
          ..setAuthenticatedSession(_reviewerSession());
        await reviewerController.syncQuotaStatus(service);

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: IntakeScreen(
              key: const ValueKey<String>('reviewer-zero-calls'),
              controller: reviewerController,
              generateService: service,
              onBackToProjects: () {},
              onOpenEditor: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(transport.recordedRequests, isEmpty);
        expect(reviewerController.quotaUiState, QuotaUiState.reviewer);
        expect(find.textContaining('Local Studio'), findsNothing);

        // 3. Verify updated B12 QuotaBadge copy (full + compact) for offline & reviewer
        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: const Scaffold(
              body: Column(
                children: <Widget>[
                  QuotaBadge(state: QuotaUiState.offline, compact: false),
                  QuotaBadge(state: QuotaUiState.offline, compact: true),
                  QuotaBadge(state: QuotaUiState.reviewer, compact: false),
                  QuotaBadge(state: QuotaUiState.reviewer, compact: true),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Cloud AI Unavailable'), findsOneWidget);
        expect(find.text('Cloud AI • Offline'), findsOneWidget);
        expect(find.text('Reviewer Demo • Standard Editor'), findsOneWidget);
        expect(find.text('Reviewer Demo • AI Off'), findsOneWidget);
        expect(find.textContaining('Local Studio'), findsNothing);
      },
    );

    test(
      'backward-compatible monthly_remaining fallback and reset_at helpers work accurately',
      () async {
        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _MockTransport(
            (String method, Uri uri, Map<String, String> headers,
                    String? body) async =>
                _quotaStatusJson(
              monthlyCap: 100,
              monthlyUsed: 34,
              monthlyRemaining: null,
              generationEnabled: true,
            ),
          ),
        );

        final QuotaStatusResult result =
            await service.fetchQuotaStatus(accessToken: 'google-tok');
        expect(result.isSuccess, isTrue);
        expect(result.status!.monthlyRemaining, 66);

        expect(
          GenerateService.formatResetTimeUtc('2026-12-25T00:00:00Z'),
          'Dec 25, 00:00 UTC',
        );
        expect(
          GenerateService.hasResetPassed(
            '2026-12-25T00:00:00Z',
            now: DateTime.utc(2026, 12, 24, 23, 59),
          ),
          isFalse,
        );
        expect(
          GenerateService.hasResetPassed(
            '2026-12-25T00:00:00Z',
            now: DateTime.utc(2026, 12, 25, 0, 1),
          ),
          isTrue,
        );
      },
    );

    testWidgets(
      'narrow iOS viewports (320x568 and 375x812) render IntakeScreen with persistent labelText and legible mode toggle with no overflow',
      (WidgetTester tester) async {
        for (final Size viewport in const <Size>[
          Size(320, 568),
          Size(375, 812),
        ]) {
          tester.view.physicalSize = viewport;
          tester.view.devicePixelRatio = 1.0;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);

          final StudioController controller = StudioController()
            ..setAuthenticatedSession(_googleSession());
          final GenerateService service = GenerateService(
            apiBaseUrl: 'https://api.peelstudio.example',
            transport: _MockTransport(
              (String method, Uri uri, Map<String, String> headers,
                      String? body) async =>
                  _quotaStatusJson(),
            ),
          );

          await tester.pumpWidget(
            MaterialApp(
              theme: PeelTheme.light(),
              home: IntakeScreen(
                key: ValueKey<String>('narrow-${viewport.width}'),
                controller: controller,
                generateService: service,
                onBackToProjects: () {},
                onOpenEditor: () {},
              ),
            ),
          );
          await tester.pumpAndSettle();

          // Verify persistent labelText on intake-prompt-field
          final TextField promptField = tester.widget<TextField>(
            find.byKey(const Key('intake-prompt-field')),
          );
          expect(promptField.decoration?.labelText, 'Describe your design');
          expect(tester.takeException(), isNull);

          // Switch to Upload Image to Peel tab and verify concise toggle labels
          await tester.tap(find.byKey(const Key('intake-tab-upload')));
          await tester.pumpAndSettle();

          expect(
            find.byKey(const Key('intake-peel-mode-toggle')),
            findsOneWidget,
          );
          expect(find.text('SVG Layers'), findsOneWidget);
          expect(find.text('PNG Layers'), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      },
    );
  });
}
