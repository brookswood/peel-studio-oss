import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/main.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/state/studio_controller.dart';

class _StubAuthTransport implements AuthHttpTransport {
  _StubAuthTransport(this.response);

  final AuthHttpResponse response;

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    return response;
  }
}

Future<void> _tapScrollableItem(WidgetTester tester, Finder target) async {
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
  group('Screen 1 — Username-first Sign-In invariants', () {
    testWidgets(
      'reveals secure password field ONLY for exact trimmed "peel-review"',
      (WidgetTester tester) async {
        final StudioController controller = StudioController();
        final AuthService authService = AuthService(apiBaseUrl: '');

        await tester.pumpWidget(
          PeelStudioApp(controller: controller, authService: authService),
        );

        final Finder usernameField =
            find.byKey(const Key('signin-username-field'));
        final Finder passwordField =
            find.byKey(const Key('signin-password-field'));

        expect(usernameField, findsOneWidget);
        expect(passwordField, findsNothing);

        await tester.enterText(usernameField, '  peel-review  ');
        await tester.pump();
        expect(passwordField, findsOneWidget);

        final TextField pwWidget = tester.widget<TextField>(passwordField);
        expect(pwWidget.obscureText, isTrue);

        await tester.tap(find.byKey(const Key('signin-password-toggle')));
        await tester.pump();
        expect(tester.widget<TextField>(passwordField).obscureText, isFalse);
      },
    );

    testWidgets(
      'keeps password hidden for all other nonempty usernames and fails closed without backend',
      (WidgetTester tester) async {
        final StudioController controller = StudioController();
        final AuthService authService = AuthService(apiBaseUrl: '');

        await tester.pumpWidget(
          PeelStudioApp(controller: controller, authService: authService),
        );

        final Finder usernameField =
            find.byKey(const Key('signin-username-field'));
        final Finder passwordField =
            find.byKey(const Key('signin-password-field'));
        final Finder continueButton =
            find.byKey(const Key('signin-continue-button'));

        for (final String candidate in <String>[
          'creator@example.com',
          'peel-review2',
          'PEEL-REVIEW',
        ]) {
          await tester.enterText(usernameField, candidate);
          await tester.pump();
          expect(passwordField, findsNothing);

          await tester.ensureVisible(continueButton);
          await tester.pumpAndSettle();
          await tester.tap(continueButton);
          await tester.pumpAndSettle();

          expect(controller.sessionMode, StudioSessionMode.signedOut);
          expect(
            find.byKey(const Key('signin-status-banner')),
            findsOneWidget,
          );
          expect(find.text('Your Projects'), findsNothing);
        }
      },
    );

    testWidgets(
      '(d) clears password immediately when switching identity away from peel-review',
      (WidgetTester tester) async {
        final StudioController controller = StudioController();
        final AuthService authService = AuthService(apiBaseUrl: '');

        await tester.pumpWidget(
          PeelStudioApp(controller: controller, authService: authService),
        );

        final Finder usernameField =
            find.byKey(const Key('signin-username-field'));
        final Finder passwordField =
            find.byKey(const Key('signin-password-field'));

        await tester.enterText(usernameField, 'peel-review');
        await tester.pump();
        expect(passwordField, findsOneWidget);

        await tester.enterText(passwordField, 'temporary-review-secret');
        await tester.pump();
        expect(
          tester.widget<TextField>(passwordField).controller?.text,
          'temporary-review-secret',
        );

        // Switch username away from peel-review -> hides & clears password.
        await tester.enterText(usernameField, 'peel-review2');
        await tester.pump();
        expect(passwordField, findsNothing);

        // Re-entering peel-review reveals an EMPTY, obscured password field.
        await tester.enterText(usernameField, 'peel-review');
        await tester.pump();
        expect(passwordField, findsOneWidget);
        final TextField restored = tester.widget<TextField>(passwordField);
        expect(restored.controller?.text, isEmpty);
        expect(restored.obscureText, isTrue);
      },
    );

    testWidgets(
      '(a) authenticates peel-review with FastAPI session (email: null) and enters studio',
      (WidgetTester tester) async {
        final StudioController controller = StudioController();
        final AuthService authService = AuthService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _StubAuthTransport(
            AuthHttpResponse(
              statusCode: 200,
              body: jsonEncode(<String, Object?>{
                'access_token': 'review-token-1',
                'token_type': 'bearer',
                'expires_at': '2026-12-25T00:00:00Z',
                'session': <String, Object?>{
                  'user_id': 'demo-apple-review',
                  'tenant_id': 'demo-apple-review',
                  'role': 'reviewer_demo',
                  'is_admin': false,
                  'auth_provider': 'review_password',
                  'display_name': 'App Review Demo',
                  'email': null,
                  'expires_at': '2026-12-25T00:00:00Z',
                },
              }),
            ),
          ),
        );

        await tester.pumpWidget(
          PeelStudioApp(controller: controller, authService: authService),
        );

        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'peel-review',
        );
        await tester.pump();
        await tester.enterText(
          find.byKey(const Key('signin-password-field')),
          'sample-pass',
        );
        await tester.pump();

        await _tapScrollableItem(
          tester,
          find.byKey(const Key('signin-continue-button')),
        );

        expect(controller.sessionMode, StudioSessionMode.authenticated);
        expect(controller.authSession?.email, isNull);
        expect(find.text('Your Projects'), findsOneWidget);
      },
    );

    testWidgets(
      '(b) authenticates Google Sign-In with verified email and enters studio',
      (WidgetTester tester) async {
        final StudioController controller = StudioController();
        final AuthService authService = AuthService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _StubAuthTransport(
            AuthHttpResponse(
              statusCode: 200,
              body: jsonEncode(<String, Object?>{
                'access_token': 'google-token-1',
                'token_type': 'bearer',
                'expires_at': '2026-12-25T00:00:00Z',
                'session': <String, Object?>{
                  'user_id': 'google:123',
                  'tenant_id': 'tenant:123',
                  'role': 'beta_creator',
                  'is_admin': false,
                  'auth_provider': 'google',
                  'display_name': 'Creator',
                  'email': 'creator@example.com',
                  'expires_at': '2026-12-25T00:00:00Z',
                },
              }),
            ),
          ),
        );

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: authService,
            generateService: GenerateService(apiBaseUrl: ''),
            isWebOverride: false,
            googleIdTokenProvider: () async => 'verified-google-id-token',
          ),
        );

        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'creator@example.com',
        );
        await tester.pump();

        await _tapScrollableItem(
          tester,
          find.byKey(const Key('signin-continue-button')),
        );

        expect(controller.sessionMode, StudioSessionMode.authenticated);
        expect(controller.authSession?.email, 'creator@example.com');
        expect(find.text('Your Projects'), findsOneWidget);
      },
    );

    testWidgets(
      '(c) rejects login when access_token is empty and stays signed out',
      (WidgetTester tester) async {
        final StudioController controller = StudioController();
        final AuthService authService = AuthService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _StubAuthTransport(
            AuthHttpResponse(
              statusCode: 200,
              body: jsonEncode(<String, Object?>{
                'access_token': '',
                'token_type': 'bearer',
                'session': <String, Object?>{
                  'user_id': 'demo-apple-review',
                  'tenant_id': 'demo-apple-review',
                  'role': 'reviewer_demo',
                  'is_admin': false,
                  'auth_provider': 'review_password',
                  'email': null,
                },
              }),
            ),
          ),
        );

        await tester.pumpWidget(
          PeelStudioApp(controller: controller, authService: authService),
        );

        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'peel-review',
        );
        await tester.pump();
        await tester.enterText(
          find.byKey(const Key('signin-password-field')),
          'sample-pass',
        );
        await tester.pump();

        await _tapScrollableItem(
          tester,
          find.byKey(const Key('signin-continue-button')),
        );

        expect(controller.sessionMode, StudioSessionMode.signedOut);
        expect(find.byKey(const Key('signin-status-banner')), findsOneWidget);
        expect(find.text('Your Projects'), findsNothing);
      },
    );
  });

  group('Authenticated studio end-to-end smoke flow', () {
    AuthService buildAuthenticatedGoogleAuth() {
      return AuthService(
        apiBaseUrl: 'https://api.peelstudio.example',
        transport: _StubAuthTransport(
          AuthHttpResponse(
            statusCode: 200,
            body: jsonEncode(<String, Object?>{
              'access_token': 'google-smoke-token-1',
              'token_type': 'bearer',
              'expires_at': '2026-12-25T00:00:00Z',
              'session': <String, Object?>{
                'user_id': 'google:smoke-123',
                'tenant_id': 'tenant:smoke-123',
                'role': 'beta_creator',
                'is_admin': false,
                'auth_provider': 'google',
                'display_name': 'Smoke Creator',
                'email': 'creator@example.com',
                'expires_at': '2026-12-25T00:00:00Z',
              },
            }),
          ),
        ),
      );
    }

    testWidgets(
      'works at default 800x600 viewport: signs in with Google, opens project, previews SVG',
      (WidgetTester tester) async {
        final StudioController controller = StudioController();
        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: buildAuthenticatedGoogleAuth(),
            generateService: GenerateService(apiBaseUrl: ''),
            isWebOverride: false,
            googleIdTokenProvider: () async => 'verified-smoke-google-id-token',
          ),
        );

        expect(
          find.byKey(const Key('signin-local-mode-button')),
          findsNothing,
        );

        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'creator@example.com',
        );
        await tester.pump();
        await _tapScrollableItem(
          tester,
          find.byKey(const Key('signin-continue-button')),
        );

        expect(controller.sessionMode, StudioSessionMode.authenticated);
        expect(find.text('Your Projects'), findsOneWidget);

        await _tapScrollableItem(
          tester,
          find.text('Creator Drop — 1:1 Launch'),
        );

        expect(find.byKey(const Key('editor-export-button')), findsOneWidget);
        await tester.tap(find.byKey(const Key('editor-export-button')));
        await tester.pumpAndSettle();

        final Finder svgPreviewBtn =
            find.byKey(const Key('export-svg-preview-button'));
        await tester.ensureVisible(svgPreviewBtn);
        await tester.pumpAndSettle();
        await tester.tap(svgPreviewBtn);
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('export-feedback-banner')), findsOneWidget);
      },
    );

    testWidgets(
      'works at mobile iPhone viewport (390x844)',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(390, 844);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final StudioController controller = StudioController();
        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: buildAuthenticatedGoogleAuth(),
            generateService: GenerateService(apiBaseUrl: ''),
            isWebOverride: false,
            googleIdTokenProvider: () async => 'verified-smoke-google-id-token',
          ),
        );

        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'creator@example.com',
        );
        await tester.pump();
        await _tapScrollableItem(
          tester,
          find.byKey(const Key('signin-continue-button')),
        );

        expect(controller.sessionMode, StudioSessionMode.authenticated);

        await _tapScrollableItem(
          tester,
          find.text('Creator Drop — 1:1 Launch'),
        );

        expect(find.byKey(const Key('editor-export-button')), findsOneWidget);
      },
    );
  });
}
