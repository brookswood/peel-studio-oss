import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_sign_in/google_sign_in.dart';
import 'package:peel_studio/main.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/state/studio_controller.dart';
import 'package:peel_studio/widgets/google_web_sign_in_button.dart';

class _FakeGoogleAuth extends Fake implements GoogleSignInAuthentication {
  _FakeGoogleAuth({this.idToken, this.accessToken});

  @override
  final String? idToken;

  @override
  final String? accessToken;
}

class _FakeGoogleAccount extends Fake implements GoogleSignInAccount {
  _FakeGoogleAccount({
    required this.email,
    required GoogleSignInAuthentication auth,
  }) : _auth = auth;

  @override
  final String email;

  final GoogleSignInAuthentication _auth;

  @override
  Future<GoogleSignInAuthentication> get authentication async => _auth;
}

class _RecordingAuthTransport implements AuthHttpTransport {
  _RecordingAuthTransport(this.response);

  final AuthHttpResponse response;
  int requestCount = 0;
  String? lastMethod;
  Uri? lastUri;
  String? lastBody;

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    requestCount += 1;
    lastMethod = method;
    lastUri = uri;
    lastBody = body;
    return response;
  }
}

Future<void> _tapContinue(WidgetTester tester) async {
  final Finder continueButton = find.byKey(const Key('signin-continue-button'));
  if (find.byType(Scrollable).evaluate().isNotEmpty) {
    await tester.scrollUntilVisible(
      continueButton,
      150.0,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
  }
  await tester.ensureVisible(continueButton);
  await tester.pumpAndSettle();
  await tester.tap(continueButton);
  await tester.pumpAndSettle();
}

void main() {
  group('Web Google Sign-In GIS renderButton & onCurrentUserChanged ID token flow',
      () {
    testWidgets(
      'submits real idToken from onCurrentUserChanged to POST /api/v1/auth/google and never sends accessToken',
      (WidgetTester tester) async {
        final StudioController controller = StudioController();
        final StreamController<GoogleSignInAccount?> userStream =
            StreamController<GoogleSignInAccount?>.broadcast();
        addTearDown(userStream.close);

        final _RecordingAuthTransport transport = _RecordingAuthTransport(
          AuthHttpResponse(
            statusCode: 200,
            body: jsonEncode(<String, Object?>{
              'access_token': 'peel-session-token-web-1',
              'token_type': 'bearer',
              'expires_at': '2026-12-25T00:00:00Z',
              'session': <String, Object?>{
                'user_id': 'google:web-42',
                'tenant_id': 'tenant:web-42',
                'role': 'beta_creator',
                'is_admin': false,
                'auth_provider': 'google',
                'display_name': 'Web Creator',
                'email': 'creator@example.com',
                'expires_at': '2026-12-25T00:00:00Z',
              },
            }),
          ),
        );
        final AuthService authService = AuthService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: authService,
            generateService: GenerateService(apiBaseUrl: ''),
            isWebOverride: true,
            googleClientIdOverride: 'web-client.apps.googleusercontent.com',
            webGoogleAccountStream: userStream.stream,
            webGoogleButtonBuilder: () => const SizedBox(
              key: Key('mock-gis-render-button'),
              height: 44,
              child: Text('Sign in with Google'),
            ),
          ),
        );

        // Password stays hidden for non-review usernames.
        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'creator@example.com',
        );
        await tester.pump();
        expect(find.byKey(const Key('signin-password-field')), findsNothing);

        // Continue activates the official Web GIS renderButton step.
        await _tapContinue(tester);
        expect(
          find.byKey(const Key('signin-web-google-button-container')),
          findsOneWidget,
        );
        expect(find.byKey(const Key('mock-gis-render-button')), findsOneWidget);
        expect(transport.requestCount, 0);

        // GIS fires onCurrentUserChanged with both idToken and accessToken.
        userStream.add(
          _FakeGoogleAccount(
            email: 'creator@example.com',
            auth: _FakeGoogleAuth(
              idToken: 'real-web-oidc-id-token-xyz',
              accessToken: 'oauth-access-token-must-never-be-sent',
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(transport.requestCount, 1);
        expect(transport.lastMethod, 'POST');
        expect(
          transport.lastUri.toString(),
          'https://api.peelstudio.example/api/v1/auth/google',
        );
        final Map<String, dynamic> sentBody =
            jsonDecode(transport.lastBody!) as Map<String, dynamic>;
        expect(sentBody['id_token'], 'real-web-oidc-id-token-xyz');
        expect(
          transport.lastBody,
          isNot(contains('oauth-access-token-must-never-be-sent')),
        );
        expect(controller.sessionMode, StudioSessionMode.authenticated);
        expect(controller.authSession?.email, 'creator@example.com');
        expect(find.text('Your Projects'), findsOneWidget);
      },
    );

    testWidgets(
      'fails closed when onCurrentUserChanged returns null/empty idToken (never falls back to accessToken)',
      (WidgetTester tester) async {
        for (final String? missingIdToken in const <String?>[null, '', '   ']) {
          final StudioController controller = StudioController();
          final StreamController<GoogleSignInAccount?> userStream =
              StreamController<GoogleSignInAccount?>.broadcast();
          addTearDown(userStream.close);

          final _RecordingAuthTransport transport = _RecordingAuthTransport(
            const AuthHttpResponse(statusCode: 200, body: '{}'),
          );
          final AuthService authService = AuthService(
            apiBaseUrl: 'https://api.peelstudio.example',
            transport: transport,
          );

          await tester.pumpWidget(
            PeelStudioApp(
              key: ValueKey<String>('missing-id-$missingIdToken'),
              controller: controller,
              authService: authService,
              isWebOverride: true,
              googleClientIdOverride: 'web-client.apps.googleusercontent.com',
              webGoogleAccountStream: userStream.stream,
              webGoogleButtonBuilder: () => const SizedBox(
                key: Key('mock-gis-render-button'),
                height: 44,
              ),
            ),
          );

          await tester.enterText(
            find.byKey(const Key('signin-username-field')),
            'creator@example.com',
          );
          await tester.pump();
          await _tapContinue(tester);

          userStream.add(
            _FakeGoogleAccount(
              email: 'creator@example.com',
              auth: _FakeGoogleAuth(
                idToken: missingIdToken,
                accessToken: 'non-empty-access-token-ignored',
              ),
            ),
          );
          await tester.pumpAndSettle();

          expect(transport.requestCount, 0);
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
      'preserves peel-review password invariants and guards empty client ID on Web',
      (WidgetTester tester) async {
        final StudioController controller = StudioController();
        final _RecordingAuthTransport transport = _RecordingAuthTransport(
          const AuthHttpResponse(statusCode: 500, body: '{}'),
        );
        final AuthService authService = AuthService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: authService,
            generateService: GenerateService(apiBaseUrl: ''),
            isWebOverride: true,
            googleClientIdOverride: '',
          ),
        );

        // Unconfigured client ID -> fails closed without showing GIS button.
        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'creator@example.com',
        );
        await tester.pump();
        await _tapContinue(tester);
        expect(
          find.byKey(const Key('signin-web-google-button-container')),
          findsNothing,
        );
        expect(find.byKey(const Key('signin-status-banner')), findsOneWidget);
        expect(transport.requestCount, 0);

        // Exact trimmed peel-review reveals password; switching away clears it.
        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'peel-review',
        );
        await tester.pump();
        expect(find.byKey(const Key('signin-password-field')), findsOneWidget);
        await tester.enterText(
          find.byKey(const Key('signin-password-field')),
          'temp-secret',
        );
        await tester.pump();

        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'other@example.com',
        );
        await tester.pump();
        expect(find.byKey(const Key('signin-password-field')), findsNothing);

        await tester.enterText(
          find.byKey(const Key('signin-username-field')),
          'peel-review',
        );
        await tester.pump();
        expect(
          tester
              .widget<TextField>(find.byKey(const Key('signin-password-field')))
              .controller
              ?.text,
          isEmpty,
        );
      },
    );

    testWidgets(
      'non-Web conditional stub builds cleanly with zero dart:html',
      (WidgetTester tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: buildGoogleWebSignInButton(minimumWidth: 280),
            ),
          ),
        );
        expect(find.byType(SizedBox), findsOneWidget);
      },
      skip: kIsWeb,
    );
  });
}
