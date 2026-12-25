import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/main.dart';
import 'package:peel_studio/screens/editor_screen.dart';
import 'package:peel_studio/screens/export_drawer.dart';
import 'package:peel_studio/screens/intake_screen.dart';
import 'package:peel_studio/screens/projects_home_screen.dart';
import 'package:peel_studio/screens/sign_in_screen.dart';
import 'package:peel_studio/services/apple_auth_adapter.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/services/persisted_session_store.dart';
import 'package:peel_studio/services/session_manager.dart';
import 'package:peel_studio/services/session_storage.dart';
import 'package:peel_studio/state/studio_controller.dart';
import 'package:peel_studio/state/theme_controller.dart';
import 'package:peel_studio/theme/peel_theme.dart';
import 'package:peel_studio/widgets/quota_badge.dart';

class _RecordedRequest {
  const _RecordedRequest({
    required this.method,
    required this.uri,
    required this.headers,
    this.body,
  });

  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final String? body;
}

class _B13FakeTransport implements AuthHttpTransport {
  _B13FakeTransport(this._handler);

  final Future<AuthHttpResponse> Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) _handler;

  final List<_RecordedRequest> requests = <_RecordedRequest>[];

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) {
    requests.add(
      _RecordedRequest(
        method: method,
        uri: uri,
        headers: Map<String, String>.unmodifiable(headers),
        body: body,
      ),
    );
    return _handler(method, uri, headers, body);
  }
}

class _B13FakeSilentGoogleAdapter implements GoogleSilentAuthAdapter {
  int signOutCalls = 0;

  @override
  Future<GoogleSilentAuthResult> requestSilentIdToken({
    required bool forceRefresh,
  }) async {
    return const GoogleSilentAuthResult.noAccount();
  }

  @override
  Future<void> signOutBestEffort() async {
    signOutCalls += 1;
  }
}

class _B13FakeAppleAdapter implements AppleSignInAdapter {
  _B13FakeAppleAdapter({
    this.credentialResult = const AppleSignInCredentialResult.success(
      identityToken: 'synthetic-apple-jwt-b13',
      userIdentifier: 'apple-user-id-001',
      displayName: 'Apple Studio Account',
    ),
    this.credentialStatus = AppleCredentialStatus.authorized,
  });

  AppleSignInCredentialResult credentialResult;
  AppleCredentialStatus credentialStatus;
  final List<String> requestedNonces = <String>[];
  final List<String> checkedUserIdentifiers = <String>[];

  @override
  Future<AppleSignInCredentialResult> requestCredential({
    required String nonceSha256,
  }) async {
    requestedNonces.add(nonceSha256);
    return credentialResult;
  }

