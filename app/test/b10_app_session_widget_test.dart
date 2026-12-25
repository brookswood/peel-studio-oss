import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/main.dart';
import 'package:peel_studio/screens/sign_in_screen.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/services/persisted_session_store.dart';
import 'package:peel_studio/services/session_manager.dart';
import 'package:peel_studio/services/session_storage.dart';
import 'package:peel_studio/state/studio_controller.dart';

class _FakeGoogleSilentAuthAdapter implements GoogleSilentAuthAdapter {
  _FakeGoogleSilentAuthAdapter({
    this.result = const GoogleSilentAuthResult.noAccount(),
  });

  GoogleSilentAuthResult result;
  int requestCalls = 0;
  int signOutCalls = 0;

  @override
  Future<GoogleSilentAuthResult> requestSilentIdToken({
    required bool forceRefresh,
  }) async {
    requestCalls += 1;
    return result;
  }

  @override
  Future<void> signOutBestEffort() async {
    signOutCalls += 1;
  }
}

class _FakeSessionAuthTransport implements AuthHttpTransport {
  _FakeSessionAuthTransport({
    required this.expiresAtIso,
    this.simulateTransientFailure = false,
    this.sessionGate,
  });

  final String expiresAtIso;
  bool simulateTransientFailure;
  Completer<void>? sessionGate;
  int sessionFetchCount = 0;
  int googleSignInCount = 0;
  int logoutCount = 0;

  Map<String, Object?> _sessionPayload() {
    return <String, Object?>{
      'user_id': 'google:b10-widget-user',
      'tenant_id': 'tenant:b10-widget-user',
      'role': 'beta_creator',
      'is_admin': false,
      'auth_provider': 'google',
      'display_name': 'B10 Widget Creator',
      'email': 'creator@peelstudio.test',
      'expires_at': expiresAtIso,
    };
  }

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    if (uri.path.endsWith('/api/v1/auth/session') && method == 'GET') {
      sessionFetchCount += 1;
      if (sessionGate != null && !sessionGate!.isCompleted) {
        await sessionGate!.future;
      }
      if (simulateTransientFailure) {
        throw Exception('Simulated offline transport');
      }
      return AuthHttpResponse(
        statusCode: 200,
        body: jsonEncode(<String, Object?>{
          'expires_at': expiresAtIso,
          'session': _sessionPayload(),
        }),
      );
    }

    if (uri.path.endsWith('/api/v1/auth/google') && method == 'POST') {
      googleSignInCount += 1;
      if (simulateTransientFailure) {
        throw Exception('Simulated offline transport');
      }
      return AuthHttpResponse(
        statusCode: 200,
        body: jsonEncode(<String, Object?>{
          'access_token': 'synthetic-renewed-bearer-token',
          'token_type': 'bearer',
          'expires_at': expiresAtIso,
          'session': _sessionPayload(),
        }),
      );
    }

    if (uri.path.endsWith('/api/v1/auth/logout') && method == 'POST') {
      logoutCount += 1;
      return const AuthHttpResponse(statusCode: 200, body: '{"ok":true}');
    }

    return const AuthHttpResponse(statusCode: 404, body: '{"detail":"not_found"}');
  }
}

