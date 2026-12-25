import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/main.dart';
import 'package:peel_studio/screens/editor_screen.dart';
import 'package:peel_studio/screens/intake_screen.dart';
import 'package:peel_studio/screens/projects_home_screen.dart';
import 'package:peel_studio/screens/sign_in_screen.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/services/persisted_session_store.dart';
import 'package:peel_studio/services/session_manager.dart';
import 'package:peel_studio/services/session_storage.dart';
import 'package:peel_studio/state/studio_controller.dart';
import 'package:peel_studio/theme/peel_theme.dart';
import 'package:peel_studio/services/legal_links.dart';
import 'package:peel_studio/widgets/legal_dialogs.dart';
import 'package:url_launcher/url_launcher.dart';

class _B12FakeTransport implements AuthHttpTransport {
  _B12FakeTransport(this._handler);

  final Future<AuthHttpResponse> Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) _handler;

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) {
    return _handler(method, uri, headers, body);
  }
}

class _B12FakeSilentAuthAdapter implements GoogleSilentAuthAdapter {
  @override
  Future<GoogleSilentAuthResult> requestSilentIdToken({
    required bool forceRefresh,
  }) async {
    return const GoogleSilentAuthResult.noAccount();
  }

  @override
  Future<void> signOutBestEffort() async {}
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

AuthHttpResponse _googleSuccessResponse({
  String email = 'creator@peelstudio.test',
  String expiresAt = '2026-12-25T12:00:00Z',
}) {
  return AuthHttpResponse(
    statusCode: 200,
    body: jsonEncode(<String, Object?>{
      'access_token': 'b12-google-bearer-token',
      'token_type': 'bearer',
      'expires_at': expiresAt,
      'session': <String, Object?>{
        'user_id': 'google:b12-creator',
        'tenant_id': 'tenant:b12-creator',
        'role': 'beta_creator',
        'is_admin': false,
        'auth_provider': 'google',
        'display_name': 'B12 Creator',
        'email': email,
        'expires_at': expiresAt,
      },
    }),
  );
}

AuthHttpResponse _reviewerSuccessResponse({
  String expiresAt = '2026-12-25T12:00:00Z',
}) {
  return AuthHttpResponse(
    statusCode: 200,
    body: jsonEncode(<String, Object?>{
      'access_token': 'b12-reviewer-bearer-token',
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

void main() {
  const String apiBaseUrl = 'https://api.peelstudio.test';
  const String googleClientId = 'b12-test-google-client';
  final DateTime fixedNow = DateTime.utc(2026, 12, 24, 12, 0, 0);
  final String validExpiresAt =
      fixedNow.add(const Duration(hours: 12)).toIso8601String();

  group('Build 1.0 (12) Auth Gate & Removal of Local Studio Mode', () {
    test('StudioSessionMode contains only signedOut and authenticated', () {
      expect(
        StudioSessionMode.values,
        equals(const <StudioSessionMode>[
          StudioSessionMode.signedOut,
          StudioSessionMode.authenticated,
        ]),
      );
    });

    testWidgets(
      '1. SignInScreen renders zero guest/offline studio UI in both native and Web modes',
      (WidgetTester tester) async {
        for (final bool isWeb in <bool>[false, true]) {
          final StudioController controller = StudioController();
          addTearDown(controller.dispose);

          await tester.pumpWidget(
            PeelStudioApp(
              key: ValueKey<String>('b12-signin-web-$isWeb'),
              controller: controller,
              authService: AuthService(apiBaseUrl: ''),
              generateService: GenerateService(apiBaseUrl: ''),
              isWebOverride: isWeb,
            ),
          );
          await tester.pumpAndSettle();

          expect(find.byType(SignInScreen), findsOneWidget);
          expect(
            find.byKey(const Key('signin-local-mode-button')),
            findsNothing,
          );
          expect(find.textContaining('Local Studio'), findsNothing);
          expect(find.textContaining('OFFLINE STUDIO'), findsNothing);
          expect(find.byType(ProjectsHomeScreen), findsNothing);
          expect(find.byType(EditorScreen), findsNothing);
        }
      },
    );

    testWidgets(
      '2. Canceled Google sign-in, 403 non-allowlisted, network failure, and unconfigured API all stay on SignInScreen with honest error copy',
      (WidgetTester tester) async {
        // Case A: Unconfigured API URL
        {
          final StudioController controller = StudioController();
          addTearDown(controller.dispose);
          await tester.pumpWidget(
            PeelStudioApp(
              key: const ValueKey<String>('fail-unconfigured'),
              controller: controller,
              authService: AuthService(apiBaseUrl: ''),
              generateService: GenerateService(apiBaseUrl: ''),
            ),
          );
          await tester.enterText(
            find.byKey(const Key('signin-username-field')),
            'creator@peelstudio.test',
          );
          await tester.pump();
          await _tapScrollable(
            tester,
            find.byKey(const Key('signin-continue-button')),
          );

          expect(controller.sessionMode, StudioSessionMode.signedOut);
          expect(controller.authSession, isNull);
          expect(find.byKey(const Key('signin-status-banner')), findsOneWidget);
          expect(find.textContaining('Local Studio'), findsNothing);
          expect(find.byType(ProjectsHomeScreen), findsNothing);
          expect(find.byType(EditorScreen), findsNothing);
        }

        // Case B: Canceled Google sign-in (idToken == null)
        {
          final StudioController controller = StudioController();
          addTearDown(controller.dispose);
          final AuthService authService = AuthService(
            apiBaseUrl: apiBaseUrl,
            transport: _B12FakeTransport(
              (String m, Uri u, Map<String, String> h, String? b) async =>
                  _googleSuccessResponse(expiresAt: validExpiresAt),
            ),
          );
          await tester.pumpWidget(
            PeelStudioApp(
              key: const ValueKey<String>('fail-canceled'),
              controller: controller,
              authService: authService,
              generateService: GenerateService(apiBaseUrl: ''),
              isWebOverride: false,
              googleIdTokenProvider: () async => null,
            ),
          );
          await tester.enterText(
            find.byKey(const Key('signin-username-field')),
            'creator@peelstudio.test',
          );
          await tester.pump();
          await _tapScrollable(
            tester,
            find.byKey(const Key('signin-continue-button')),
          );

          expect(controller.sessionMode, StudioSessionMode.signedOut);
          expect(controller.authSession, isNull);
          expect(find.byKey(const Key('signin-status-banner')), findsOneWidget);
          expect(find.textContaining('Local Studio'), findsNothing);
          expect(find.byType(ProjectsHomeScreen), findsNothing);
        }

        // Case C: Non-allowlisted 403
        {
          final StudioController controller = StudioController();
          addTearDown(controller.dispose);
          final AuthService authService = AuthService(
            apiBaseUrl: apiBaseUrl,
            transport: _B12FakeTransport(
              (String m, Uri u, Map<String, String> h, String? b) async =>
                  const AuthHttpResponse(
                statusCode: 403,
                body: '{"detail":"not_allowlisted"}',
              ),
            ),
          );
          await tester.pumpWidget(
            PeelStudioApp(
              key: const ValueKey<String>('fail-403'),
              controller: controller,
              authService: authService,
              generateService: GenerateService(apiBaseUrl: ''),
              isWebOverride: false,
              googleIdTokenProvider: () async => 'uninvited-google-id-token',
            ),
          );
          await tester.enterText(
            find.byKey(const Key('signin-username-field')),
            'uninvited@peelstudio.test',
          );
          await tester.pump();
          await _tapScrollable(
            tester,
            find.byKey(const Key('signin-continue-button')),
          );

          expect(controller.sessionMode, StudioSessionMode.signedOut);
          expect(controller.authSession, isNull);
          expect(find.byKey(const Key('signin-status-banner')), findsOneWidget);
          expect(find.textContaining('Local Studio'), findsNothing);
          expect(find.byType(ProjectsHomeScreen), findsNothing);
        }

        // Case D: Network failure
        {
          final StudioController controller = StudioController();
          addTearDown(controller.dispose);
          final AuthService authService = AuthService(
            apiBaseUrl: apiBaseUrl,
            transport: _B12FakeTransport(
              (String m, Uri u, Map<String, String> h, String? b) async {
                throw Exception('Simulated network failure');
              },
            ),
          );
          await tester.pumpWidget(
            PeelStudioApp(
              key: const ValueKey<String>('fail-network'),
              controller: controller,
              authService: authService,
              generateService: GenerateService(apiBaseUrl: ''),
              isWebOverride: false,
              googleIdTokenProvider: () async => 'valid-google-id-token',
            ),
          );
          await tester.enterText(
            find.byKey(const Key('signin-username-field')),
            'creator@peelstudio.test',
          );
          await tester.pump();
          await _tapScrollable(
            tester,
            find.byKey(const Key('signin-continue-button')),
          );

          expect(controller.sessionMode, StudioSessionMode.signedOut);
          expect(controller.authSession, isNull);
          expect(find.byKey(const Key('signin-status-banner')), findsOneWidget);
          expect(find.textContaining('Local Studio'), findsNothing);
          expect(find.byType(ProjectsHomeScreen), findsNothing);
        }
      },
    );

    testWidgets(
      '3. Signed-out user cannot bypass auth via onEnterStudio, and signing out from ProjectsHomeScreen returns to SignInScreen',
      (WidgetTester tester) async {
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);
        final AuthService authService = AuthService(
          apiBaseUrl: apiBaseUrl,
          transport: _B12FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async {
              if (u.path.endsWith('/api/v1/auth/logout')) {
                return const AuthHttpResponse(statusCode: 200, body: '{"ok":true}');
              }
              return _googleSuccessResponse(expiresAt: validExpiresAt);
            },
          ),
        );

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: authService,
            generateService: GenerateService(apiBaseUrl: ''),
            isWebOverride: false,
            googleIdTokenProvider: () async => 'valid-google-id-token',
          ),
        );
        await tester.pumpAndSettle();

        expect(controller.sessionMode, StudioSessionMode.signedOut);
        expect(find.byType(SignInScreen), findsOneWidget);
        expect(find.byType(ProjectsHomeScreen), findsNothing);
        expect(find.byType(IntakeScreen), findsNothing);
        expect(find.byType(EditorScreen), findsNothing);

        // Directly invoking SignInScreen.onEnterStudio while signedOut must be a no-op.
        final SignInScreen signInWidget =
            tester.widget<SignInScreen>(find.byType(SignInScreen));
        signInWidget.onEnterStudio();
        await tester.pumpAndSettle();

        expect(controller.sessionMode, StudioSessionMode.signedOut);
        expect(find.byType(SignInScreen), findsOneWidget);
        expect(find.byType(ProjectsHomeScreen), findsNothing);
        expect(find.byType(IntakeScreen), findsNothing);
        expect(find.byType(EditorScreen), findsNothing);

        // Now complete real authenticated Google sign-in -> enters ProjectsHomeScreen.
        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'creator@peelstudio.test',
        );
        await tester.pump();
        await _tapScrollable(
          tester,
          find.byKey(const Key('signin-continue-button')),
        );
        expect(controller.sessionMode, StudioSessionMode.authenticated);
        expect(find.byType(ProjectsHomeScreen), findsOneWidget);

        // Signing out returns to SignInScreen and clears session.
        await tester.tap(find.byTooltip('Sign out'));
        await tester.pumpAndSettle();

        expect(controller.sessionMode, StudioSessionMode.signedOut);
        expect(controller.authSession, isNull);
        expect(find.byType(SignInScreen), findsOneWidget);
        expect(find.byType(ProjectsHomeScreen), findsNothing);
      },
    );

    testWidgets(
      '4. Successful Google sign-in enters ProjectsHomeScreen, opens EditorScreen, and supports local editing and SVG export',
      (WidgetTester tester) async {
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);
        final AuthService authService = AuthService(
          apiBaseUrl: apiBaseUrl,
          transport: _B12FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async =>
                _googleSuccessResponse(expiresAt: validExpiresAt),
          ),
        );

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: authService,
            generateService: GenerateService(apiBaseUrl: ''),
            isWebOverride: false,
            googleIdTokenProvider: () async => 'verified-b12-google-token',
          ),
        );

        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'creator@peelstudio.test',
        );
        await tester.pump();
        await _tapScrollable(
          tester,
          find.byKey(const Key('signin-continue-button')),
        );

        expect(controller.sessionMode, StudioSessionMode.authenticated);
        expect(controller.authSession?.email, 'creator@peelstudio.test');
        expect(find.byType(ProjectsHomeScreen), findsOneWidget);
        expect(
          find.text('Signed in as creator@peelstudio.test • Private workspace'),
          findsOneWidget,
        );
        expect(find.textContaining('Local Studio'), findsNothing);

        // Open project -> EditorScreen
        await _tapScrollable(
          tester,
          find.text('Creator Drop — 1:1 Launch'),
        );
        expect(find.byType(EditorScreen), findsOneWidget);

        // Verify local layer editing works for signed-in user.
        final String layerId = controller.activeProject!.layers.last.id;
        controller.selectLayer(layerId);
        controller.setLayerOpacity(layerId, 0.7);
        expect(controller.selectedLayer?.opacity, closeTo(0.7, 0.001));
        expect(controller.canUndo, isTrue);

        // Verify SVG export preview works in ExportDrawer.
        await tester.tap(find.byKey(const Key('editor-export-button')));
        await tester.pumpAndSettle();
        await _tapScrollable(
          tester,
          find.byKey(const Key('export-svg-preview-button')),
        );
        expect(find.byKey(const Key('export-feedback-banner')), findsOneWidget);
        expect(find.textContaining('Local Studio'), findsNothing);
      },
    );

    testWidgets(
      '5. Successful Apple reviewer sign-in enters studio with Reviewer Demo badge, never persists session, and keeps live AI gated',
      (WidgetTester tester) async {
        final InMemorySessionKeyValueStore kvStore =
            InMemorySessionKeyValueStore();
        final PersistedSessionStore persistedStore = PersistedSessionStore(
          store: kvStore,
          apiBaseUrl: apiBaseUrl,
          googleClientId: googleClientId,
          now: () => fixedNow,
        );
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);
        final AuthService authService = AuthService(
          apiBaseUrl: apiBaseUrl,
          transport: _B12FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async =>
                _reviewerSuccessResponse(expiresAt: validExpiresAt),
          ),
        );

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: authService,
            generateService: GenerateService(apiBaseUrl: ''),
            googleClientIdOverride: googleClientId,
            isWebOverride: false,
            sessionKeyValueStore: kvStore,
            googleSilentAuthAdapter: _B12FakeSilentAuthAdapter(),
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
          'sample-review-password',
        );
        await tester.pump();
        await _tapScrollable(
          tester,
          find.byKey(const Key('signin-continue-button')),
        );

        expect(controller.sessionMode, StudioSessionMode.authenticated);
        expect(controller.isReviewerDemoSession, isTrue);
        expect(controller.quotaUiState, QuotaUiState.reviewer);
        expect(controller.isAiGenerationReady, isFalse);
        expect(find.byType(ProjectsHomeScreen), findsOneWidget);
        expect(find.textContaining('Reviewer Demo'), findsWidgets);
        expect(find.textContaining('Local Studio'), findsNothing);

        // Reviewer session must NEVER be persisted.
        expect(kvStore.debugSnapshot.containsKey(persistedStore.sessionKey), isFalse);
        expect(
          (await persistedStore.readSession()).status,
          SessionStoreReadStatus.empty,
        );

        // IntakeScreen keeps live AI gated for reviewer_demo.
        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: IntakeScreen(
              controller: controller,
              generateService: GenerateService(apiBaseUrl: apiBaseUrl),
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
        expect(find.textContaining('Local Studio'), findsNothing);
      },
    );

    testWidgets(
      '6. Transient offline recovery on restore preserves credentials and recovers cleanly on Retry',
      (WidgetTester tester) async {
        final InMemorySessionKeyValueStore kvStore =
            InMemorySessionKeyValueStore();
        final PersistedSessionStore persistedStore = PersistedSessionStore(
          store: kvStore,
          apiBaseUrl: apiBaseUrl,
          googleClientId: googleClientId,
          now: () => fixedNow,
        );
        await persistedStore.saveVerifiedSession(
          AuthSession(
            userId: 'google:b12-creator',
            tenantId: 'tenant:b12-creator',
            role: 'beta_creator',
            isAdmin: false,
            authProvider: 'google',
            displayName: 'B12 Creator',
            email: 'creator@peelstudio.test',
            accessToken: 'b12-persisted-token',
            expiresAt: validExpiresAt,
          ),
        );

        bool simulateOffline = true;
        final AuthService authService = AuthService(
          apiBaseUrl: apiBaseUrl,
          transport: _B12FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async {
              if (simulateOffline) {
                throw Exception('Simulated transient offline error');
              }
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  'expires_at': validExpiresAt,
                  'session': <String, Object?>{
                    'user_id': 'google:b12-creator',
                    'tenant_id': 'tenant:b12-creator',
                    'role': 'beta_creator',
                    'is_admin': false,
                    'auth_provider': 'google',
                    'display_name': 'B12 Creator',
                    'email': 'creator@peelstudio.test',
                    'expires_at': validExpiresAt,
                  },
                }),
              );
            },
          ),
        );
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: authService,
            generateService: GenerateService(apiBaseUrl: ''),
            googleClientIdOverride: googleClientId,
            isWebOverride: false,
            sessionKeyValueStore: kvStore,
            googleSilentAuthAdapter: _B12FakeSilentAuthAdapter(),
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

        // Stored credentials must be preserved.
        final SessionStoreReadResult preserved =
            await persistedStore.readSession();
        expect(preserved.status, SessionStoreReadStatus.found);
        expect(preserved.record?.session.userId, 'google:b12-creator');

        // Restore connectivity and tap Retry -> lands cleanly on ProjectsHomeScreen.
        simulateOffline = false;
        await tester.tap(find.byKey(const Key('session-retry-button')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('session-offline-recovery-view')),
          findsNothing,
        );
        expect(find.byType(ProjectsHomeScreen), findsOneWidget);
        expect(controller.sessionMode, StudioSessionMode.authenticated);
      },
    );

    testWidgets(
      '7. Legal links open /privacy and /terms with zero DRAFT or Local Studio Mode copy',
      (WidgetTester tester) async {
        final List<Uri> launchedUris = <Uri>[];
        final List<LaunchMode> launchedModes = <LaunchMode>[];
        LegalLinks.debugIsWebOverride = false;
        LegalLinks.debugBetaAuthBaseUrlOverride =
            'https://auth.peelstudio.test';
        LegalLinks.debugLauncherOverride = (
          Uri uri, {
          required LaunchMode mode,
        }) async {
          launchedUris.add(uri);
          launchedModes.add(mode);
          return true;
        };
        addTearDown(LegalLinks.resetDebugOverrides);

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: const Scaffold(
              body: LegalLinksRow(
                privacyKey: Key('open-privacy'),
                termsKey: Key('open-terms'),
              ),
            ),
          ),
        );

        expect(find.text('Privacy Policy'), findsOneWidget);
        expect(find.text('Terms of Service'), findsOneWidget);
        expect(find.textContaining('DRAFT'), findsNothing);
        expect(find.textContaining('Local Studio'), findsNothing);

        await tester.tap(find.byKey(const Key('open-privacy')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('open-terms')));
        await tester.pumpAndSettle();

        expect(launchedUris, <Uri>[
          Uri.parse('https://auth.peelstudio.test/privacy'),
          Uri.parse('https://auth.peelstudio.test/terms'),
        ]);
        expect(launchedModes, <LaunchMode>[
          LaunchMode.externalApplication,
          LaunchMode.externalApplication,
        ]);
      },
    );
  });
}
