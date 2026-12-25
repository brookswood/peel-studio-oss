import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';

class _RecordingTransport implements AuthHttpTransport {
  _RecordingTransport(this.responder);

  final AuthHttpResponse Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) responder;

  String? lastMethod;
  Uri? lastUri;
  Map<String, String>? lastHeaders;
  String? lastBody;

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    lastMethod = method;
    lastUri = uri;
    lastHeaders = headers;
    lastBody = body;
    return responder(method, uri, headers, body);
  }
}

void main() {
  group('AuthService', () {
    test('matches reserved review username strictly after trimming', () {
      expect(AuthService.isReservedReviewUsername('peel-review'), isTrue);
      expect(AuthService.isReservedReviewUsername('  peel-review  '), isTrue);
      expect(AuthService.isReservedReviewUsername('PEEL-REVIEW'), isFalse);
      expect(AuthService.isReservedReviewUsername('peel-review2'), isFalse);
      expect(
        AuthService.isReservedReviewUsername('creator@example.com'),
        isFalse,
      );
      expect(AuthService.isReservedReviewUsername(''), isFalse);
    });

    test('enforces HTTPS for remote URLs and allows localhost for local dev', () {
      expect(
        AuthService(apiBaseUrl: 'https://api.peelstudio.example').isConfigured,
        isTrue,
      );
      expect(
        AuthService(apiBaseUrl: 'http://localhost:8000').isConfigured,
        isTrue,
      );
      expect(
        AuthService(apiBaseUrl: 'http://127.0.0.1:8080').isConfigured,
        isTrue,
      );
      expect(
        AuthService(apiBaseUrl: 'http://api.peelstudio.example').isConfigured,
        isFalse,
      );
      expect(AuthService(apiBaseUrl: '').isConfigured, isFalse);
    });

    test('fails closed when API base URL is empty and omits raw jargon',
        () async {
      final AuthService service = AuthService(apiBaseUrl: '');
      expect(service.isConfigured, isFalse);

      final AuthResult reviewResult = await service.reviewLogin(
        username: 'peel-review',
        password: 'test-password',
      );
      expect(reviewResult.isAuthenticated, isFalse);
      expect(reviewResult.isBackendConfigured, isFalse);
      expect(reviewResult.message, isNot(contains('PEEL_API_BASE_URL')));
      expect(reviewResult.message, isNot(contains('/api/v1/')));
      expect(reviewResult.message, isNot(contains('peel-ai-backend')));
      expect(reviewResult.message.toLowerCase(), isNot(contains('local studio')));

      final AuthResult googleResult = await service.googleSignIn(
        idToken: 'sample-token',
      );
      expect(googleResult.isAuthenticated, isFalse);
      expect(googleResult.isBackendConfigured, isFalse);
      expect(googleResult.message, isNot(contains('PEEL_API_BASE_URL')));
      expect(googleResult.message, isNot(contains('/api/v1/')));
      expect(googleResult.message, isNot(contains('peel-ai-backend')));
      expect(googleResult.message.toLowerCase(), isNot(contains('local studio')));
    });

    test('auth error messages never reference Local Studio Mode', () async {
      final AuthService configured = AuthService(
        apiBaseUrl: 'https://api.peelstudio.example',
        transport: _RecordingTransport(
          (String method, Uri uri, Map<String, String> headers, String? body) =>
              const AuthHttpResponse(statusCode: 403, body: '{}'),
        ),
      );

      final AuthResult canceled = await configured.googleSignIn(idToken: null);
      expect(canceled.isAuthenticated, isFalse);
      expect(canceled.message.toLowerCase(), isNot(contains('local studio')));

      final AuthResult forbidden =
          await configured.googleSignIn(idToken: 'non-allowlisted-token');
      expect(forbidden.isAuthenticated, isFalse);
      expect(forbidden.failureKind, AuthFailureKind.forbidden);
      expect(forbidden.message.toLowerCase(), isNot(contains('local studio')));

      final AuthService serverErrorService = AuthService(
        apiBaseUrl: 'https://api.peelstudio.example',
        transport: _RecordingTransport(
          (String method, Uri uri, Map<String, String> headers, String? body) =>
              const AuthHttpResponse(statusCode: 503, body: '{}'),
        ),
      );
      final AuthResult serverErr =
          await serverErrorService.googleSignIn(idToken: 'valid-token');
      expect(serverErr.isAuthenticated, isFalse);
      expect(serverErr.failureKind, AuthFailureKind.transientNetwork);
      expect(serverErr.message.toLowerCase(), isNot(contains('local studio')));
    });

    test('(a) review login succeeds with FastAPI session payload and email: null',
        () async {
      final _RecordingTransport transport = _RecordingTransport(
        (String method, Uri uri, Map<String, String> headers, String? body) {
          return AuthHttpResponse(
            statusCode: 200,
            body: jsonEncode(<String, Object?>{
              'access_token': 'review-tok-abc123',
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
          );
        },
      );

      final AuthService service = AuthService(
        apiBaseUrl: 'https://api.peelstudio.example/',
        transport: transport,
      );
      final AuthResult result = await service.reviewLogin(
        username: '  peel-review  ',
        password: 'sample-review-pass',
      );

      expect(result.isAuthenticated, isTrue);
      expect(result.session, isNotNull);
      expect(result.session!.userId, 'demo-apple-review');
      expect(result.session!.tenantId, 'demo-apple-review');
      expect(result.session!.role, 'reviewer_demo');
      expect(result.session!.isAdmin, isFalse);
      expect(result.session!.authProvider, 'review_password');
      expect(result.session!.email, isNull);
      expect(result.session!.accessToken, 'review-tok-abc123');
      expect(result.session!.accountLabel, 'App Review Demo');
      expect(transport.lastMethod, 'POST');
      expect(
        transport.lastUri.toString(),
        'https://api.peelstudio.example/api/v1/auth/review-login',
      );
    });

    test('(b) Google login succeeds with FastAPI session payload and verified email',
        () async {
      final _RecordingTransport transport = _RecordingTransport(
        (String method, Uri uri, Map<String, String> headers, String? body) {
          return AuthHttpResponse(
            statusCode: 200,
            body: jsonEncode(<String, Object?>{
              'access_token': 'google-tok-xyz789',
              'token_type': 'bearer',
              'expires_at': '2026-12-25T00:00:00Z',
              'session': <String, Object?>{
                'user_id': 'google:sub-42',
                'tenant_id': 'tenant:sub-42',
                'role': 'beta_creator',
                'is_admin': false,
                'auth_provider': 'google',
                'display_name': 'Maya Creator',
                'email': 'creator@example.com',
                'expires_at': '2026-12-25T00:00:00Z',
              },
            }),
          );
        },
      );

      final AuthService service = AuthService(
        apiBaseUrl: 'https://api.peelstudio.example',
        transport: transport,
      );
      final AuthResult result = await service.googleSignIn(
        idToken: 'verified-google-id-token',
      );

      expect(result.isAuthenticated, isTrue);
      expect(result.session!.userId, 'google:sub-42');
      expect(result.session!.tenantId, 'tenant:sub-42');
      expect(result.session!.authProvider, 'google');
      expect(result.session!.email, 'creator@example.com');
      expect(result.session!.accessToken, 'google-tok-xyz789');
      expect(transport.lastMethod, 'POST');
      expect(
        transport.lastUri.toString(),
        'https://api.peelstudio.example/api/v1/auth/google',
      );
    });

    test('(c) rejects login response when access_token is missing or empty',
        () async {
      for (final String? badToken in <String?>[null, '', '   ']) {
        final _RecordingTransport transport = _RecordingTransport(
          (String method, Uri uri, Map<String, String> headers, String? body) {
            return AuthHttpResponse(
              statusCode: 200,
              body: jsonEncode(<String, Object?>{
                if (badToken != null) 'access_token': badToken,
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
            );
          },
        );

        final AuthService service = AuthService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );
        final AuthResult result = await service.reviewLogin(
          username: 'peel-review',
          password: 'sample-review-pass',
        );

        expect(result.isAuthenticated, isFalse);
        expect(result.session, isNull);
      }
    });

    test('fetches active session via GET /api/v1/auth/session', () async {
      final _RecordingTransport transport = _RecordingTransport(
        (String method, Uri uri, Map<String, String> headers, String? body) {
          return AuthHttpResponse(
            statusCode: 200,
            body: jsonEncode(<String, Object?>{
              'user_id': 'demo-apple-review',
              'tenant_id': 'demo-apple-review',
              'role': 'reviewer_demo',
              'is_admin': false,
              'auth_provider': 'review_password',
              'display_name': 'App Review Demo',
              'email': null,
              'expires_at': '2026-12-25T00:00:00Z',
            }),
          );
        },
      );

      final AuthService service = AuthService(
        apiBaseUrl: 'https://api.peelstudio.example',
        transport: transport,
      );
      final AuthResult result = await service.fetchSession(
        sessionToken: 'active-bearer-token',
      );

      expect(result.isAuthenticated, isTrue);
      expect(result.session!.userId, 'demo-apple-review');
      expect(result.session!.email, isNull);
      expect(result.session!.accessToken, 'active-bearer-token');
      expect(transport.lastMethod, 'GET');
      expect(
        transport.lastHeaders?['Authorization'],
        'Bearer active-bearer-token',
      );
    });
  });
}
