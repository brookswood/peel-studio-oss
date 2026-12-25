import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/main.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/state/studio_controller.dart';

class _RecordingAuthTransport implements AuthHttpTransport {
  _RecordingAuthTransport(this.response);

  final AuthHttpResponse response;
  int requestCount = 0;
  String? lastBody;

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    requestCount += 1;
    lastBody = body;
    return response;
  }
}

Future<void> _submitStandardEmail(WidgetTester tester) async {
  await tester.enterText(
    find.byKey(const Key('signin-username-field')),
    'creator@example.com',
  );
  await tester.pump();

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
  group('Google Sign-In empty client ID guard (all platforms)', () {
    testWidgets(
      'fails closed without invoking GoogleSignIn when client ID is empty or whitespace',
      (WidgetTester tester) async {
        for (final String emptyClientId in const <String>['', '   ', '\t\n']) {
          final StudioController controller = StudioController();
          final _RecordingAuthTransport transport = _RecordingAuthTransport(
            const AuthHttpResponse(statusCode: 500, body: '{}'),
          );
          final AuthService authService = AuthService(
            apiBaseUrl: 'https://api.peelstudio.example',
            transport: transport,
          );
          int invokerCalls = 0;

          await tester.pumpWidget(
            PeelStudioApp(
              key: ValueKey<String>('empty-guard-$emptyClientId'),
              controller: controller,
              authService: authService,
              googleClientIdOverride: emptyClientId,
              googleSignInInvoker: (String clientId) async {
                invokerCalls += 1;
                return 'should-never-be-called';
              },
            ),
          );

          await _submitStandardEmail(tester);

          expect(invokerCalls, 0);
          expect(transport.requestCount, 0);
          expect(controller.sessionMode, StudioSessionMode.signedOut);
          expect(find.byKey(const Key('signin-status-banner')), findsOneWidget);
          expect(find.text('Your Projects'), findsNothing);
        }
      },
    );

    testWidgets(
      'invokes GoogleSignIn normally and authenticates when client ID is configured',
      (WidgetTester tester) async {
        const String configuredClientId =
            'test-ios-client.apps.googleusercontent.com';
        final StudioController controller = StudioController();
        final _RecordingAuthTransport transport = _RecordingAuthTransport(
          AuthHttpResponse(
            statusCode: 200,
            body: jsonEncode(<String, Object?>{
              'access_token': 'google-token-ios-1',
              'token_type': 'bearer',
              'expires_at': '2026-12-25T00:00:00Z',
              'session': <String, Object?>{
                'user_id': 'google:ios-123',
                'tenant_id': 'tenant:ios-123',
                'role': 'beta_creator',
                'is_admin': false,
                'auth_provider': 'google',
                'display_name': 'Creator',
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

        int invokerCalls = 0;
        String? capturedClientId;

        await tester.pumpWidget(
          PeelStudioApp(
            controller: controller,
            authService: authService,
            googleClientIdOverride: '  $configuredClientId  ',
            googleSignInInvoker: (String clientId) async {
              invokerCalls += 1;
              capturedClientId = clientId;
              return 'verified-ios-google-id-token';
            },
          ),
        );

        await _submitStandardEmail(tester);

        expect(invokerCalls, 1);
        expect(capturedClientId, configuredClientId);
        expect(transport.requestCount, 1);
        expect(transport.lastBody, contains('verified-ios-google-id-token'));
        expect(controller.sessionMode, StudioSessionMode.authenticated);
        expect(controller.authSession?.email, 'creator@example.com');
        expect(find.text('Your Projects'), findsOneWidget);
      },
    );
  });
}