  @override
  Future<AppleCredentialStatus> getCredentialState(
    String userIdentifier,
  ) async {
    checkedUserIdentifiers.add(userIdentifier);
    return credentialStatus;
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

AuthHttpResponse _appleChallengeResponse({
  String challengeId = 'chal-b13-001',
  String nonce = 'raw-nonce-b13-001',
  String nonceSha256 =
      'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  String expiresAt = '2026-12-25T12:10:00Z',
}) {
  return AuthHttpResponse(
    statusCode: 200,
    body: jsonEncode(<String, Object?>{
      'challenge_id': challengeId,
      'nonce': nonce,
      'nonce_sha256': nonceSha256,
      'expires_at': expiresAt,
    }),
  );
}

AuthHttpResponse _appleSessionSuccessResponse({
  String accessToken = 'b13-apple-bearer-token',
  String expiresAt = '2026-12-26T12:00:00Z',
}) {
  return AuthHttpResponse(
    statusCode: 200,
    body: jsonEncode(<String, Object?>{
      'access_token': accessToken,
      'token_type': 'bearer',
      'expires_at': expiresAt,
      'session': <String, Object?>{
        'user_id': 'apple-0123456789abcdef01234567',
        'tenant_id': 'apple-0123456789abcdef01234567',
        'role': 'editor',
        'is_admin': false,
        'auth_provider': 'apple',
        'display_name': 'Apple Studio Account',
        'email': null,
        'expires_at': expiresAt,
      },
    }),
  );
}

AuthHttpResponse _appleSessionInfoResponse({
  String expiresAt = '2026-12-26T12:00:00Z',
}) {
  return AuthHttpResponse(
    statusCode: 200,
    body: jsonEncode(<String, Object?>{
      'user_id': 'apple-0123456789abcdef01234567',
      'tenant_id': 'apple-0123456789abcdef01234567',
      'role': 'editor',
      'is_admin': false,
      'auth_provider': 'apple',
      'display_name': 'Apple Studio Account',
      'email': null,
      'expires_at': expiresAt,
    }),
  );
}

AuthHttpResponse _reviewerSuccessResponse({
  String expiresAt = '2026-12-26T12:00:00Z',
}) {
  return AuthHttpResponse(
    statusCode: 200,
    body: jsonEncode(<String, Object?>{
      'access_token': 'b13-reviewer-bearer-token',
      'token_type': 'bearer',
      'expires_at': expiresAt,
      'session': <String, Object?>{
        'user_id': 'demo-apple-review',
        'tenant_id': 'demo-apple-review',
        'role': 'reviewer_demo',
        'is_admin': false,
        'auth_provider': 'review_password',
        'display_name': 'App Review Demo',
        'email': null,
        'expires_at': expiresAt,
      },
    }),
  );
}

AuthSession _sampleAppleSession({
  String expiresAt = '2026-12-26T12:00:00Z',
  String? appleUserIdentifier = 'apple-user-id-001',
}) {
  return AuthSession(
    userId: 'apple-0123456789abcdef01234567',
    tenantId: 'apple-0123456789abcdef01234567',
    role: 'editor',
    isAdmin: false,
    authProvider: 'apple',
    displayName: 'Apple Studio Account',
    email: null,
    accessToken: 'b13-apple-bearer-token',
    expiresAt: expiresAt,
    appleUserIdentifier: appleUserIdentifier,
  );
}

void _expectNoForbiddenCopy(WidgetTester tester) {
  expect(find.textContaining('Reviewer'), findsNothing);
  expect(find.textContaining('Local Studio'), findsNothing);
  expect(find.textContaining('OFFLINE STUDIO'), findsNothing);
  expect(find.textContaining('offline'), findsNothing);
  expect(find.textContaining('Offline'), findsNothing);
  expect(
    find.textContaining(RegExp(r'\bCanva\b', caseSensitive: false)),
    findsNothing,
  );
  expect(
    find.textContaining(RegExp(r'Nano\s+Banana', caseSensitive: false)),
    findsNothing,
  );
  expect(tester.takeException(), isNull);
}

void main() {
  const String privateApiBaseUrl = 'https://private-api.peelstudio.test';
  const String betaAuthBaseUrl = 'https://beta-auth.peelstudio.test';
  const String googleClientId = 'b13-test-google-client';
  final DateTime fixedNow = DateTime.utc(2026, 12, 25, 12, 0, 0);
  final String validExpiresAt =
      fixedNow.add(const Duration(hours: 24)).toIso8601String();

  group('Build 1.0 (13) Native Sign in with Apple & Standalone Beta Auth', () {
    testWidgets(
      '1. Sign in with Apple button visibility, placement, Light/Dark themes, 320px narrow viewport & Web hiding',
      (WidgetTester tester) async {
        // Light & Dark themes on iOS at 320px narrow width.
        tester.view.physicalSize = const Size(320, 720);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        for (final AppThemePreference pref in <AppThemePreference>[
          AppThemePreference.light,
          AppThemePreference.dark,
        ]) {
          final StudioController controller = StudioController();
          final ThemeController themeController = ThemeController(
            store: InMemoryThemeStore(),
            initialPreference: pref,
          );
          addTearDown(controller.dispose);
          addTearDown(themeController.dispose);

          final AuthService betaAuth = AuthService.betaAuth(
            apiBaseUrl: betaAuthBaseUrl,
            transport: _B13FakeTransport(
              (String m, Uri u, Map<String, String> h, String? b) async =>
                  _appleChallengeResponse(),
            ),
          );

          await tester.pumpWidget(
            PeelStudioApp(
              key: ValueKey<String>('b13-ios-signin-${pref.name}'),
              controller: controller,
              themeController: themeController,
              authService: AuthService(apiBaseUrl: ''),
              betaAuthService: betaAuth,
              appleSignInAdapter: _B13FakeAppleAdapter(),
              generateService: GenerateService(apiBaseUrl: ''),
              isWebOverride: false,
              isIosOverride: true,
              enableAutoRestore: false,
            ),
          );
          await tester.pumpAndSettle();

          final Finder appleButton =
              find.byKey(const Key('signin-apple-button'));
          final Finder usernameField =
              find.byKey(const Key('signin-username-field'));

          expect(find.byType(SignInScreen), findsOneWidget);
          expect(appleButton, findsOneWidget);
          expect(find.text('Sign in with Apple'), findsOneWidget);
          expect(usernameField, findsOneWidget);

          // Apple button must appear prominently BEFORE the username input.
          expect(
            tester.getTopLeft(appleButton).dy,
            lessThan(tester.getTopLeft(usernameField).dy),
          );

          // Accessibility semantics label present.
          expect(
            find.bySemanticsLabel(RegExp('Sign in with Apple')),
            findsWidgets,
          );

          // Zero guest / Local Studio Mode bypass button and zero overflow.
          expect(
            find.byKey(const Key('signin-local-mode-button')),
            findsNothing,
          );
          expect(find.textContaining('Local Studio'), findsNothing);
          expect(find.textContaining('OFFLINE STUDIO'), findsNothing);
          expect(tester.takeException(), isNull);
        }

        // Hidden on Web (isWebOverride: true, isIosOverride: false).
        {
          final StudioController controller = StudioController();
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            PeelStudioApp(
              key: const ValueKey<String>('b13-web-signin'),
              controller: controller,
              authService: AuthService(apiBaseUrl: ''),
              betaAuthService: AuthService.betaAuth(apiBaseUrl: betaAuthBaseUrl),
              appleSignInAdapter: _B13FakeAppleAdapter(),
              generateService: GenerateService(apiBaseUrl: ''),
              isWebOverride: true,
              isIosOverride: false,
              enableAutoRestore: false,
            ),
          );
          await tester.pumpAndSettle();

          expect(find.byType(SignInScreen), findsOneWidget);
          expect(find.byKey(const Key('signin-apple-button')), findsNothing);
          expect(
            find.byKey(const Key('signin-local-mode-button')),
            findsNothing,
          );
          expect(tester.takeException(), isNull);
        }
      },
    );

    testWidgets(
      '2. Full native Apple nonce sign-in -> ProjectsHome -> Editor -> layer edit -> SVG export with ZERO private backend calls',
      (WidgetTester tester) async {
        final _B13FakeTransport privateTransport = _B13FakeTransport(
          (String m, Uri u, Map<String, String> h, String? b) async =>
              const AuthHttpResponse(statusCode: 500, body: '{}'),
        );
        final _B13FakeTransport betaTransport = _B13FakeTransport(
          (String method, Uri uri, Map<String, String> headers, String? body) async {
            if (method == 'POST' &&
                uri.path.endsWith('/api/v1/auth/apple/challenge')) {
              return _appleChallengeResponse(
                challengeId: 'chal-flow-123',
                nonce: 'raw-nonce-flow-456',
                nonceSha256:
                    '1111111111111111111111111111111111111111111111111111111111111111',
              );
            }
            if (method == 'POST' && uri.path.endsWith('/api/v1/auth/apple')) {
              return _appleSessionSuccessResponse(expiresAt: validExpiresAt);
            }
            return const AuthHttpResponse(statusCode: 404, body: '{}');
          },
        );
        final _B13FakeAppleAdapter appleAdapter = _B13FakeAppleAdapter(
          credentialResult: const AppleSignInCredentialResult.success(
            identityToken: 'apple-id-jwt-flow-789',
            userIdentifier: 'apple-uid-flow-001',
            displayName: 'Apple Studio Account',
          ),
        );
        final InMemorySessionKeyValueStore kvStore =
            InMemorySessionKeyValueStore();
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: AuthService(
              apiBaseUrl: privateApiBaseUrl,
              transport: privateTransport,
            ),
            betaAuthService: AuthService.betaAuth(
              apiBaseUrl: betaAuthBaseUrl,
              transport: betaTransport,
            ),
            appleSignInAdapter: appleAdapter,
            generateService: GenerateService(apiBaseUrl: ''),
            googleClientIdOverride: googleClientId,
            sessionKeyValueStore: kvStore,
            googleSilentAuthAdapter: _B13FakeSilentGoogleAdapter(),
            isWebOverride: false,
            isIosOverride: true,
            clockNow: () => fixedNow,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(SignInScreen), findsOneWidget);
        expect(privateTransport.requests, isEmpty);

        await _tapScrollable(
          tester,
          find.byKey(const Key('signin-apple-button')),
        );

        // Verify exact challenge -> native credential -> token exchange sequence.
        expect(betaTransport.requests.length, 2);
        expect(betaTransport.requests[0].method, 'POST');
        expect(
          betaTransport.requests[0].uri.path,
          endsWith('/api/v1/auth/apple/challenge'),
        );
        expect(
          appleAdapter.requestedNonces,
          equals(const <String>[
            '1111111111111111111111111111111111111111111111111111111111111111',
          ]),
        );
        expect(betaTransport.requests[1].method, 'POST');
        expect(
          betaTransport.requests[1].uri.path,
          endsWith('/api/v1/auth/apple'),
        );

        final Map<String, dynamic> exchangeBody =
            jsonDecode(betaTransport.requests[1].body!) as Map<String, dynamic>;
        expect(exchangeBody['challenge_id'], 'chal-flow-123');
        expect(exchangeBody['nonce'], 'raw-nonce-flow-456');
        expect(exchangeBody['identity_token'], 'apple-id-jwt-flow-789');

        // Zero calls to private PEEL_API_BASE_URL.
        expect(privateTransport.requests, isEmpty);

        // Authenticated Apple Beta session lands on ProjectsHomeScreen.
        expect(controller.sessionMode, StudioSessionMode.authenticated);
        expect(controller.isAppleBetaSession, isTrue);
        expect(controller.isGoogleBetaSession, isFalse);
        expect(controller.isReviewerDemoSession, isFalse);
        expect(controller.quotaUiState, QuotaUiState.standardEditor);
        expect(controller.authSession?.appleUserIdentifier, 'apple-uid-flow-001');
        expect(find.byType(ProjectsHomeScreen), findsOneWidget);

        // Open starter project -> EditorScreen -> add/edit layer -> SVG export.
        await _tapScrollable(
          tester,
          find.text('Creator Drop — 1:1 Launch'),
        );
        expect(find.byType(EditorScreen), findsOneWidget);

        final int beforeLayerCount = controller.activeProject!.layers.length;
        controller.addTextLayer(text: 'Apple Beta Headline');
        await tester.pumpAndSettle();
        expect(controller.activeProject!.layers.length, beforeLayerCount + 1);

        final String addedLayerId = controller.activeProject!.layers.last.id;
        controller.selectLayer(addedLayerId);
        controller.setLayerOpacity(addedLayerId, 0.8);
        expect(controller.selectedLayer?.opacity, closeTo(0.8, 0.001));
        expect(controller.canUndo, isTrue);

        final String svg = controller.exportActiveProjectSvg();
        expect(svg, contains('<svg'));
        expect(svg, contains('Apple Beta Headline'));

        await tester.tap(find.byKey(const Key('editor-export-button')));
        await tester.pumpAndSettle();
        await _tapScrollable(
          tester,
          find.byKey(const Key('export-svg-preview-button')),
        );
        expect(find.byKey(const Key('export-feedback-banner')), findsOneWidget);

        // Still ZERO requests to private backend.
        expect(privateTransport.requests, isEmpty);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '3. Failure & cancellation handling fails closed (canceled, challenge 503, exchange 401, unconfigured betaAuthService)',
      (WidgetTester tester) async {
        // Case A: User cancels native Apple sheet.
        {
          final _B13FakeTransport betaTransport = _B13FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async =>
                _appleChallengeResponse(),
          );
          final StudioController controller = StudioController();
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            PeelStudioApp(
              key: const ValueKey<String>('apple-canceled'),
              controller: controller,
              authService: AuthService(apiBaseUrl: ''),
              betaAuthService: AuthService.betaAuth(
                apiBaseUrl: betaAuthBaseUrl,
                transport: betaTransport,
              ),
              appleSignInAdapter: _B13FakeAppleAdapter(
                credentialResult: const AppleSignInCredentialResult.canceled(),
              ),
              generateService: GenerateService(apiBaseUrl: ''),
              isWebOverride: false,
              isIosOverride: true,
              enableAutoRestore: false,
            ),
          );
          await tester.pumpAndSettle();

          await _tapScrollable(
            tester,
            find.byKey(const Key('signin-apple-button')),
          );

          expect(controller.sessionMode, StudioSessionMode.signedOut);
          expect(controller.authSession, isNull);
          expect(find.byType(SignInScreen), findsOneWidget);
          expect(find.byType(ProjectsHomeScreen), findsNothing);
          expect(betaTransport.requests.length, 1);
        }

        // Case B: Challenge returns HTTP 503.
        {
          final _B13FakeTransport betaTransport = _B13FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async =>
                const AuthHttpResponse(
              statusCode: 503,
              body: '{"detail":"auth_unavailable"}',
            ),
          );
          final StudioController controller = StudioController();
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            PeelStudioApp(
              key: const ValueKey<String>('apple-challenge-503'),
              controller: controller,
              authService: AuthService(apiBaseUrl: ''),
              betaAuthService: AuthService.betaAuth(
                apiBaseUrl: betaAuthBaseUrl,
                transport: betaTransport,
              ),
              appleSignInAdapter: _B13FakeAppleAdapter(),
              generateService: GenerateService(apiBaseUrl: ''),
              isWebOverride: false,
              isIosOverride: true,
              enableAutoRestore: false,
            ),
          );
          await tester.pumpAndSettle();

          await _tapScrollable(
            tester,
            find.byKey(const Key('signin-apple-button')),
          );

          expect(controller.sessionMode, StudioSessionMode.signedOut);
          expect(controller.authSession, isNull);
          expect(find.byType(SignInScreen), findsOneWidget);
          expect(find.byKey(const Key('signin-status-banner')), findsOneWidget);
          expect(find.byType(ProjectsHomeScreen), findsNothing);
          expect(
            find.byKey(const Key('signin-local-mode-button')),
            findsNothing,
          );
        }

        // Case C: Token exchange returns HTTP 401.
        {
          final _B13FakeTransport betaTransport = _B13FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async {
              if (u.path.endsWith('/api/v1/auth/apple/challenge')) {
                return _appleChallengeResponse();
              }
              return const AuthHttpResponse(
                statusCode: 401,
                body: '{"detail":"invalid_identity_token"}',
              );
            },
          );
          final StudioController controller = StudioController();
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            PeelStudioApp(
              key: const ValueKey<String>('apple-exchange-401'),
              controller: controller,
              authService: AuthService(apiBaseUrl: ''),
              betaAuthService: AuthService.betaAuth(
                apiBaseUrl: betaAuthBaseUrl,
                transport: betaTransport,
              ),
              appleSignInAdapter: _B13FakeAppleAdapter(),
              generateService: GenerateService(apiBaseUrl: ''),
              isWebOverride: false,
              isIosOverride: true,
              enableAutoRestore: false,
            ),
          );
          await tester.pumpAndSettle();

