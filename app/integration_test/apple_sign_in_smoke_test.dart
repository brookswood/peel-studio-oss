import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:peel_studio/main.dart';
import 'package:peel_studio/screens/editor_screen.dart';
import 'package:peel_studio/screens/projects_home_screen.dart';
import 'package:peel_studio/screens/sign_in_screen.dart';
import 'package:peel_studio/services/apple_auth_adapter.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/services/session_manager.dart';
import 'package:peel_studio/services/session_storage.dart';
import 'package:peel_studio/state/studio_controller.dart';

const String _syntheticBetaAuthBaseUrl =
    'https://synthetic-b13-beta-auth.peelstudio.test';
const String _syntheticPrivateApiBaseUrl =
    'https://synthetic-b13-private-api.peelstudio.test';

class _SyntheticSilentGoogleAdapter implements GoogleSilentAuthAdapter {
  @override
  Future<GoogleSilentAuthResult> requestSilentIdToken({
    required bool forceRefresh,
  }) async {
    return const GoogleSilentAuthResult.noAccount();
  }

  @override
  Future<void> signOutBestEffort() async {}
}

class _SyntheticAppleSignInAdapter implements AppleSignInAdapter {
  int requestCredentialCount = 0;

  @override
  Future<AppleSignInCredentialResult> requestCredential({
    required String nonceSha256,
  }) async {
    requestCredentialCount += 1;
    return const AppleSignInCredentialResult.success(
      identityToken: 'synthetic-ios-sim-apple-jwt-b13',
      userIdentifier: 'synthetic-ios-sim-apple-user-001',
      displayName: 'Apple Studio Account',
    );
  }

  @override
  Future<AppleCredentialStatus> getCredentialState(
    String userIdentifier,
  ) async {
    return AppleCredentialStatus.authorized;
  }
}

class _CountingPrivateAuthTransport implements AuthHttpTransport {
  int requestCount = 0;

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    requestCount += 1;
    return const AuthHttpResponse(
      statusCode: 500,
      body: '{"detail":"unexpected_private_call"}',
    );
  }
}

class _SyntheticBetaAuthTransport implements AuthHttpTransport {
  int challengeCount = 0;
  int appleSignInCount = 0;
  int logoutCount = 0;

