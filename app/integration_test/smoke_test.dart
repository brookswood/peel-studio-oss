import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:peel_studio/main.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/services/session_storage.dart';
import 'package:peel_studio/state/studio_controller.dart';

const String _syntheticSmokeApiBaseUrl =
    'https://synthetic-smoke.peelstudio.test';
const String _syntheticSmokeEmail = 'creator@example.com';

class _FakeSmokeAuthTransport implements AuthHttpTransport {
  int googleSignInCount = 0;

  Map<String, Object?> _sessionPayload(String expiresAtIso) {
    return <String, Object?>{
      'user_id': 'google:synthetic-smoke-user',
      'tenant_id': 'tenant:synthetic-smoke-user',
      'role': 'beta_creator',
      'is_admin': false,
      'auth_provider': 'google',
      'display_name': 'Synthetic Smoke Creator',
      'email': _syntheticSmokeEmail,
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
        .add(const Duration(hours: 12))
        .toIso8601String();
    if ((uri.path.endsWith('/api/v1/auth/google') ||
            uri.path.endsWith('/api/v1/auth/verify')) &&
        method == 'POST') {
      googleSignInCount += 1;
      return AuthHttpResponse(
        statusCode: 200,
        body: jsonEncode(<String, Object?>{
          'access_token': 'synthetic-smoke-session-token',
          'token_type': 'bearer',
          'expires_at': expiresAtIso,
          'session': _sessionPayload(expiresAtIso),
        }),
      );
    }
    if (uri.path.endsWith('/api/v1/auth/session') && method == 'GET') {
      return AuthHttpResponse(
        statusCode: 200,
        body: jsonEncode(<String, Object?>{
          'expires_at': expiresAtIso,
          'session': _sessionPayload(expiresAtIso),
        }),
      );
    }
    if (uri.path.endsWith('/api/v1/auth/logout') && method == 'POST') {
      return const AuthHttpResponse(statusCode: 200, body: '{"ok":true}');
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
    'iOS Simulator authenticated smoke: SignIn, peel-review password disclosure, ProjectsHome, IntakeScreen, EditorScreen',
    (WidgetTester tester) async {
      // Zero real network calls and zero real credentials: uses an in-memory
      // fake AuthHttpTransport and an unconfigured GenerateService.
      final StudioController controller = StudioController();
      addTearDown(controller.dispose);
      final _FakeSmokeAuthTransport transport = _FakeSmokeAuthTransport();
      final AuthService fakeAuthService = AuthService(
        apiBaseUrl: _syntheticSmokeApiBaseUrl,
        transport: transport,
      );
      final GenerateService offlineGenerateService =
          GenerateService(apiBaseUrl: '');

      await tester.pumpWidget(
        PeelStudioApp(
          controller: controller,
          authService: fakeAuthService,
          generateService: offlineGenerateService,
          googleIdTokenProvider: () async => 'test-google-id-token',
          isWebOverride: false,
          sessionKeyValueStore: InMemorySessionKeyValueStore(),
          enableAutoRestore: false,
        ),
      );
      await tester.pumpAndSettle();

      // 1. App launches cleanly to SignInScreen with no guest/offline bypass.
      final Finder usernameField =
          find.byKey(const Key('signin-username-field'));
      final Finder passwordField =
          find.byKey(const Key('signin-password-field'));
      expect(usernameField, findsOneWidget);
      expect(passwordField, findsNothing);
      expect(find.byKey(const Key('signin-local-mode-button')), findsNothing);
      expect(find.textContaining('OFFLINE STUDIO'), findsNothing);
      expect(find.byType(OutlinedButton), findsNothing);
      expect(tester.takeException(), isNull);

      // 2. Reviewer password disclosure & clear-on-switch invariant.
      await tester.enterText(usernameField, 'peel-review');
      await tester.pumpAndSettle();
      expect(passwordField, findsOneWidget);

      await tester.enterText(passwordField, 'dummy-smoke-input');
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(passwordField).controller?.text,
        'dummy-smoke-input',
      );

      await tester.enterText(usernameField, _syntheticSmokeEmail);
      await tester.pumpAndSettle();
      expect(passwordField, findsNothing);

      await tester.enterText(usernameField, 'peel-review');
      await tester.pumpAndSettle();
      expect(passwordField, findsOneWidget);
      final TextField clearedPassword = tester.widget<TextField>(passwordField);
      expect(clearedPassword.controller?.text, isEmpty);
      expect(clearedPassword.obscureText, isTrue);

      // 3. Authenticated Sign-In -> ProjectsHomeScreen -> IntakeScreen (both tabs).
      await tester.enterText(usernameField, _syntheticSmokeEmail);
      await tester.pumpAndSettle();
      expect(passwordField, findsNothing);

      await _tapScrollable(
        tester,
        find.byKey(const Key('signin-continue-button')),
      );
      expect(controller.sessionMode, StudioSessionMode.authenticated);
      expect(controller.authSession, isNotNull);
      expect(controller.isGoogleBetaSession, isTrue);
      expect(transport.googleSignInCount, 1);
      expect(find.text('Your Projects'), findsOneWidget);
      expect(find.textContaining('15/15'), findsNothing);
      expect(find.textContaining('AI Ready'), findsNothing);
      expect(tester.takeException(), isNull);

      await _tapScrollable(
        tester,
        find.byKey(const Key('home-open-intake-button')),
      );
      expect(find.byKey(const Key('intake-prompt-field')), findsOneWidget);
      expect(
        find.byKey(const Key('intake-generate-gated-banner')),
        findsOneWidget,
      );
      expect(find.textContaining('15/15'), findsNothing);
      expect(find.textContaining('AI Ready'), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(const Key('intake-tab-upload')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('intake-peel-mode-toggle')),
        findsOneWidget,
      );
      expect(find.text('SVG Layers'), findsOneWidget);
      expect(find.text('PNG Layers'), findsOneWidget);
      expect(find.textContaining('15/15'), findsNothing);
      expect(find.textContaining('AI Ready'), findsNothing);
      expect(tester.takeException(), isNull);

      // 4. Return to ProjectsHomeScreen -> open starter project into EditorScreen.
      await tester.tap(find.byTooltip('Back to projects'));
      await tester.pumpAndSettle();
      expect(find.text('Your Projects'), findsOneWidget);

      await _tapScrollable(
        tester,
        find.text('Creator Drop — 1:1 Launch'),
      );
      expect(find.byKey(const Key('editor-export-button')), findsOneWidget);
      expect(controller.activeProject, isNotNull);
      expect(controller.sessionMode, StudioSessionMode.authenticated);
      expect(tester.takeException(), isNull);
    },
  );
}
