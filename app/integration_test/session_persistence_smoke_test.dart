import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:peel_studio/main.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/services/persisted_session_store.dart';
import 'package:peel_studio/services/session_manager.dart';
import 'package:peel_studio/services/session_storage.dart';
import 'package:peel_studio/state/studio_controller.dart';

/// Build 1.0 (10) REAL iOS Keychain Integration Smoke Test.
///
/// Uses a synthetic-only fake [AuthHttpTransport] (zero real network calls,
/// zero real secrets) paired with the REAL [SecureSessionKeyValueStore]
/// (`FlutterSecureStorage`) under an isolated synthetic namespace.
///
/// Supports `--dart-define=PEEL_KEYCHAIN_SMOKE_PHASE=<all|seed|restore>`:
/// - `all` (default): clean -> sign in -> verify Keychain write -> cold restart
///   -> verify restore without SignInScreen flash -> sign out -> verify Keychain
///   cleared & logout flag set -> clean up synthetic keys.
/// - `seed`: clean -> sign in -> verify Keychain write (leaves record in real
///   Keychain for a separate second app launch running `restore`).
/// - `restore`: cold launch -> verify restore from Keychain left by `seed` ->
///   sign out -> verify Keychain cleared -> clean up synthetic keys.
const String _smokePhase = String.fromEnvironment(
  'PEEL_KEYCHAIN_SMOKE_PHASE',
  defaultValue: 'all',
);

const String _syntheticApiBaseUrl =
    'https://synthetic-b10-keychain.peelstudio.test';
const String _syntheticGoogleClientId = 'synthetic-b10-keychain-client';
const String _syntheticCreatorEmail = 'synthetic.b10.creator@peelstudio.test';

class _SyntheticGoogleSilentAuthAdapter implements GoogleSilentAuthAdapter {
  int requestCalls = 0;
  int signOutCalls = 0;

  @override
  Future<GoogleSilentAuthResult> requestSilentIdToken({
    required bool forceRefresh,
  }) async {
    requestCalls += 1;
    return const GoogleSilentAuthResult.noAccount();
  }

  @override
  Future<void> signOutBestEffort() async {
    signOutCalls += 1;
  }
}

class _SyntheticKeychainAuthTransport implements AuthHttpTransport {
  _SyntheticKeychainAuthTransport({
    required this.expiresAtIso,
    this.sessionGate,
  });

  final String expiresAtIso;
  Completer<void>? sessionGate;
  int googleSignInCount = 0;
  int sessionFetchCount = 0;
  int logoutCount = 0;