  Map<String, Object?> _appleSessionPayload(String expiresAtIso) {
    return <String, Object?>{
      'user_id': 'apple-fedcba9876543210fedcba98',
      'tenant_id': 'apple-fedcba9876543210fedcba98',
      'role': 'editor',
      'is_admin': false,
      'auth_provider': 'apple',
      'display_name': 'Apple Studio Account',
      'email': null,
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
    final String expiresAtIso = DateTime.now()
        .toUtc()
        .add(const Duration(hours: 24))
        .toIso8601String();

    if (method == 'POST' && uri.path.endsWith('/api/v1/auth/apple/challenge')) {
      challengeCount += 1;
      return AuthHttpResponse(
        statusCode: 200,
        body: jsonEncode(<String, Object?>{
          'challenge_id': 'sim-chal-b13-001',
          'nonce': 'sim-nonce-b13-001',
          'nonce_sha256':
              '2222222222222222222222222222222222222222222222222222222222222222',
          'expires_at': expiresAtIso,
        }),
      );
    }

    if (method == 'POST' && uri.path.endsWith('/api/v1/auth/apple')) {
      appleSignInCount += 1;
      return AuthHttpResponse(
        statusCode: 200,
        body: jsonEncode(<String, Object?>{
          'access_token': 'synthetic-b13-apple-session-token',
          'token_type': 'bearer',
          'expires_at': expiresAtIso,
          'session': _appleSessionPayload(expiresAtIso),
        }),
      );
    }

    if (method == 'GET' && uri.path.endsWith('/api/v1/auth/session')) {
      return AuthHttpResponse(
        statusCode: 200,
        body: jsonEncode(_appleSessionPayload(expiresAtIso)),
      );
    }

    if (method == 'POST' && uri.path.endsWith('/api/v1/auth/logout')) {
      logoutCount += 1;
      return const AuthHttpResponse(
        statusCode: 200,
        body: '{"status":"logged_out"}',
      );
    }

    return const AuthHttpResponse(
      statusCode: 404,
      body: '{"detail":"not_found"}',
    );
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

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'Build 1.0 (13) iOS Simulator Sign in with Apple -> ProjectsHome -> Editor -> SVG export -> Sign out smoke test',
    (WidgetTester tester) async {
      final StudioController controller = StudioController();
      addTearDown(controller.dispose);

      final _CountingPrivateAuthTransport privateTransport =
          _CountingPrivateAuthTransport();
      final _SyntheticBetaAuthTransport betaTransport =
          _SyntheticBetaAuthTransport();
      final _SyntheticAppleSignInAdapter appleAdapter =
          _SyntheticAppleSignInAdapter();
      final InMemorySessionKeyValueStore kvStore =
          InMemorySessionKeyValueStore();

      await tester.pumpWidget(
        PeelStudioApp(
          controller: controller,
          authService: AuthService(
            apiBaseUrl: _syntheticPrivateApiBaseUrl,
            transport: privateTransport,
          ),
          betaAuthService: AuthService.betaAuth(
            apiBaseUrl: _syntheticBetaAuthBaseUrl,
            transport: betaTransport,
          ),
          appleSignInAdapter: appleAdapter,
          generateService: GenerateService(apiBaseUrl: ''),
          sessionKeyValueStore: kvStore,
          googleSilentAuthAdapter: _SyntheticSilentGoogleAdapter(),
          isWebOverride: false,
          isIosOverride: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 1. Verify Sign in with Apple button is visible on SignInScreen with zero guest bypass.
      expect(find.byType(SignInScreen), findsOneWidget);
      expect(find.byKey(const Key('signin-apple-button')), findsOneWidget);
      expect(find.text('Sign in with Apple'), findsOneWidget);
      expect(find.byKey(const Key('signin-local-mode-button')), findsNothing);
      expect(find.textContaining('Local Studio'), findsNothing);
      expect(privateTransport.requestCount, 0);

      // 2. Tap Sign in with Apple -> enters ProjectsHomeScreen as authenticated Apple Beta editor.
      await _tapScrollable(
        tester,
        find.byKey(const Key('signin-apple-button')),
      );

      expect(betaTransport.challengeCount, 1);
      expect(appleAdapter.requestCredentialCount, 1);
      expect(betaTransport.appleSignInCount, 1);
      expect(privateTransport.requestCount, 0);

      expect(controller.sessionMode, StudioSessionMode.authenticated);
      expect(controller.isAppleBetaSession, isTrue);
      expect(controller.quotaUiState, QuotaUiState.standardEditor);
      expect(find.byType(ProjectsHomeScreen), findsOneWidget);
      expect(find.text('Your Projects'), findsOneWidget);
      expect(
        find.text('Signed in with Apple • Private workspace'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      // 3. Open starter project -> EditorScreen -> verify starter layers, edit layer & SVG export.
      await _tapScrollable(
        tester,
        find.text('Creator Drop — 1:1 Launch'),
      );
      expect(find.byType(EditorScreen), findsOneWidget);
      expect(find.byKey(const Key('editor-export-button')), findsOneWidget);
      expect(controller.activeProject, isNotNull);
      expect(controller.activeProject!.layers, isNotEmpty);

      final int initialLayers = controller.activeProject!.layers.length;
      controller.addTextLayer(text: 'Simulator Apple Layer');
      await tester.pumpAndSettle();
      expect(controller.activeProject!.layers.length, initialLayers + 1);

      final String newLayerId = controller.activeProject!.layers.last.id;
      controller.selectLayer(newLayerId);
      controller.setLayerOpacity(newLayerId, 0.85);
      expect(controller.selectedLayer?.opacity, closeTo(0.85, 0.001));
      expect(controller.canUndo, isTrue);

      final String exportedSvg = controller.exportActiveProjectSvg();
      expect(exportedSvg, contains('<svg'));
      expect(exportedSvg, contains('Simulator Apple Layer'));

      await tester.tap(find.byKey(const Key('editor-export-button')));
      await tester.pumpAndSettle();
      expect(find.text('Standard Editor (Apple Beta)'), findsOneWidget);
      await _tapScrollable(
        tester,
        find.byKey(const Key('export-svg-preview-button')),
      );
      expect(find.byKey(const Key('export-feedback-banner')), findsOneWidget);

      // Close export drawer and return to ProjectsHomeScreen to sign out cleanly.
      Navigator.of(
        tester.element(find.byKey(const Key('export-svg-preview-button'))),
      ).pop();
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Back to projects'));
      await tester.pumpAndSettle();
      expect(find.byType(ProjectsHomeScreen), findsOneWidget);

      // 4. Sign out -> returns to SignInScreen with StudioSessionMode.signedOut.
      await tester.tap(find.byTooltip('Sign out'));
      await tester.pumpAndSettle();

      expect(betaTransport.logoutCount, 1);
      expect(privateTransport.requestCount, 0);
      expect(controller.sessionMode, StudioSessionMode.signedOut);
      expect(controller.authSession, isNull);
      expect(find.byType(SignInScreen), findsOneWidget);
      expect(find.byKey(const Key('signin-apple-button')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