void main() {
  const String apiBaseUrl = 'https://synthetic-b10-widget.peelstudio.test';
  const String googleClientId = 'synthetic-b10-widget-client';
  final DateTime fixedNow = DateTime.utc(2026, 12, 24, 12, 0, 0);
  final String validExpiresAt =
      fixedNow.add(const Duration(hours: 12)).toIso8601String();

  AuthSession buildSyntheticGoogleSession({
    String token = 'synthetic-persisted-bearer-token',
  }) {
    return AuthSession(
      userId: 'google:b10-widget-user',
      tenantId: 'tenant:b10-widget-user',
      role: 'beta_creator',
      isAdmin: false,
      authProvider: 'google',
      displayName: 'B10 Widget Creator',
      email: 'creator@peelstudio.test',
      accessToken: token,
      expiresAt: validExpiresAt,
    );
  }

  group('Build 1.0 (10) PeelStudioApp session persistence & recovery UI', () {
    testWidgets(
      '1. Cold start with persisted session shows restoring view (NO SignInScreen flash) and transitions directly to ProjectsHomeScreen',
      (WidgetTester tester) async {
        final InMemorySessionKeyValueStore kvStore =
            InMemorySessionKeyValueStore();
        final PersistedSessionStore persistedStore = PersistedSessionStore(
          store: kvStore,
          apiBaseUrl: apiBaseUrl,
          googleClientId: googleClientId,
          now: () => fixedNow,
        );
        await persistedStore.saveVerifiedSession(buildSyntheticGoogleSession());

        final Completer<void> sessionGate = Completer<void>();
        final _FakeSessionAuthTransport transport = _FakeSessionAuthTransport(
          expiresAtIso: validExpiresAt,
          sessionGate: sessionGate,
        );
        final AuthService authService = AuthService(
          apiBaseUrl: apiBaseUrl,
          transport: transport,
        );
        final StudioController controller = StudioController();
        final _FakeGoogleSilentAuthAdapter googleAdapter =
            _FakeGoogleSilentAuthAdapter();

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: authService,
            generateService: GenerateService(apiBaseUrl: ''),
            googleClientIdOverride: googleClientId,
            isWebOverride: false,
            sessionKeyValueStore: kvStore,
            googleSilentAuthAdapter: googleAdapter,
            clockNow: () => fixedNow,
          ),
        );

        // First frame must show branded restoring view and NEVER flash SignInScreen.
        expect(find.byKey(const Key('session-restoring-view')), findsOneWidget);
        expect(find.text('Restoring your studio session...'), findsOneWidget);
        expect(find.byKey(const Key('signin-username-field')), findsNothing);

        // Complete the session verification call and transition directly to ProjectsHomeScreen.
        sessionGate.complete();
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('session-restoring-view')), findsNothing);
        expect(find.byKey(const Key('signin-username-field')), findsNothing);
        expect(find.text('Your Projects'), findsOneWidget);
        expect(controller.isGoogleBetaSession, isTrue);
        expect(controller.authSession?.email, 'creator@peelstudio.test');
        expect(transport.sessionFetchCount, 1);
      },
    );

    testWidgets(
      '2a. Cold start with transient network failure shows offline recovery view, preserves persisted session, and recovers on Retry',
      (WidgetTester tester) async {
        final InMemorySessionKeyValueStore kvStore =
            InMemorySessionKeyValueStore();
        final PersistedSessionStore persistedStore = PersistedSessionStore(
          store: kvStore,
          apiBaseUrl: apiBaseUrl,
          googleClientId: googleClientId,
          now: () => fixedNow,
        );
        await persistedStore.saveVerifiedSession(buildSyntheticGoogleSession());

        final _FakeSessionAuthTransport transport = _FakeSessionAuthTransport(
          expiresAtIso: validExpiresAt,
          simulateTransientFailure: true,
        );
        final AuthService authService = AuthService(
          apiBaseUrl: apiBaseUrl,
          transport: transport,
        );
        final StudioController controller = StudioController();

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: authService,
            generateService: GenerateService(apiBaseUrl: ''),
            googleClientIdOverride: googleClientId,
            isWebOverride: false,
            sessionKeyValueStore: kvStore,
            googleSilentAuthAdapter: _FakeGoogleSilentAuthAdapter(),
            clockNow: () => fixedNow,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('session-offline-recovery-view')),
          findsOneWidget,
        );
        final Finder retryButton = find.byKey(const Key('session-retry-button'));
        final Finder signOutButton =
            find.byKey(const Key('session-offline-signout-button'));
        expect(retryButton, findsOneWidget);
        expect(signOutButton, findsOneWidget);
        expect(find.byKey(const Key('signin-username-field')), findsNothing);

        // Touch target accessibility invariant (>= 44x44).
        final Size retrySize = tester.getSize(retryButton);
        final Size signOutSize = tester.getSize(signOutButton);
        expect(retrySize.height, greaterThanOrEqualTo(44.0));
        expect(retrySize.width, greaterThanOrEqualTo(44.0));
        expect(signOutSize.height, greaterThanOrEqualTo(44.0));
        expect(signOutSize.width, greaterThanOrEqualTo(44.0));

        // Persisted session must remain intact across transient offline failures.
        final SessionStoreReadResult preserved =
            await persistedStore.readSession();
        expect(preserved.status, SessionStoreReadStatus.found);
        expect(preserved.record?.session.userId, 'google:b10-widget-user');

        // Restore connectivity and tap Retry -> lands directly on ProjectsHomeScreen.
        transport.simulateTransientFailure = false;
        await tester.ensureVisible(retryButton);
        await tester.tap(retryButton);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('session-offline-recovery-view')),
          findsNothing,
        );
        expect(find.text('Your Projects'), findsOneWidget);
        expect(controller.isGoogleBetaSession, isTrue);
      },
    );

    testWidgets(
      '2b. Transient offline recovery view recovers automatically on AppLifecycleState.resumed',
      (WidgetTester tester) async {
        final InMemorySessionKeyValueStore kvStore =
            InMemorySessionKeyValueStore();
        final PersistedSessionStore persistedStore = PersistedSessionStore(
          store: kvStore,
          apiBaseUrl: apiBaseUrl,
          googleClientId: googleClientId,
          now: () => fixedNow,
        );
        await persistedStore.saveVerifiedSession(buildSyntheticGoogleSession());

        final _FakeSessionAuthTransport transport = _FakeSessionAuthTransport(
          expiresAtIso: validExpiresAt,
          simulateTransientFailure: true,
        );
        final AuthService authService = AuthService(
          apiBaseUrl: apiBaseUrl,
          transport: transport,
        );
        final StudioController controller = StudioController();

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: authService,
            generateService: GenerateService(apiBaseUrl: ''),
            googleClientIdOverride: googleClientId,
            isWebOverride: false,
            sessionKeyValueStore: kvStore,
            googleSilentAuthAdapter: _FakeGoogleSilentAuthAdapter(),
            clockNow: () => fixedNow,
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('session-offline-recovery-view')),
          findsOneWidget,
        );

        // Network returns when the app resumes from background.
        transport.simulateTransientFailure = false;
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const Key('session-offline-recovery-view')),
          findsNothing,
        );
        expect(find.text('Your Projects'), findsOneWidget);
        expect(controller.isGoogleBetaSession, isTrue);
      },
    );

    testWidgets(
      '3. Explicit Sign Out clears persisted session and blocks silent re-entry on next cold restart',
      (WidgetTester tester) async {
        final InMemorySessionKeyValueStore kvStore =
            InMemorySessionKeyValueStore();
        final PersistedSessionStore persistedStore = PersistedSessionStore(
          store: kvStore,
          apiBaseUrl: apiBaseUrl,
          googleClientId: googleClientId,
          now: () => fixedNow,
        );
        await persistedStore.saveVerifiedSession(buildSyntheticGoogleSession());

        final _FakeSessionAuthTransport transport = _FakeSessionAuthTransport(
          expiresAtIso: validExpiresAt,
        );
        final AuthService authService = AuthService(
          apiBaseUrl: apiBaseUrl,
          transport: transport,
        );
        final _FakeGoogleSilentAuthAdapter googleAdapter =
            _FakeGoogleSilentAuthAdapter(
          result: const GoogleSilentAuthResult.token(
            'synthetic-silent-token-must-be-blocked-after-logout',
          ),
        );
        final StudioController firstController = StudioController();

        await tester.pumpWidget(
          PeelStudioApp(
            key: const ValueKey<String>('launch-1'),
            controller: firstController,
            authService: authService,
            generateService: GenerateService(apiBaseUrl: ''),
            googleClientIdOverride: googleClientId,
            isWebOverride: false,
            sessionKeyValueStore: kvStore,
            googleSilentAuthAdapter: googleAdapter,
            clockNow: () => fixedNow,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Your Projects'), findsOneWidget);
        expect(firstController.isGoogleBetaSession, isTrue);

        // Tap Sign Out in ProjectsHomeScreen app bar.
        await tester.tap(find.byTooltip('Sign out'));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('signin-username-field')), findsOneWidget);
        expect(firstController.sessionMode, StudioSessionMode.signedOut);
        expect(await persistedStore.readExplicitlySignedOut(), isTrue);
        final SessionStoreReadResult afterSignOut =
            await persistedStore.readSession();
        expect(afterSignOut.status, SessionStoreReadStatus.explicitlySignedOut);
        expect(googleAdapter.signOutCalls, greaterThanOrEqualTo(1));

        // Cold restart with a fresh widget tree & fresh StudioController on the same store.
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();

        final StudioController secondController = StudioController();
        googleAdapter.requestCalls = 0;

        await tester.pumpWidget(
          PeelStudioApp(
            key: const ValueKey<String>('launch-2'),
            controller: secondController,
            authService: authService,
            generateService: GenerateService(apiBaseUrl: ''),
            googleClientIdOverride: googleClientId,
            isWebOverride: false,
            sessionKeyValueStore: kvStore,
            googleSilentAuthAdapter: googleAdapter,
            clockNow: () => fixedNow,
          ),
        );
        await tester.pumpAndSettle();

        // Must stay on SignInScreen and NEVER invoke silent re-entry after explicit logout.
        expect(find.byKey(const Key('signin-username-field')), findsOneWidget);
        expect(find.text('Your Projects'), findsNothing);
        expect(secondController.sessionMode, StudioSessionMode.signedOut);
        expect(googleAdapter.requestCalls, 0);
      },
    );

    testWidgets(
      '4. Unconfigured offline PeelStudioApp lands immediately on SignInScreen on first frame (backward compatibility)',
      (WidgetTester tester) async {
        final StudioController controller = StudioController();
        final AuthService offlineAuth = AuthService(apiBaseUrl: '');

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: offlineAuth,
            generateService: GenerateService(apiBaseUrl: ''),
          ),
        );

        // Immediately on frame 1 (no extra pump required), SignInScreen is ready.
        expect(find.byKey(const Key('signin-username-field')), findsOneWidget);
        expect(find.byKey(const Key('session-restoring-view')), findsNothing);
        expect(
          find.byKey(const Key('session-offline-recovery-view')),
          findsNothing,
        );
        expect(controller.sessionMode, StudioSessionMode.signedOut);
      },
    );

    testWidgets(
      '5. SignInScreen displays accessible session-status-banner when initialStatusMessage is provided',
      (WidgetTester tester) async {
        final StudioController controller = StudioController();
        final AuthService offlineAuth = AuthService(apiBaseUrl: '');

        await tester.pumpWidget(
          MaterialApp(
            home: SignInScreen(
              controller: controller,
              authService: offlineAuth,
              onEnterStudio: () {},
              initialStatusMessage:
                  'Your studio session expired. Sign in again to continue.',
            ),
          ),
        );

        expect(find.byKey(const Key('session-status-banner')), findsOneWidget);
        expect(
          find.text('Your studio session expired. Sign in again to continue.'),
          findsOneWidget,
        );
      },
    );
  });
}