          await _tapScrollable(
            tester,
            find.byKey(const Key('signin-apple-button')),
          );

          expect(controller.sessionMode, StudioSessionMode.signedOut);
          expect(controller.authSession, isNull);
          expect(find.byType(SignInScreen), findsOneWidget);
          expect(find.byKey(const Key('signin-status-banner')), findsOneWidget);
          expect(find.byType(ProjectsHomeScreen), findsNothing);
        }

        // Case D: Unconfigured betaAuthService.
        {
          final StudioController controller = StudioController();
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            PeelStudioApp(
              key: const ValueKey<String>('apple-unconfigured'),
              controller: controller,
              authService: AuthService(apiBaseUrl: ''),
              betaAuthService: AuthService.betaAuth(apiBaseUrl: ''),
              appleSignInAdapter: _B13FakeAppleAdapter(),
              generateService: GenerateService(apiBaseUrl: ''),
              isWebOverride: false,
              isIosOverride: true,
              enableAutoRestore: false,
            ),
          );
          await tester.pumpAndSettle();

          await _tapScrollable(
            tester,
            find.byKey(const Key('signin-apple-button')),
          );

          expect(controller.sessionMode, StudioSessionMode.signedOut);
          expect(controller.authSession, isNull);
          expect(find.byType(SignInScreen), findsOneWidget);
          expect(find.byKey(const Key('signin-status-banner')), findsOneWidget);
          expect(find.byType(ProjectsHomeScreen), findsNothing);
        }
      },
    );

    test(
      '4a. PersistedSessionStore.forApple uses isolated namespace, persists Apple session without email, and blocks reviewer_demo & Google cross-persistence',
      () async {
        final InMemorySessionKeyValueStore kvStore =
            InMemorySessionKeyValueStore();
        final PersistedSessionStore googleStore = PersistedSessionStore(
          store: kvStore,
          apiBaseUrl: privateApiBaseUrl,
          googleClientId: googleClientId,
          now: () => fixedNow,
        );
        final PersistedSessionStore appleStore = PersistedSessionStore.forApple(
          store: kvStore,
          betaAuthBaseUrl: betaAuthBaseUrl,
          now: () => fixedNow,
        );

        expect(
          appleStore.sessionKey,
          startsWith('peel_studio.apple_session.v1.'),
        );
        expect(
          appleStore.logoutFlagKey,
          startsWith('peel_studio.apple_logout_flag.v1.'),
        );
        expect(googleStore.sessionKey, startsWith('peel_studio.session.v1.'));
        expect(appleStore.sessionKey, isNot(equals(googleStore.sessionKey)));
        expect(
          appleStore.logoutFlagKey,
          isNot(equals(googleStore.logoutFlagKey)),
        );

        // Reviewer session must NEVER be persisted in appleStore.
        await appleStore.saveVerifiedSession(
          AuthSession(
            userId: 'demo-apple-review',
            tenantId: 'demo-apple-review',
            role: 'reviewer_demo',
            isAdmin: false,
            authProvider: 'review_password',
            displayName: 'App Review Demo',
            accessToken: 'reviewer-token',
            expiresAt: validExpiresAt,
          ),
        );
        expect(
          (await appleStore.readSession()).status,
          SessionStoreReadStatus.empty,
        );

        // Google session must NEVER be persisted in appleStore.
        final AuthSession googleSession = AuthSession(
          userId: 'google:creator-1',
          tenantId: 'tenant:creator-1',
          role: 'beta_creator',
          isAdmin: false,
          authProvider: 'google',
          displayName: 'Google Creator',
          email: 'creator@peelstudio.test',
          accessToken: 'google-token',
          expiresAt: validExpiresAt,
        );
        await appleStore.saveVerifiedSession(googleSession);
        expect(
          (await appleStore.readSession()).status,
          SessionStoreReadStatus.empty,
        );

        // Apple session must NEVER be persisted in Google store.
        final AuthSession appleSession = _sampleAppleSession(
          expiresAt: validExpiresAt,
          appleUserIdentifier: 'apple-uid-isolated-42',
        );
        await googleStore.saveVerifiedSession(appleSession);
        expect(
          (await googleStore.readSession()).status,
          SessionStoreReadStatus.empty,
        );

        // Apple session (email == null) persists cleanly in appleStore with appleUserIdentifier.
        await appleStore.saveVerifiedSession(appleSession);
        final SessionStoreReadResult readApple = await appleStore.readSession();
        expect(readApple.status, SessionStoreReadStatus.found);
        expect(readApple.record?.session.authProvider, 'apple');
        expect(readApple.record?.session.role, 'editor');
        expect(readApple.record?.session.email, isNull);
        expect(
          readApple.record?.session.appleUserIdentifier,
          'apple-uid-isolated-42',
        );
      },
    );

    testWidgets(
      '4b. Cold-start Apple restore validates ONLY against betaAuthService (zero private calls) and empty cold-start makes ZERO network calls',
      (WidgetTester tester) async {
        // Case 1: Empty cold-start makes ZERO requests to private or beta auth.
        {
          final _B13FakeTransport privateTransport = _B13FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async =>
                const AuthHttpResponse(statusCode: 500, body: '{}'),
          );
          final _B13FakeTransport betaTransport = _B13FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async =>
                const AuthHttpResponse(statusCode: 500, body: '{}'),
          );
          final StudioController controller = StudioController();
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            PeelStudioApp(
              key: const ValueKey<String>('cold-start-empty'),
              controller: controller,
              authService: AuthService(
                apiBaseUrl: privateApiBaseUrl,
                transport: privateTransport,
              ),
              betaAuthService: AuthService.betaAuth(
                apiBaseUrl: betaAuthBaseUrl,
                transport: betaTransport,
              ),
              appleSignInAdapter: _B13FakeAppleAdapter(),
              generateService: GenerateService(apiBaseUrl: ''),
              googleClientIdOverride: googleClientId,
              sessionKeyValueStore: InMemorySessionKeyValueStore(),
              googleSilentAuthAdapter: _B13FakeSilentGoogleAdapter(),
              isWebOverride: false,
              isIosOverride: true,
              clockNow: () => fixedNow,
            ),
          );
          await tester.pumpAndSettle();

          expect(find.byType(SignInScreen), findsOneWidget);
          expect(controller.sessionMode, StudioSessionMode.signedOut);
          expect(privateTransport.requests, isEmpty);
          expect(betaTransport.requests, isEmpty);
        }

        // Case 2: Stored Apple session restores via betaAuthService ONLY.
        {
          final InMemorySessionKeyValueStore kvStore =
              InMemorySessionKeyValueStore();
          final PersistedSessionStore appleStore =
              PersistedSessionStore.forApple(
            store: kvStore,
            betaAuthBaseUrl: betaAuthBaseUrl,
            now: () => fixedNow,
          );
          await appleStore.saveVerifiedSession(
            _sampleAppleSession(expiresAt: validExpiresAt),
          );

          final _B13FakeTransport privateTransport = _B13FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async =>
                const AuthHttpResponse(statusCode: 500, body: '{}'),
          );
          final _B13FakeTransport betaTransport = _B13FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async =>
                _appleSessionInfoResponse(expiresAt: validExpiresAt),
          );
          final _B13FakeAppleAdapter appleAdapter = _B13FakeAppleAdapter(
            credentialStatus: AppleCredentialStatus.authorized,
          );
          final StudioController controller = StudioController();
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            PeelStudioApp(
              key: const ValueKey<String>('cold-start-apple-restore'),
              controller: controller,
              authService: AuthService(
                apiBaseUrl: privateApiBaseUrl,
                transport: privateTransport,
              ),
              betaAuthService: AuthService.betaAuth(
                apiBaseUrl: betaAuthBaseUrl,
                transport: betaTransport,
              ),
              appleSignInAdapter: appleAdapter,
              generateService: GenerateService(apiBaseUrl: ''),
              googleClientIdOverride: googleClientId,
              sessionKeyValueStore: kvStore,
              googleSilentAuthAdapter: _B13FakeSilentGoogleAdapter(),
              isWebOverride: false,
              isIosOverride: true,
              clockNow: () => fixedNow,
            ),
          );
          await tester.pumpAndSettle();

          expect(find.byType(ProjectsHomeScreen), findsOneWidget);
          expect(controller.sessionMode, StudioSessionMode.authenticated);
          expect(controller.isAppleBetaSession, isTrue);
          expect(privateTransport.requests, isEmpty);
          expect(betaTransport.requests.length, 1);
          expect(
            betaTransport.requests.single.uri.path,
            endsWith('/api/v1/auth/session'),
          );
          expect(
            betaTransport.requests.single.headers['Authorization'],
            'Bearer b13-apple-bearer-token',
          );
          expect(
            appleAdapter.checkedUserIdentifiers,
            contains('apple-user-id-001'),
          );
        }
      },
    );

    testWidgets(
      '4c. Transient offline error during Apple restore preserves stored session and Retry recovers cleanly',
      (WidgetTester tester) async {
        final InMemorySessionKeyValueStore kvStore =
            InMemorySessionKeyValueStore();
        final PersistedSessionStore appleStore = PersistedSessionStore.forApple(
          store: kvStore,
          betaAuthBaseUrl: betaAuthBaseUrl,
          now: () => fixedNow,
        );
        await appleStore.saveVerifiedSession(
          _sampleAppleSession(expiresAt: validExpiresAt),
        );

        bool simulateOffline = true;
        final _B13FakeTransport privateTransport = _B13FakeTransport(
          (String m, Uri u, Map<String, String> h, String? b) async =>
              const AuthHttpResponse(statusCode: 500, body: '{}'),
        );
        final _B13FakeTransport betaTransport = _B13FakeTransport(
          (String m, Uri u, Map<String, String> h, String? b) async {
            if (simulateOffline) {
              throw Exception('Simulated offline during Apple restore');
            }
            return _appleSessionInfoResponse(expiresAt: validExpiresAt);
          },
        );
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: AuthService(
              apiBaseUrl: privateApiBaseUrl,
              transport: privateTransport,
            ),
            betaAuthService: AuthService.betaAuth(
              apiBaseUrl: betaAuthBaseUrl,
              transport: betaTransport,
            ),
            appleSignInAdapter: _B13FakeAppleAdapter(),
            generateService: GenerateService(apiBaseUrl: ''),
            googleClientIdOverride: googleClientId,
            sessionKeyValueStore: kvStore,
            googleSilentAuthAdapter: _B13FakeSilentGoogleAdapter(),
            isWebOverride: false,
            isIosOverride: true,
            clockNow: () => fixedNow,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('session-offline-recovery-view')),
          findsOneWidget,
        );
        expect(find.byType(SignInScreen), findsNothing);
        expect(find.byType(ProjectsHomeScreen), findsNothing);
        expect(privateTransport.requests, isEmpty);

        // Stored Apple session must be retained.
        expect(
          (await appleStore.readSession()).status,
          SessionStoreReadStatus.found,
        );

        // Restore network & tap Retry -> recovers cleanly to ProjectsHomeScreen.
        simulateOffline = false;
        await tester.tap(find.byKey(const Key('session-retry-button')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('session-offline-recovery-view')),
          findsNothing,
        );
        expect(find.byType(ProjectsHomeScreen), findsOneWidget);
        expect(controller.sessionMode, StudioSessionMode.authenticated);
        expect(controller.isAppleBetaSession, isTrue);
        expect(privateTransport.requests, isEmpty);
      },
    );

    testWidgets(
      '4d. Revoked native Apple credential and HTTP 401 both clear appleStore and return to SignInScreen',
      (WidgetTester tester) async {
        // Case 1: Native AppleCredentialStatus.revoked.
        {
          final InMemorySessionKeyValueStore kvStore =
              InMemorySessionKeyValueStore();
          final PersistedSessionStore appleStore =
              PersistedSessionStore.forApple(
            store: kvStore,
            betaAuthBaseUrl: betaAuthBaseUrl,
            now: () => fixedNow,
          );
          await appleStore.saveVerifiedSession(
            _sampleAppleSession(expiresAt: validExpiresAt),
          );

          final _B13FakeTransport betaTransport = _B13FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async =>
                _appleSessionInfoResponse(expiresAt: validExpiresAt),
          );
          final StudioController controller = StudioController();
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            PeelStudioApp(
              key: const ValueKey<String>('apple-revoked-native'),
              controller: controller,
              authService: AuthService(apiBaseUrl: ''),
              betaAuthService: AuthService.betaAuth(
                apiBaseUrl: betaAuthBaseUrl,
                transport: betaTransport,
              ),
              appleSignInAdapter: _B13FakeAppleAdapter(
                credentialStatus: AppleCredentialStatus.revoked,
              ),
              generateService: GenerateService(apiBaseUrl: ''),
              sessionKeyValueStore: kvStore,
              googleSilentAuthAdapter: _B13FakeSilentGoogleAdapter(),
              isWebOverride: false,
              isIosOverride: true,
              clockNow: () => fixedNow,
            ),
          );
          await tester.pumpAndSettle();

          expect(find.byType(SignInScreen), findsOneWidget);
          expect(controller.sessionMode, StudioSessionMode.signedOut);
          expect(
            (await appleStore.readSession()).status,
            SessionStoreReadStatus.empty,
          );
        }

        // Case 2: HTTP 401 from betaAuthService /api/v1/auth/session.
        {
          final InMemorySessionKeyValueStore kvStore =
              InMemorySessionKeyValueStore();
          final PersistedSessionStore appleStore =
              PersistedSessionStore.forApple(
            store: kvStore,
            betaAuthBaseUrl: betaAuthBaseUrl,
            now: () => fixedNow,
          );
          await appleStore.saveVerifiedSession(
            _sampleAppleSession(expiresAt: validExpiresAt),
          );

          final _B13FakeTransport betaTransport = _B13FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async =>
                const AuthHttpResponse(
              statusCode: 401,
              body: '{"detail":"session_revoked"}',
            ),
          );
          final StudioController controller = StudioController();
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            PeelStudioApp(
              key: const ValueKey<String>('apple-revoked-401'),
              controller: controller,
              authService: AuthService(apiBaseUrl: ''),
              betaAuthService: AuthService.betaAuth(
                apiBaseUrl: betaAuthBaseUrl,
                transport: betaTransport,
              ),
              appleSignInAdapter: _B13FakeAppleAdapter(
                credentialStatus: AppleCredentialStatus.authorized,
              ),
              generateService: GenerateService(apiBaseUrl: ''),
              sessionKeyValueStore: kvStore,
              googleSilentAuthAdapter: _B13FakeSilentGoogleAdapter(),
              isWebOverride: false,
              isIosOverride: true,
              clockNow: () => fixedNow,
            ),
          );
          await tester.pumpAndSettle();

          expect(find.byType(SignInScreen), findsOneWidget);
          expect(controller.sessionMode, StudioSessionMode.signedOut);
          expect(
            (await appleStore.readSession()).status,
            SessionStoreReadStatus.empty,
          );
        }
      },
    );

    test(
      '4e. Apple logout calls ONLY betaAuthService /api/v1/auth/logout, clears appleStore, sets Apple logout flag, and preserves Google store',
      () async {
        final InMemorySessionKeyValueStore kvStore =
            InMemorySessionKeyValueStore();
        final PersistedSessionStore googleStore = PersistedSessionStore(
          store: kvStore,
          apiBaseUrl: privateApiBaseUrl,
          googleClientId: googleClientId,
          now: () => fixedNow,
        );
        final PersistedSessionStore appleStore = PersistedSessionStore.forApple(
          store: kvStore,
          betaAuthBaseUrl: betaAuthBaseUrl,
          now: () => fixedNow,
        );

        await googleStore.saveVerifiedSession(
          AuthSession(
            userId: 'google:preserved-user',
            tenantId: 'tenant:preserved-user',
            role: 'beta_creator',
            isAdmin: false,
            authProvider: 'google',
            displayName: 'Preserved Google User',
            email: 'preserved@peelstudio.test',
            accessToken: 'preserved-google-token',
            expiresAt: validExpiresAt,
          ),
        );
        await appleStore.saveVerifiedSession(
          _sampleAppleSession(expiresAt: validExpiresAt),
        );

        final _B13FakeTransport privateTransport = _B13FakeTransport(
          (String m, Uri u, Map<String, String> h, String? b) async =>
              const AuthHttpResponse(statusCode: 200, body: '{"status":"ok"}'),
        );
        final _B13FakeTransport betaTransport = _B13FakeTransport(
          (String m, Uri u, Map<String, String> h, String? b) async {
            if (m == 'GET' && u.path.endsWith('/api/v1/auth/session')) {
              return _appleSessionInfoResponse(expiresAt: validExpiresAt);
            }
            if (m == 'POST' && u.path.endsWith('/api/v1/auth/logout')) {
              return const AuthHttpResponse(
                statusCode: 200,
                body: '{"status":"logged_out"}',
              );
            }
            return const AuthHttpResponse(statusCode: 404, body: '{}');
          },
        );
        final _B13FakeSilentGoogleAdapter googleAdapter =
            _B13FakeSilentGoogleAdapter();
        final StudioController controller = StudioController();
        final SessionManager manager = SessionManager(
          controller: controller,
          authService: AuthService(
            apiBaseUrl: privateApiBaseUrl,
            transport: privateTransport,
          ),
          betaAuthService: AuthService.betaAuth(
            apiBaseUrl: betaAuthBaseUrl,
            transport: betaTransport,
          ),
          store: googleStore,
          appleStore: appleStore,
          googleAdapter: googleAdapter,
          appleAdapter: _B13FakeAppleAdapter(),
          isWeb: false,
          now: () => fixedNow,
          enablePeriodicTimer: false,
        );
        addTearDown(() {
          manager.dispose();
          controller.dispose();
        });

        await manager.restoreSession();
        expect(controller.isAppleBetaSession, isTrue);

        await manager.signOut();

        expect(controller.sessionMode, StudioSessionMode.signedOut);
        expect(privateTransport.requests, isEmpty);
        expect(googleAdapter.signOutCalls, 0);
        expect(
          betaTransport.requests.any(
            (_RecordedRequest r) =>
                r.method == 'POST' && r.uri.path.endsWith('/api/v1/auth/logout'),
          ),
          isTrue,
        );

        // Apple store cleared & Apple logout flag set.
        expect(await appleStore.readExplicitlySignedOut(), isTrue);
        expect(
          (await appleStore.readSession()).status,
          SessionStoreReadStatus.explicitlySignedOut,
        );

        // Google store remains completely untouched.
        final SessionStoreReadResult googleRead =
            await googleStore.readSession();
        expect(googleRead.status, SessionStoreReadStatus.found);
        expect(googleRead.record?.session.userId, 'google:preserved-user');
        expect(await googleStore.readExplicitlySignedOut(), isFalse);
      },
    );

    testWidgets(
      '5. App Review (peel-review) login routes via betaAuthService without private API, never persists, and keeps live AI gated',
      (WidgetTester tester) async {
        final InMemorySessionKeyValueStore kvStore =
            InMemorySessionKeyValueStore();
        final PersistedSessionStore googleStore = PersistedSessionStore(
          store: kvStore,
          apiBaseUrl: '',
          googleClientId: googleClientId,
          now: () => fixedNow,
        );
        final PersistedSessionStore appleStore = PersistedSessionStore.forApple(
          store: kvStore,
          betaAuthBaseUrl: betaAuthBaseUrl,
          now: () => fixedNow,
        );
        final _B13FakeTransport betaTransport = _B13FakeTransport(
          (String m, Uri u, Map<String, String> h, String? b) async {
            if (m == 'POST' && u.path.endsWith('/api/v1/auth/review-login')) {
              return _reviewerSuccessResponse(expiresAt: validExpiresAt);
            }
            return const AuthHttpResponse(statusCode: 404, body: '{}');
          },
        );
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: AuthService(apiBaseUrl: ''),
            betaAuthService: AuthService.betaAuth(
              apiBaseUrl: betaAuthBaseUrl,
              transport: betaTransport,
            ),
            appleSignInAdapter: _B13FakeAppleAdapter(),
            generateService: GenerateService(apiBaseUrl: ''),
            googleClientIdOverride: googleClientId,
            sessionKeyValueStore: kvStore,
            googleSilentAuthAdapter: _B13FakeSilentGoogleAdapter(),
            isWebOverride: false,
            isIosOverride: true,
            clockNow: () => fixedNow,
          ),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'peel-review',
        );
        await tester.pump();
        await tester.enterText(
          find.byKey(const Key('signin-password-field')),
          'synthetic-review-pass',
        );
        await tester.pump();
        await _tapScrollable(
          tester,
          find.byKey(const Key('signin-continue-button')),
        );

        expect(betaTransport.requests.length, 1);
        expect(
          betaTransport.requests.single.uri.path,
          endsWith('/api/v1/auth/review-login'),
        );
        expect(controller.sessionMode, StudioSessionMode.authenticated);
        expect(controller.isReviewerDemoSession, isTrue);
        expect(controller.quotaUiState, QuotaUiState.reviewer);
        expect(controller.isAiGenerationReady, isFalse);
        expect(find.byType(ProjectsHomeScreen), findsOneWidget);

        // Must NEVER persist to either store.
        expect(
          (await appleStore.readSession()).status,
          SessionStoreReadStatus.empty,
        );
        expect(
          (await googleStore.readSession()).status,
          SessionStoreReadStatus.empty,
        );

        // IntakeScreen keeps live AI gated.
        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: IntakeScreen(
              controller: controller,
              generateService: GenerateService(apiBaseUrl: ''),
              onBackToProjects: () {},
              onOpenEditor: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('intake-generate-gated-banner')),
          findsOneWidget,
        );
        final FilledButton gatedBtn = tester.widget<FilledButton>(
          find.byKey(const Key('intake-generate-gated-button')),
        );
        expect(gatedBtn.onPressed, isNull);
      },
    );

    testWidgets(
      '6. Apple Beta UI copy parity across QuotaBadge, ProjectsHomeScreen, IntakeScreen, EditorScreen, and ExportDrawerSheet',
      (WidgetTester tester) async {
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);
        controller.setAuthenticatedSession(
          _sampleAppleSession(expiresAt: validExpiresAt),
        );
        expect(controller.isAppleBetaSession, isTrue);
        expect(controller.quotaUiState, QuotaUiState.standardEditor);

        // A. QuotaBadge (full + compact + semantics)
        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: const Scaffold(
              body: Column(
                children: <Widget>[
                  QuotaBadge(
                    state: QuotaUiState.standardEditor,
                    compact: false,
                  ),
                  QuotaBadge(
                    state: QuotaUiState.standardEditor,
                    compact: true,
                  ),
                ],
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Peel Studio • Standard Editor'), findsOneWidget);
        expect(find.text('Studio Editor'), findsOneWidget);
        expect(
          find.bySemanticsLabel(RegExp('Standard layered editor ready')),
          findsWidgets,
        );
        _expectNoForbiddenCopy(tester);

        // B. ProjectsHomeScreen
        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: ProjectsHomeScreen(
              controller: controller,
              generateService: GenerateService(apiBaseUrl: ''),
              onOpenEditor: () {},
              onOpenIntake: () {},
              onSignOut: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text('Signed in with Apple • Private workspace'),
          findsOneWidget,
        );
        _expectNoForbiddenCopy(tester);

        // C. IntakeScreen
        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: IntakeScreen(
              controller: controller,
              generateService: GenerateService(apiBaseUrl: ''),
              onBackToProjects: () {},
              onOpenEditor: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('intake-generate-gated-banner')),
          findsOneWidget,
        );
        expect(find.textContaining('Standard Editor'), findsWidgets);
        final FilledButton gatedBtn = tester.widget<FilledButton>(
          find.byKey(const Key('intake-generate-gated-button')),
        );
        expect(gatedBtn.onPressed, isNull);
        _expectNoForbiddenCopy(tester);

        // D. EditorScreen
        controller.openProject(controller.projects.first.id);
        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              generateService: GenerateService(apiBaseUrl: ''),
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('editor-export-button')), findsOneWidget);
        _expectNoForbiddenCopy(tester);

        // E. ExportDrawerSheet
        final GlobalKey repaintKey = GlobalKey();
        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: Scaffold(
              body: ExportDrawerSheet(
                controller: controller,
                canvasRepaintKey: repaintKey,
                onProjectDeleted: () {},
                onReturnToSignIn: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Standard Editor (Apple Beta)'), findsOneWidget);
        _expectNoForbiddenCopy(tester);
      },
    );
  });
}