  Map<String, Object?> _sessionPayload() {
    return <String, Object?>{
      'user_id': 'google:synthetic-b10-keychain-user',
      'tenant_id': 'tenant:synthetic-b10-keychain-user',
      'role': 'beta_creator',
      'is_admin': false,
      'auth_provider': 'google',
      'display_name': 'Synthetic Keychain Creator',
      'email': _syntheticCreatorEmail,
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
    if (uri.path.endsWith('/api/v1/auth/google') && method == 'POST') {
      googleSignInCount += 1;
      return AuthHttpResponse(
        statusCode: 200,
        body: jsonEncode(<String, Object?>{
          'access_token': 'synthetic-keychain-session-token-b10',
          'token_type': 'bearer',
          'expires_at': expiresAtIso,
          'session': _sessionPayload(),
        }),
      );
    }

    if (uri.path.endsWith('/api/v1/auth/session') && method == 'GET') {
      sessionFetchCount += 1;
      if (sessionGate != null && !sessionGate!.isCompleted) {
        await sessionGate!.future;
      }
      return AuthHttpResponse(
        statusCode: 200,
        body: jsonEncode(<String, Object?>{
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

Future<void> _cleanupSyntheticKeychain(
  SecureSessionKeyValueStore rawStore,
  PersistedSessionStore persistedStore,
) async {
  await rawStore.delete(persistedStore.sessionKey);
  await rawStore.delete(persistedStore.logoutFlagKey);
}

Future<void> _runSeedPhase(
  WidgetTester tester, {
  required String expiresAtIso,
}) async {
  final SecureSessionKeyValueStore rawStore = SecureSessionKeyValueStore();
  final PersistedSessionStore persistedStore = PersistedSessionStore(
    store: rawStore,
    apiBaseUrl: _syntheticApiBaseUrl,
    googleClientId: _syntheticGoogleClientId,
  );
  await _cleanupSyntheticKeychain(rawStore, persistedStore);

  final _SyntheticKeychainAuthTransport transport =
      _SyntheticKeychainAuthTransport(expiresAtIso: expiresAtIso);
  final AuthService authService = AuthService(
    apiBaseUrl: _syntheticApiBaseUrl,
    transport: transport,
  );
  final StudioController controller = StudioController();

  await tester.pumpWidget(
    PeelStudioApp(
      key: const ValueKey<String>('keychain-smoke-seed'),
      controller: controller,
      authService: authService,
      generateService: GenerateService(apiBaseUrl: ''),
      googleClientIdOverride: _syntheticGoogleClientId,
      googleIdTokenProvider: () async => 'synthetic-b10-google-id-token',
      isWebOverride: false,
      sessionKeyValueStore: rawStore,
      googleSilentAuthAdapter: _SyntheticGoogleSilentAuthAdapter(),
    ),
  );
  await tester.pumpAndSettle();

  expect(find.byKey(const Key('signin-username-field')), findsOneWidget);

  await tester.enterText(
    find.byKey(const Key('signin-username-field')),
    _syntheticCreatorEmail,
  );
  await tester.pumpAndSettle();

  await _tapScrollable(
    tester,
    find.byKey(const Key('signin-continue-button')),
  );

  expect(find.text('Your Projects'), findsOneWidget);
  expect(controller.isGoogleBetaSession, isTrue);
  expect(controller.authSession?.email, _syntheticCreatorEmail);
  expect(transport.googleSignInCount, 1);

  // Wait briefly for the async Keychain write triggered by onInteractiveSignInSucceeded.
  String? rawPayload;
  for (int attempt = 0; attempt < 40; attempt += 1) {
    rawPayload = await rawStore.read(persistedStore.sessionKey);
    if (rawPayload != null && rawPayload.trim().isNotEmpty) {
      break;
    }
    await tester.pump(const Duration(milliseconds: 50));
  }

  // Verify the REAL Keychain contains the persisted synthetic session record.
  expect(rawPayload, isNotNull);
  expect(rawPayload!.trim(), isNotEmpty);

  final SessionStoreReadResult readBack = await persistedStore.readSession();
  expect(readBack.status, SessionStoreReadStatus.found);
  expect(readBack.record?.session.email, _syntheticCreatorEmail);
  expect(await persistedStore.readExplicitlySignedOut(), isFalse);
  expect(tester.takeException(), isNull);
}

Future<void> _runRestoreAndSignOutPhase(
  WidgetTester tester, {
  required String expiresAtIso,
}) async {
  final SecureSessionKeyValueStore freshRawStore = SecureSessionKeyValueStore();
  final PersistedSessionStore freshPersistedStore = PersistedSessionStore(
    store: freshRawStore,
    apiBaseUrl: _syntheticApiBaseUrl,
    googleClientId: _syntheticGoogleClientId,
  );

  try {
    final Completer<void> sessionGate = Completer<void>();
    final _SyntheticKeychainAuthTransport transport =
        _SyntheticKeychainAuthTransport(
      expiresAtIso: expiresAtIso,
      sessionGate: sessionGate,
    );
    final AuthService authService = AuthService(
      apiBaseUrl: _syntheticApiBaseUrl,
      transport: transport,
    );
    final StudioController freshController = StudioController();
    final _SyntheticGoogleSilentAuthAdapter googleAdapter =
        _SyntheticGoogleSilentAuthAdapter();

    await tester.pumpWidget(
      PeelStudioApp(
        key: const ValueKey<String>('keychain-smoke-restore'),
        controller: freshController,
        authService: authService,
        generateService: GenerateService(apiBaseUrl: ''),
        googleClientIdOverride: _syntheticGoogleClientId,
        isWebOverride: false,
        sessionKeyValueStore: freshRawStore,
        googleSilentAuthAdapter: googleAdapter,
      ),
    );

    // Cold launch restores from REAL Keychain without flashing SignInScreen.
    expect(find.byKey(const Key('session-restoring-view')), findsOneWidget);
    expect(find.byKey(const Key('signin-username-field')), findsNothing);

    sessionGate.complete();
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('session-restoring-view')), findsNothing);
    expect(find.byKey(const Key('signin-username-field')), findsNothing);
    expect(find.text('Your Projects'), findsOneWidget);
    expect(freshController.isGoogleBetaSession, isTrue);
    expect(freshController.authSession?.email, _syntheticCreatorEmail);
    expect(transport.sessionFetchCount, 1);

    // Tap Sign Out -> clears REAL Keychain record and sets explicit logout flag.
    await tester.tap(find.byTooltip('Sign out'));
    await tester.pumpAndSettle();

    expect(find.byKey(const Key('signin-username-field')), findsOneWidget);
    expect(freshController.sessionMode, StudioSessionMode.signedOut);

    final String? clearedRaw =
        await freshRawStore.read(freshPersistedStore.sessionKey);
    expect(clearedRaw, isNull);
    expect(await freshPersistedStore.readExplicitlySignedOut(), isTrue);
    expect(tester.takeException(), isNull);
  } finally {
    await _cleanupSyntheticKeychain(freshRawStore, freshPersistedStore);
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'Real Keychain session persistence smoke (phase: $_smokePhase)',
    (WidgetTester tester) async {
      final String expiresAtIso = DateTime.now()
          .toUtc()
          .add(const Duration(hours: 12))
          .toIso8601String();

      switch (_smokePhase) {
        case 'seed':
          await _runSeedPhase(tester, expiresAtIso: expiresAtIso);
          break;
        case 'restore':
          await _runRestoreAndSignOutPhase(tester, expiresAtIso: expiresAtIso);
          break;
        case 'all':
        default:
          await _runSeedPhase(tester, expiresAtIso: expiresAtIso);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
          await _runRestoreAndSignOutPhase(tester, expiresAtIso: expiresAtIso);
          break;
      }
    },
  );
}
