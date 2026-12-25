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
import 'package:peel_studio/state/theme_controller.dart';

const bool _peelThemeQa = bool.fromEnvironment(
  'PEEL_THEME_QA',
  defaultValue: false,
);

const String _syntheticThemeApiBaseUrl =
    'https://synthetic-theme-smoke.peelstudio.test';
const String _syntheticThemeEmail = 'creator@example.com';

class _FakeThemeAuthTransport implements AuthHttpTransport {
  int googleSignInCount = 0;

  Map<String, Object?> _sessionPayload(String expiresAtIso) {
    return <String, Object?>{
      'user_id': 'google:synthetic-theme-smoke-user',
      'tenant_id': 'tenant:synthetic-theme-smoke-user',
      'role': 'beta_creator',
      'is_admin': false,
      'auth_provider': 'google',
      'display_name': 'Synthetic Theme Creator',
      'email': _syntheticThemeEmail,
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
          'access_token': 'synthetic-theme-smoke-session-token',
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

Future<void> _qaPause(WidgetTester tester, String marker) async {
  if (!_peelThemeQa) return;
  debugPrint(marker);
  await tester.runAsync(
    () => Future<void>.delayed(const Duration(seconds: 4)),
  );
  await tester.pump();
}

Future<void> _tapScrollable(
  WidgetTester tester,
  Finder target, {
  bool preferLastScrollable = false,
}) async {
  final Finder scrollables = find.byType(Scrollable);
  if (target.evaluate().isEmpty && scrollables.evaluate().isNotEmpty) {
    await tester.scrollUntilVisible(
      target,
      150.0,
      scrollable: preferLastScrollable ? scrollables.last : scrollables.first,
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
    'Authenticated Dark Mode & Global Settings simulator smoke with optional PEEL_THEME_QA visual capture pauses',
    (WidgetTester tester) async {
      // Zero real network calls: uses an in-memory fake AuthHttpTransport,
      // an unconfigured GenerateService, and isolated InMemoryThemeStore.
      final StudioController controller = StudioController();
      addTearDown(controller.dispose);
      final InMemoryThemeStore themeStore = InMemoryThemeStore();
      final ThemeController themeController = ThemeController(
        store: themeStore,
      );
      addTearDown(themeController.dispose);
      final _FakeThemeAuthTransport transport = _FakeThemeAuthTransport();
      final AuthService fakeAuthService = AuthService(
        apiBaseUrl: _syntheticThemeApiBaseUrl,
        transport: transport,
      );

      await tester.pumpWidget(
        PeelStudioApp(
          controller: controller,
          authService: fakeAuthService,
          generateService: GenerateService(apiBaseUrl: ''),
          googleIdTokenProvider: () async => 'test-google-id-token',
          isWebOverride: false,
          sessionKeyValueStore: InMemorySessionKeyValueStore(),
          enableAutoRestore: false,
          themeController: themeController,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 1. Verify no offline studio bypass on SignInScreen, then authenticate -> ProjectsHomeScreen.
      expect(find.byKey(const Key('signin-local-mode-button')), findsNothing);
      expect(find.textContaining('OFFLINE STUDIO'), findsNothing);
      expect(find.byType(OutlinedButton), findsNothing);

      await tester.enterText(
        find.byKey(const Key('signin-username-field')),
        _syntheticThemeEmail,
      );
      await tester.pumpAndSettle();
      await _tapScrollable(
        tester,
        find.byKey(const Key('signin-continue-button')),
      );
      expect(controller.sessionMode, StudioSessionMode.authenticated);
      expect(controller.authSession, isNotNull);
      expect(transport.googleSignInCount, 1);
      expect(find.text('Your Projects'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 2. Open StudioSettingsSheet -> switch to Dark Mode -> verify Dark brightness.
      await tester.tap(find.byKey(const Key('home-settings-button')));
      await tester.pumpAndSettle();

      final Finder sheetFinder =
          find.byKey(const Key('studio-settings-sheet'));
      expect(sheetFinder, findsOneWidget);

      await _tapScrollable(
        tester,
        find.byKey(const Key('settings-theme-option-dark')),
        preferLastScrollable: true,
      );
      expect(themeController.preference, AppThemePreference.dark);
      expect(themeController.themeMode, ThemeMode.dark);
      expect(
        Theme.of(tester.element(sheetFinder)).brightness,
        Brightness.dark,
      );
      await _qaPause(tester, 'PEEL_QA_SETTINGS_DARK');

      // 3. Close Settings -> verify ProjectsHomeScreen in Dark Mode.
      await tester.tap(find.byKey(const Key('settings-close-button')));
      await tester.pumpAndSettle();
      expect(sheetFinder, findsNothing);
      expect(find.text('Your Projects'), findsOneWidget);
      expect(
        Theme.of(tester.element(find.text('Your Projects'))).brightness,
        Brightness.dark,
      );
      await _qaPause(tester, 'PEEL_QA_PROJECTS_DARK');

      // 4. Open first project into EditorScreen -> verify Dark Mode with zero exceptions.
      await _tapScrollable(
        tester,
        find.text('Creator Drop — 1:1 Launch'),
      );
      final Finder exportButton = find.byKey(const Key('editor-export-button'));
      expect(exportButton, findsOneWidget);
      expect(controller.activeProject, isNotNull);
      expect(
        Theme.of(tester.element(exportButton)).brightness,
        Brightness.dark,
      );
      expect(tester.takeException(), isNull);
      await _qaPause(tester, 'PEEL_QA_EDITOR_DARK');

      // 5. Open Export & Studio Settings drawer -> open Settings -> switch Light -> System -> close.
      await tester.tap(exportButton);
      await tester.pumpAndSettle();

      await _tapScrollable(
        tester,
        find.byKey(const Key('export-open-settings-button')),
        preferLastScrollable: true,
      );
      expect(sheetFinder, findsOneWidget);

      await _tapScrollable(
        tester,
        find.byKey(const Key('settings-theme-option-light')),
        preferLastScrollable: true,
      );
      expect(themeController.preference, AppThemePreference.light);
      expect(themeController.themeMode, ThemeMode.light);
      expect(
        Theme.of(tester.element(sheetFinder)).brightness,
        Brightness.light,
      );

      await _tapScrollable(
        tester,
        find.byKey(const Key('settings-theme-option-system')),
        preferLastScrollable: true,
      );
      expect(themeController.preference, AppThemePreference.system);
      expect(themeController.themeMode, ThemeMode.system);

      await tester.tap(find.byKey(const Key('settings-close-button')));
      await tester.pumpAndSettle();
      expect(sheetFinder, findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
