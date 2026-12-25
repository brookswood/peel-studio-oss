import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/services/persisted_session_store.dart';
import 'package:peel_studio/services/session_manager.dart';
import 'package:peel_studio/services/session_storage.dart';
import 'package:peel_studio/state/studio_controller.dart';

const String _testApiBaseUrl = 'https://api.peelstudio.example';
const String _testGoogleClientId = 'test-google-client-id.apps.googleusercontent.com';

class _FakeClock {
  _FakeClock(DateTime initialUtc) : _currentUtc = initialUtc.toUtc();

  DateTime _currentUtc;

  DateTime now() => _currentUtc;

  void advance(Duration delta) {
    _currentUtc = _currentUtc.add(delta);
  }
}

class _FakeGoogleSilentAuthAdapter implements GoogleSilentAuthAdapter {
  _FakeGoogleSilentAuthAdapter({
    Future<GoogleSilentAuthResult> Function(bool forceRefresh)? onRequest,
    Future<void> Function()? onSignOut,
  })  : _onRequest = onRequest,
        _onSignOut = onSignOut;

  final Future<GoogleSilentAuthResult> Function(bool forceRefresh)? _onRequest;
  final Future<void> Function()? _onSignOut;

  int requestCount = 0;
  final List<bool> forceRefreshCalls = <bool>[];
  int signOutCount = 0;

  @override
  Future<GoogleSilentAuthResult> requestSilentIdToken({
    required bool forceRefresh,
  }) async {
    requestCount++;
    forceRefreshCalls.add(forceRefresh);
    final Future<GoogleSilentAuthResult> Function(bool)? handler = _onRequest;
    if (handler != null) {
      return handler(forceRefresh);
    }
    return const GoogleSilentAuthResult.noAccount();
  }

  @override
  Future<void> signOutBestEffort() async {
    signOutCount++;
    final Future<void> Function()? handler = _onSignOut;
    if (handler != null) {
      await handler();
    }
  }
}

class _FakeTransport implements AuthHttpTransport {
  _FakeTransport(this._handler);

  final Future<AuthHttpResponse> Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) _handler;

  final List<String> recordedRequests = <String>[];

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) {
    recordedRequests.add('$method ${uri.path}');
    return _handler(method, uri, headers, body);
  }
}

AuthSession _googleSession({
  String userId = 'google:creator-1',
  String tenantId = 'tenant:creator-1',
  String email = 'creator-1@example.com',
  String token = 'session-tok-1',
  required DateTime expiresAtUtc,
}) {
  return AuthSession(
    userId: userId,
    tenantId: tenantId,
    role: 'beta_creator',
    isAdmin: false,
    authProvider: 'google',
    displayName: 'Studio Creator',
    email: email,
    accessToken: token,
    expiresAt: expiresAtUtc.toUtc().toIso8601String(),
  );
}

AuthSession _reviewerSession({required DateTime expiresAtUtc}) {
  return AuthSession(
    userId: 'demo-apple-review',
    tenantId: 'demo-apple-review',
    role: 'reviewer_demo',
    isAdmin: false,
    authProvider: 'review_password',
    displayName: 'App Review Demo',
    email: null,
    accessToken: 'review-tok-1',
    expiresAt: expiresAtUtc.toUtc().toIso8601String(),
  );
}

AuthHttpResponse _authSuccessResponse(AuthSession session) {
  return AuthHttpResponse(
    statusCode: 200,
    body: jsonEncode(<String, Object?>{
      'access_token': session.accessToken,
      'token_type': 'bearer',
      'expires_at': session.expiresAt,
      'session': <String, Object?>{
        'user_id': session.userId,
        'tenant_id': session.tenantId,
        'role': session.role,
        'is_admin': session.isAdmin,
        'auth_provider': session.authProvider,
        'display_name': session.displayName,
        'email': session.email,
        'expires_at': session.expiresAt,
      },
    }),
  );
}

AuthHttpResponse _quotaSuccessResponse({
  int dailyUsed = 3,
  int dailyRemaining = 12,
  int monthlyUsed = 14,
  int monthlyRemaining = 86,
}) {
  return AuthHttpResponse(
    statusCode: 200,
    body: jsonEncode(<String, Object?>{
      'daily_limit': 15,
      'daily_used': dailyUsed,
      'daily_remaining': dailyRemaining,
      'reset_at': '2026-12-26T00:00:00Z',
      'monthly_global_cap': 100,
      'monthly_global_used': monthlyUsed,
      'monthly_remaining': monthlyRemaining,
      'unit_price_configured': true,
      'generation_enabled': true,
      'fail_closed_reason': null,
    }),
  );
}

AuthHttpResponse _jobsListResponse({required String jobId}) {
  return AuthHttpResponse(
    statusCode: 200,
    body: jsonEncode(<String, Object?>{
      'jobs': <Map<String, Object?>>[
        <String, Object?>{
          'job_id': jobId,
          'status': 'running',
          'idempotency_key': 'idem-key-1',
          'mode': 'svg_layering',
          'aspect_ratio': '1:1',
          'prompt_preview': 'Layered sunset poster',
          'has_upload': false,
          'created_at': '2026-12-24T10:00:00Z',
          'updated_at': '2026-12-24T10:00:05Z',
        },
      ],
    }),
  );
}

void main() {
  group('SessionManager & StudioController Build 1.0 (10)', () {
    test('unconfigured backend settles immediately to signedOut with zero delay',
        () async {
      final _FakeClock clock = _FakeClock(DateTime.utc(2026, 12, 24, 12, 0));
      final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
      final PersistedSessionStore store = PersistedSessionStore(
        store: kv,
        apiBaseUrl: '',
        googleClientId: '',
        now: clock.now,
      );
      final _FakeGoogleSilentAuthAdapter google =
          _FakeGoogleSilentAuthAdapter();
      final StudioController controller = StudioController();
      final AuthService authService = AuthService(apiBaseUrl: '');
      final SessionManager manager = SessionManager(
        controller: controller,
        authService: authService,
        store: store,
        googleAdapter: google,
        isWeb: false,
        now: clock.now,
        enablePeriodicTimer: false,
      );

      expect(manager.bootstrapState, SessionBootstrapState.signedOut);
      final SessionBootstrapState state = await manager.restoreSession();
      expect(state, SessionBootstrapState.signedOut);
      expect(google.requestCount, 0);

      manager.dispose();
      controller.dispose();
    });

    test(
        '(1) cold re-create after app update restores valid 24h session via fetchSession without sign-in',
        () async {
      final _FakeClock clock = _FakeClock(DateTime.utc(2026, 12, 24, 12, 0));
      final InMemorySessionKeyValueStore sharedKv =
          InMemorySessionKeyValueStore();
      final AuthSession initial = _googleSession(
        token: 'tok-v1',
        expiresAtUtc: clock.now().add(const Duration(hours: 24)),
      );

      // First app run: interactive sign-in persists session.
      final PersistedSessionStore store1 = PersistedSessionStore(
        store: sharedKv,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );
      final StudioController controller1 = StudioController();
      final _FakeTransport transport = _FakeTransport(
        (String method, Uri uri, Map<String, String> headers, String? body) async {
          if (method == 'GET' && uri.path == '/api/v1/auth/session') {
            return _authSuccessResponse(initial);
          }
          return const AuthHttpResponse(statusCode: 404, body: '{}');
        },
      );
      final AuthService authService = AuthService(
        apiBaseUrl: _testApiBaseUrl,
        transport: transport,
      );
      final _FakeGoogleSilentAuthAdapter google =
          _FakeGoogleSilentAuthAdapter();
      final SessionManager manager1 = SessionManager(
        controller: controller1,
        authService: authService,
        store: store1,
        googleAdapter: google,
        isWeb: false,
        now: clock.now,
        enablePeriodicTimer: false,
      );

      controller1.setAuthenticatedSession(initial);
      await manager1.onInteractiveSignInSucceeded(initial);
      manager1.dispose();
      controller1.dispose();

      // Simulated app update / cold restart 6 hours later with same KV store.
      clock.advance(const Duration(hours: 6));
      final PersistedSessionStore store2 = PersistedSessionStore(
        store: sharedKv,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );
      final StudioController controller2 = StudioController();
      final SessionManager manager2 = SessionManager(
        controller: controller2,
        authService: authService,
        store: store2,
        googleAdapter: google,
        isWeb: false,
        now: clock.now,
        enablePeriodicTimer: false,
      );

      final SessionBootstrapState restored = await manager2.restoreSession();
      expect(restored, SessionBootstrapState.authenticated);
      expect(controller2.isGoogleBetaSession, isTrue);
      expect(controller2.authSession?.userId, initial.userId);
      expect(controller2.authSession?.accessToken, 'tok-v1');
      expect(
        transport.recordedRequests,
        contains('GET /api/v1/auth/session'),
      );
      expect(google.requestCount, 0);

      manager2.dispose();
      controller2.dispose();
    });

    test(
        '(2) expired 24h session silently renews at 24h, 30d, and 89d via sliding TTL; 91d inactivity expires cleanly',
        () async {
      final _FakeClock clock = _FakeClock(DateTime.utc(2026, 1, 1, 0, 0));
      final InMemorySessionKeyValueStore sharedKv =
          InMemorySessionKeyValueStore();
      int tokenCounter = 1;

      AuthSession makeCurrentSession() => _googleSession(
            token: 'tok-$tokenCounter',
            expiresAtUtc: clock.now().add(const Duration(hours: 24)),
          );

      final _FakeTransport transport = _FakeTransport(
        (String method, Uri uri, Map<String, String> headers, String? body) async {
          if (method == 'POST' && uri.path == '/api/v1/auth/google') {
            tokenCounter++;
            return _authSuccessResponse(makeCurrentSession());
          }
          return const AuthHttpResponse(statusCode: 401, body: '{}');
        },
      );
      final AuthService authService = AuthService(
        apiBaseUrl: _testApiBaseUrl,
        transport: transport,
      );
      final _FakeGoogleSilentAuthAdapter google = _FakeGoogleSilentAuthAdapter(
        onRequest: (bool forceRefresh) async =>
            GoogleSilentAuthResult.token('google-id-token-$tokenCounter'),
      );

      // Initial sign-in on day 0.
      final PersistedSessionStore store0 = PersistedSessionStore(
        store: sharedKv,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );
      final StudioController c0 = StudioController();
      final SessionManager m0 = SessionManager(
        controller: c0,
        authService: authService,
        store: store0,
        googleAdapter: google,
        isWeb: false,
        now: clock.now,
        enablePeriodicTimer: false,
      );
      final AuthSession day0Session = makeCurrentSession();
      c0.setAuthenticatedSession(day0Session);
      await m0.onInteractiveSignInSucceeded(day0Session);
      m0.dispose();
      c0.dispose();

      // Helper to cold-start restore after advancing by [delta].
      Future<SessionBootstrapState> coldStartAfter(Duration delta) async {
        clock.advance(delta);
        final PersistedSessionStore store = PersistedSessionStore(
          store: sharedKv,
          apiBaseUrl: _testApiBaseUrl,
          googleClientId: _testGoogleClientId,
          now: clock.now,
        );
        final StudioController controller = StudioController();
        final SessionManager manager = SessionManager(
          controller: controller,
          authService: authService,
          store: store,
          googleAdapter: google,
          isWeb: false,
          now: clock.now,
          enablePeriodicTimer: false,
        );
        final SessionBootstrapState result = await manager.restoreSession();
        if (result == SessionBootstrapState.authenticated) {
          expect(controller.authSession?.accessToken, 'tok-$tokenCounter');
        }
        manager.dispose();
        controller.dispose();
        return result;
      }

      // 24 hours later -> expired 24h bearer token silently renewed.
      expect(
        await coldStartAfter(const Duration(hours: 24, minutes: 5)),
        SessionBootstrapState.authenticated,
      );
      expect(google.forceRefreshCalls.last, isTrue);

      // 30 days after last verify -> still within 90d sliding window -> renewed.
      expect(
        await coldStartAfter(const Duration(days: 30)),
        SessionBootstrapState.authenticated,
      );

      // 89 days after last verify -> still within 90d sliding window -> renewed.
      expect(
        await coldStartAfter(const Duration(days: 89)),
        SessionBootstrapState.authenticated,
      );

      // 91 days of inactivity -> exceeds 90d TTL -> expires cleanly to signedOut.
      final int googleCallsBeforeExpiry = google.requestCount;
      expect(
        await coldStartAfter(const Duration(days: 91)),
        SessionBootstrapState.signedOut,
      );
      expect(google.requestCount, googleCallsBeforeExpiry);
    });

    test(
        '(3) wrong-account or cross-tenant mismatch on silent Google renewal is rejected and cleared',
        () async {
      final _FakeClock clock = _FakeClock(DateTime.utc(2026, 12, 24, 0, 0));
      final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
      final PersistedSessionStore store = PersistedSessionStore(
        store: kv,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );

      // Persist User A with already-expired token.
      await store.saveVerifiedSession(
        _googleSession(
          userId: 'google:user-a',
          tenantId: 'tenant:user-a',
          email: 'user-a@example.com',
          token: 'expired-a',
          expiresAtUtc: clock.now().subtract(const Duration(hours: 1)),
        ),
      );

      // Silent Google renewal returns User B / Tenant B.
      final _FakeTransport transport = _FakeTransport(
        (String method, Uri uri, Map<String, String> headers, String? body) async {
          if (method == 'POST' && uri.path == '/api/v1/auth/google') {
            return _authSuccessResponse(
              _googleSession(
                userId: 'google:user-b',
                tenantId: 'tenant:user-b',
                email: 'user-b@example.com',
                token: 'fresh-b',
                expiresAtUtc: clock.now().add(const Duration(hours: 24)),
              ),
            );
          }
          return const AuthHttpResponse(statusCode: 404, body: '{}');
        },
      );
      final _FakeGoogleSilentAuthAdapter google = _FakeGoogleSilentAuthAdapter(
        onRequest: (bool forceRefresh) async =>
            const GoogleSilentAuthResult.token('google-id-user-b'),
      );
      final StudioController controller = StudioController();
      final SessionManager manager = SessionManager(
        controller: controller,
        authService: AuthService(
          apiBaseUrl: _testApiBaseUrl,
          transport: transport,
        ),
        store: store,
        googleAdapter: google,
        isWeb: false,
        now: clock.now,
        enablePeriodicTimer: false,
      );

      final SessionBootstrapState state = await manager.restoreSession();
      expect(state, SessionBootstrapState.signedOut);
      expect(controller.sessionMode, StudioSessionMode.signedOut);
      expect(controller.authSession, isNull);
      expect(manager.statusMessage, contains('Google account changed'));
      expect((await store.readSession()).status, SessionStoreReadStatus.empty);

      manager.dispose();
      controller.dispose();
    });

    test(
        '(4) unexpired 401/403 on fetchSession NEVER silently reauthorizes; expired 401 after fresh Google ID clears storage',
        () async {
      final _FakeClock clock = _FakeClock(DateTime.utc(2026, 12, 24, 0, 0));

      // Case 4a: Unexpired 403 on fetchSession immediately clears storage without silent renewal.
      final InMemorySessionKeyValueStore kv403 = InMemorySessionKeyValueStore();
      final PersistedSessionStore store403 = PersistedSessionStore(
        store: kv403,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );
      await store403.saveVerifiedSession(
        _googleSession(
          token: 'tok-403',
          expiresAtUtc: clock.now().add(const Duration(hours: 12)),
        ),
      );
      final _FakeGoogleSilentAuthAdapter google403 =
          _FakeGoogleSilentAuthAdapter(
        onRequest: (bool forceRefresh) async =>
            const GoogleSilentAuthResult.token('must-not-be-used'),
      );
      final StudioController controller403 = StudioController();
      final SessionManager manager403 = SessionManager(
        controller: controller403,
        authService: AuthService(
          apiBaseUrl: _testApiBaseUrl,
          transport: _FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async =>
                const AuthHttpResponse(statusCode: 403, body: '{}'),
          ),
        ),
        store: store403,
        googleAdapter: google403,
        isWeb: false,
        now: clock.now,
        enablePeriodicTimer: false,
      );

      expect(
        await manager403.restoreSession(),
        SessionBootstrapState.signedOut,
      );
      expect(google403.requestCount, 0);
      expect(
        (await store403.readSession()).status,
        SessionStoreReadStatus.empty,
      );
      expect(await store403.readMigrationAttempted(), isTrue);
      manager403.dispose();
      controller403.dispose();

      // Case 4b: Unexpired 401 on fetchSession is genuine server-side revocation —
      // MUST NOT call requestSilentIdToken or /api/v1/auth/google!
      final InMemorySessionKeyValueStore kv401Unexpired =
          InMemorySessionKeyValueStore();
      final PersistedSessionStore store401Unexpired = PersistedSessionStore(
        store: kv401Unexpired,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );
      await store401Unexpired.saveVerifiedSession(
        _googleSession(
          token: 'tok-401-unexpired',
          expiresAtUtc: clock.now().add(const Duration(hours: 12)),
        ),
      );
      final _FakeGoogleSilentAuthAdapter google401Unexpired =
          _FakeGoogleSilentAuthAdapter(
        onRequest: (bool forceRefresh) async =>
            const GoogleSilentAuthResult.token('must-not-be-used'),
      );
      final _FakeTransport transport401Unexpired = _FakeTransport(
        (String m, Uri u, Map<String, String> h, String? b) async =>
            const AuthHttpResponse(statusCode: 401, body: '{}'),
      );
      final StudioController controller401Unexpired = StudioController();
      final SessionManager manager401Unexpired = SessionManager(
        controller: controller401Unexpired,
        authService: AuthService(
          apiBaseUrl: _testApiBaseUrl,
          transport: transport401Unexpired,
        ),
        store: store401Unexpired,
        googleAdapter: google401Unexpired,
        isWeb: false,
        now: clock.now,
        enablePeriodicTimer: false,
      );

      expect(
        await manager401Unexpired.restoreSession(),
        SessionBootstrapState.signedOut,
      );
      expect(google401Unexpired.requestCount, 0);
      expect(
        transport401Unexpired.recordedRequests,
        isNot(contains('POST /api/v1/auth/google')),
      );
      expect(
        (await store401Unexpired.readSession()).status,
        SessionStoreReadStatus.empty,
      );
      expect(await store401Unexpired.readMigrationAttempted(), isTrue);
      manager401Unexpired.dispose();
      controller401Unexpired.dispose();

      // Case 4c: Expired token -> tries silent Google renewal -> 401 -> clears storage.
      final InMemorySessionKeyValueStore kv401Expired =
          InMemorySessionKeyValueStore();
      final PersistedSessionStore store401Expired = PersistedSessionStore(
        store: kv401Expired,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );
      await store401Expired.saveVerifiedSession(
        _googleSession(
          token: 'tok-401-expired',
          expiresAtUtc: clock.now().subtract(const Duration(minutes: 5)),
        ),
      );
      final _FakeGoogleSilentAuthAdapter google401Expired =
          _FakeGoogleSilentAuthAdapter(
        onRequest: (bool forceRefresh) async =>
            const GoogleSilentAuthResult.token('fresh-but-revoked-id-token'),
      );
      final StudioController controller401Expired = StudioController();
      final SessionManager manager401Expired = SessionManager(
        controller: controller401Expired,
        authService: AuthService(
          apiBaseUrl: _testApiBaseUrl,
          transport: _FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async =>
                const AuthHttpResponse(statusCode: 401, body: '{}'),
          ),
        ),
        store: store401Expired,
        googleAdapter: google401Expired,
        isWeb: false,
        now: clock.now,
        enablePeriodicTimer: false,
      );

      expect(
        await manager401Expired.restoreSession(),
        SessionBootstrapState.signedOut,
      );
      expect(google401Expired.requestCount, 1);
      expect(
        (await store401Expired.readSession()).status,
        SessionStoreReadStatus.empty,
      );
      expect(await store401Expired.readMigrationAttempted(), isTrue);
      manager401Expired.dispose();
      controller401Expired.dispose();
    });

    test(
        '(5) cold-start transient offline (locked Keychain / 5xx / network) retains session and auto-recovers on onAppResumed()',
        () async {
      final _FakeClock clock = _FakeClock(DateTime.utc(2026, 12, 24, 0, 0));
      final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
      final PersistedSessionStore store = PersistedSessionStore(
        store: kv,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );
      final AuthSession saved = _googleSession(
        token: 'tok-offline',
        expiresAtUtc: clock.now().add(const Duration(hours: 12)),
      );
      await store.saveVerifiedSession(saved);

      bool backendOnline = false;
      final _FakeTransport transport = _FakeTransport(
        (String method, Uri uri, Map<String, String> headers, String? body) async {
          if (!backendOnline) {
            return const AuthHttpResponse(statusCode: 503, body: 'offline');
          }
          return _authSuccessResponse(saved);
        },
      );
      final StudioController controller = StudioController();
      final SessionManager manager = SessionManager(
        controller: controller,
        authService: AuthService(
          apiBaseUrl: _testApiBaseUrl,
          transport: transport,
        ),
        store: store,
        googleAdapter: _FakeGoogleSilentAuthAdapter(),
        isWeb: false,
        now: clock.now,
        enablePeriodicTimer: false,
      );

      // 5a: Locked Keychain on cold start -> transientOfflineError, storage retained.
      kv.simulateTransientError = true;
      expect(
        await manager.restoreSession(),
        SessionBootstrapState.transientOfflineError,
      );
      kv.simulateTransientError = false;
      expect((await store.readSession()).status, SessionStoreReadStatus.found);

      // 5b: Backend 503 on cold start -> transientOfflineError, storage retained.
      expect(
        await manager.restoreSession(),
        SessionBootstrapState.transientOfflineError,
      );
      expect((await store.readSession()).status, SessionStoreReadStatus.found);
      expect(controller.sessionMode, StudioSessionMode.signedOut);

      // 5c: Network returns -> onAppResumed() auto-recovers seamlessly!
      backendOnline = true;
      final bool recovered = await manager.onAppResumed();
      expect(recovered, isTrue);
      expect(manager.bootstrapState, SessionBootstrapState.authenticated);
      expect(controller.isGoogleBetaSession, isTrue);
      expect(controller.authSession?.accessToken, 'tok-offline');

      manager.dispose();
      controller.dispose();
    });

    test(
        '(6) active-session same-user refresh preserves project, edits, undo stack, running jobs, and quota with ZERO AI calls',
        () async {
      final _FakeClock clock = _FakeClock(DateTime.utc(2026, 12, 24, 0, 0));
      final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
      final PersistedSessionStore store = PersistedSessionStore(
        store: kv,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );

      final AuthSession initial = _googleSession(
        token: 'tok-initial',
        expiresAtUtc: clock.now().add(const Duration(hours: 24)),
      );

      int generateCalls = 0;
      final _FakeTransport transport = _FakeTransport(
        (String method, Uri uri, Map<String, String> headers, String? body) async {
          if (uri.path == '/api/v1/quota/status') {
            return _quotaSuccessResponse();
          }
          if (uri.path == '/api/v1/generate/jobs') {
            return _jobsListResponse(jobId: 'job-active-1');
          }
          if (uri.path == '/api/v1/generate') {
            generateCalls++;
            return const AuthHttpResponse(statusCode: 500, body: '{}');
          }
          if (method == 'POST' && uri.path == '/api/v1/auth/google') {
            return _authSuccessResponse(
              _googleSession(
                token: 'tok-rotated',
                expiresAtUtc: clock.now().add(const Duration(hours: 24)),
              ),
            );
          }
          return const AuthHttpResponse(statusCode: 404, body: '{}');
        },
      );

      final AuthService authService = AuthService(
        apiBaseUrl: _testApiBaseUrl,
        transport: transport,
      );
      final GenerateService generateService = GenerateService(
        apiBaseUrl: _testApiBaseUrl,
        transport: transport,
      );
      final StudioController controller = StudioController();
      final SessionManager manager = SessionManager(
        controller: controller,
        authService: authService,
        store: store,
        googleAdapter: _FakeGoogleSilentAuthAdapter(
          onRequest: (bool forceRefresh) async =>
              const GoogleSilentAuthResult.token('fresh-google-id'),
        ),
        isWeb: false,
        now: clock.now,
        enablePeriodicTimer: false,
      );

      // Sign in, sync quota & running jobs, open a project, make an edit (populates undo stack).
      controller.setAuthenticatedSession(initial);
      await manager.onInteractiveSignInSucceeded(initial);
      await controller.syncQuotaStatus(generateService);
      await controller.syncBackgroundJobs(generateService);

      final String projectId = controller.projects.first.id;
      controller.openProject(projectId);
      final int initialLayerCount = controller.activeProject!.layers.length;
      controller.addTextLayer(text: 'Unsaved headline draft');
      expect(controller.canUndo, isTrue);
      expect(controller.activeProject!.layers.length, initialLayerCount + 1);
      expect(controller.hasActiveBackgroundJobs, isTrue);
      expect(controller.quotaSnapshot?.dailyRemaining, 12);

      // Advance clock into near-expiry window (23h50m -> 10m left < 15m lead time).
      clock.advance(const Duration(hours: 23, minutes: 50));
      final int requestsBeforeRefresh = transport.recordedRequests.length;

      final bool ready = await manager.onAppResumed();
      expect(ready, isTrue);
      expect(controller.authSession?.accessToken, 'tok-rotated');

      // Verify ALL studio state is 100% preserved!
      expect(controller.activeProject?.id, projectId);
      expect(controller.activeProject?.layers.length, initialLayerCount + 1);
      expect(controller.canUndo, isTrue);
      expect(controller.hasActiveBackgroundJobs, isTrue);
      expect(controller.backgroundJobs.first.jobId, 'job-active-1');
      expect(controller.quotaSnapshot?.dailyRemaining, 12);

      // Verify ZERO AI/credit calls were triggered by silent renewal!
      expect(generateCalls, 0);
      final List<String> refreshRequests =
          transport.recordedRequests.sublist(requestsBeforeRefresh);
      expect(refreshRequests, <String>['POST /api/v1/auth/google']);

      // Verify negative guards on updateSameUserRefreshedSession.
      expect(
        controller.updateSameUserRefreshedSession(
          _googleSession(
            userId: 'google:other-user',
            token: 'tok-wrong',
            expiresAtUtc: clock.now().add(const Duration(hours: 24)),
          ),
        ),
        isFalse,
      );
      expect(
        controller.updateSameUserRefreshedSession(
          _reviewerSession(
            expiresAtUtc: clock.now().add(const Duration(hours: 24)),
          ),
        ),
        isFalse,
      );

      manager.dispose();
      controller.dispose();
    });

    test(
        '(7) sign-out race while refresh is in flight discards stale response and blocks silent re-entry even if Google signOut throws',
        () async {
      final _FakeClock clock = _FakeClock(DateTime.utc(2026, 12, 24, 0, 0));
      final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
      final PersistedSessionStore store = PersistedSessionStore(
        store: kv,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );

      final Completer<AuthHttpResponse> slowGoogleExchange =
          Completer<AuthHttpResponse>();
      final _FakeTransport transport = _FakeTransport(
        (String method, Uri uri, Map<String, String> headers, String? body) async {
          if (method == 'POST' && uri.path == '/api/v1/auth/google') {
            return slowGoogleExchange.future;
          }
          return const AuthHttpResponse(statusCode: 200, body: '{}');
        },
      );

      final _FakeGoogleSilentAuthAdapter google = _FakeGoogleSilentAuthAdapter(
        onRequest: (bool forceRefresh) async =>
            const GoogleSilentAuthResult.token('google-id-in-flight'),
        onSignOut: () async {
          throw StateError('Simulated Google SDK signOut failure');
        },
      );

      final StudioController controller = StudioController();
      final SessionManager manager = SessionManager(
        controller: controller,
        authService: AuthService(
          apiBaseUrl: _testApiBaseUrl,
          transport: transport,
        ),
        store: store,
        googleAdapter: google,
        isWeb: false,
        now: clock.now,
        enablePeriodicTimer: false,
      );

      final AuthSession initial = _googleSession(
        token: 'tok-before-signout',
        expiresAtUtc: clock.now().add(const Duration(hours: 24)),
      );
      controller.setAuthenticatedSession(initial);
      await manager.onInteractiveSignInSucceeded(initial);

      // Advance clock so onAppResumed() triggers silent Google exchange.
      clock.advance(const Duration(hours: 23, minutes: 55));
      final Future<bool> inFlightRefresh = manager.onAppResumed();

      // User taps Sign Out while /api/v1/auth/google is still in flight!
      await manager.signOut();
      expect(manager.bootstrapState, SessionBootstrapState.signedOut);
      expect(controller.sessionMode, StudioSessionMode.signedOut);
      expect(await store.readExplicitlySignedOut(), isTrue);

      // Now the stale /api/v1/auth/google response arrives late.
      slowGoogleExchange.complete(
        _authSuccessResponse(
          _googleSession(
            token: 'tok-stale-should-be-discarded',
            expiresAtUtc: clock.now().add(const Duration(hours: 24)),
          ),
        ),
      );

      final bool refreshOutcome = await inFlightRefresh;
      expect(refreshOutcome, isFalse);
      expect(manager.bootstrapState, SessionBootstrapState.signedOut);
      expect(controller.sessionMode, StudioSessionMode.signedOut);
      expect(controller.authSession, isNull);

      // Cold restart after explicit sign-out NEVER silently re-enters even though Google adapter still has a token.
      final int googleCountAfterSignOut = google.requestCount;
      final SessionBootstrapState afterRestart = await manager.restoreSession();
      expect(afterRestart, SessionBootstrapState.signedOut);
      expect(google.requestCount, googleCountAfterSignOut);

      manager.dispose();
      controller.dispose();
    });

    test(
        '(8) iOS Build 9 one-time migration via signInSilently works when empty & not logged out, blocked after explicit logout, NEVER called on Web',
        () async {
      final _FakeClock clock = _FakeClock(DateTime.utc(2026, 12, 24, 0, 0));
      final String migratedToken = <String>['tok', 'migrated', 'b9'].join('-');
      final AuthSession migrated = _googleSession(
        token: migratedToken,
        expiresAtUtc: clock.now().add(const Duration(hours: 24)),
      );
      final _FakeTransport transport = _FakeTransport(
        (String method, Uri uri, Map<String, String> headers, String? body) async {
          if (method == 'POST' && uri.path == '/api/v1/auth/google') {
            return _authSuccessResponse(migrated);
          }
          return const AuthHttpResponse(statusCode: 404, body: '{}');
        },
      );
      final AuthService authService = AuthService(
        apiBaseUrl: _testApiBaseUrl,
        transport: transport,
      );

      // 8a: Native iOS with empty store & no logout flag -> migrates via signInSilently(forceRefresh: false).
      final InMemorySessionKeyValueStore iosKv = InMemorySessionKeyValueStore();
      final PersistedSessionStore iosStore = PersistedSessionStore(
        store: iosKv,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );
      final _FakeGoogleSilentAuthAdapter iosGoogle =
          _FakeGoogleSilentAuthAdapter(
        onRequest: (bool forceRefresh) async =>
            const GoogleSilentAuthResult.token('b9-ios-id-token'),
      );
      final StudioController iosController = StudioController();
      final SessionManager iosManager = SessionManager(
        controller: iosController,
        authService: authService,
        store: iosStore,
        googleAdapter: iosGoogle,
        isWeb: false,
        now: clock.now,
        enablePeriodicTimer: false,
      );

      expect(
        await iosManager.restoreSession(),
        SessionBootstrapState.authenticated,
      );
      expect(iosGoogle.requestCount, 1);
      expect(iosGoogle.forceRefreshCalls, <bool>[false]);
      expect(iosController.authSession?.accessToken, migratedToken);
      expect((await iosStore.readSession()).status, SessionStoreReadStatus.found);

      // 8b: After explicit logout, silent migration is strictly blocked.
      await iosManager.signOut();
      expect(
        await iosManager.restoreSession(),
        SessionBootstrapState.signedOut,
      );
      expect(iosGoogle.requestCount, 1);
      iosManager.dispose();
      iosController.dispose();

      // 8c: Web (isWeb: true) NEVER calls signInSilently when empty (no One Tap popup).
      final InMemorySessionKeyValueStore webKv = InMemorySessionKeyValueStore();
      final PersistedSessionStore webStore = PersistedSessionStore(
        store: webKv,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );
      final _FakeGoogleSilentAuthAdapter webGoogle =
          _FakeGoogleSilentAuthAdapter(
        onRequest: (bool forceRefresh) async =>
            const GoogleSilentAuthResult.token('should-never-be-requested'),
      );
      final StudioController webController = StudioController();
      final SessionManager webManager = SessionManager(
        controller: webController,
        authService: authService,
        store: webStore,
        googleAdapter: webGoogle,
        isWeb: true,
        now: clock.now,
        enablePeriodicTimer: false,
      );

      expect(
        await webManager.restoreSession(),
        SessionBootstrapState.signedOut,
      );
      expect(webGoogle.requestCount, 0);
      webManager.dispose();
      webController.dispose();
    });

    test('(9) never persists reviewer_demo sessions', () async {
      final _FakeClock clock = _FakeClock(DateTime.utc(2026, 12, 24, 0, 0));
      final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
      final PersistedSessionStore store = PersistedSessionStore(
        store: kv,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );
      final StudioController controller = StudioController();
      final SessionManager manager = SessionManager(
        controller: controller,
        authService: AuthService(
          apiBaseUrl: _testApiBaseUrl,
          transport: _FakeTransport(
            (String m, Uri u, Map<String, String> h, String? b) async =>
                const AuthHttpResponse(statusCode: 200, body: '{}'),
          ),
        ),
        store: store,
        googleAdapter: _FakeGoogleSilentAuthAdapter(),
        isWeb: false,
        now: clock.now,
        enablePeriodicTimer: false,
      );

      // Reviewer demo sign-in must NOT write a session record to persistent store
      // (only marks the one-time Build 9 migration tombstone).
      final AuthSession reviewer = _reviewerSession(
        expiresAtUtc: clock.now().add(const Duration(hours: 24)),
      );
      controller.setAuthenticatedSession(reviewer);
      await manager.onInteractiveSignInSucceeded(reviewer);
      expect(kv.debugSnapshot.containsKey(store.sessionKey), isFalse);
      expect(await store.readMigrationAttempted(), isTrue);
      expect((await store.readSession()).status, SessionStoreReadStatus.empty);

      manager.dispose();
      controller.dispose();
    });

    test(
        '(10) concurrent onAppResumed() and near-expiry timer refresh coalesce into a single /auth/google call',
        () async {
      final _FakeClock clock = _FakeClock(DateTime.utc(2026, 12, 24, 0, 0));
      final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
      final PersistedSessionStore store = PersistedSessionStore(
        store: kv,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );

      final Completer<AuthHttpResponse> exchangeGate =
          Completer<AuthHttpResponse>();
      int googlePostCount = 0;
      final _FakeTransport transport = _FakeTransport(
        (String method, Uri uri, Map<String, String> headers, String? body) async {
          if (method == 'POST' && uri.path == '/api/v1/auth/google') {
            googlePostCount++;
            return exchangeGate.future;
          }
          return const AuthHttpResponse(statusCode: 404, body: '{}');
        },
      );
      final _FakeGoogleSilentAuthAdapter google = _FakeGoogleSilentAuthAdapter(
        onRequest: (bool forceRefresh) async =>
            const GoogleSilentAuthResult.token('coalesced-google-id'),
      );
      final StudioController controller = StudioController();
      final SessionManager manager = SessionManager(
        controller: controller,
        authService: AuthService(
          apiBaseUrl: _testApiBaseUrl,
          transport: transport,
        ),
        store: store,
        googleAdapter: google,
        isWeb: false,
        now: clock.now,
        refreshLeadTime: const Duration(minutes: 15),
        enablePeriodicTimer: true,
      );

      // Token expires in 15m + 40ms -> near-expiry timer fires in ~40ms.
      final AuthSession shortLived = _googleSession(
        token: 'tok-short',
        expiresAtUtc: clock.now().add(
              const Duration(minutes: 15, milliseconds: 40),
            ),
      );
      controller.setAuthenticatedSession(shortLived);
      await manager.onInteractiveSignInSucceeded(shortLived);

      // Advance fake clock by 50ms so token is inside the 15m refreshLeadTime window.
      clock.advance(const Duration(milliseconds: 50));

      // Trigger two concurrent onAppResumed() calls while the 40ms timer also fires.
      final Future<bool> resume1 = manager.onAppResumed();
      final Future<bool> resume2 = manager.onAppResumed();
      await Future<void>.delayed(const Duration(milliseconds: 80));

      expect(manager.isRefreshing, isTrue);
      expect(google.requestCount, 1);
      expect(googlePostCount, 1);

      exchangeGate.complete(
        _authSuccessResponse(
          _googleSession(
            token: 'tok-coalesced-renewed',
            expiresAtUtc: clock.now().add(const Duration(hours: 24)),
          ),
        ),
      );

      final List<bool> outcomes = await Future.wait<bool>(<Future<bool>>[
        resume1,
        resume2,
      ]);
      expect(outcomes, <bool>[true, true]);
      expect(google.requestCount, 1);
      expect(googlePostCount, 1);
      expect(controller.authSession?.accessToken, 'tok-coalesced-renewed');
      expect(manager.isRefreshing, isFalse);

      manager.dispose();
      controller.dispose();
    });

    test(
        '(11) one-time Build 9 migration tombstone blocks silent sign-in on second launch after every terminal outcome',
        () async {
      final _FakeClock clock = _FakeClock(DateTime.utc(2026, 12, 24, 0, 0));

      Future<void> verifySecondLaunchNeverSilentlySignsIn(
        InMemorySessionKeyValueStore kv,
      ) async {
        final PersistedSessionStore store = PersistedSessionStore(
          store: kv,
          apiBaseUrl: _testApiBaseUrl,
          googleClientId: _testGoogleClientId,
          now: clock.now,
        );
        final _FakeGoogleSilentAuthAdapter google =
            _FakeGoogleSilentAuthAdapter(
          onRequest: (bool forceRefresh) async =>
              const GoogleSilentAuthResult.token('stale-sdk-token'),
        );
        final StudioController controller = StudioController();
        final SessionManager manager = SessionManager(
          controller: controller,
          authService: AuthService(
            apiBaseUrl: _testApiBaseUrl,
            transport: _FakeTransport(
              (String m, Uri u, Map<String, String> h, String? b) async =>
                  _authSuccessResponse(
                _googleSession(
                  token: 'should-never-happen',
                  expiresAtUtc: clock.now().add(const Duration(hours: 24)),
                ),
              ),
            ),
          ),
          store: store,
          googleAdapter: google,
          isWeb: false,
          now: clock.now,
          enablePeriodicTimer: false,
        );

        expect(
          await manager.restoreSession(),
          SessionBootstrapState.signedOut,
        );
        expect(google.requestCount, 0);
        expect(controller.sessionMode, StudioSessionMode.signedOut);
        manager.dispose();
        controller.dispose();
      }

      // 11a: Empty first launch with no prior Google account -> checks once, marks attempted -> 2nd launch never calls SDK.
      {
        final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
        final PersistedSessionStore store = PersistedSessionStore(
          store: kv,
          apiBaseUrl: _testApiBaseUrl,
          googleClientId: _testGoogleClientId,
          now: clock.now,
        );
        final _FakeGoogleSilentAuthAdapter google =
            _FakeGoogleSilentAuthAdapter(
          onRequest: (bool forceRefresh) async =>
              const GoogleSilentAuthResult.noAccount(),
        );
        final StudioController c = StudioController();
        final SessionManager m = SessionManager(
          controller: c,
          authService: AuthService(
            apiBaseUrl: _testApiBaseUrl,
            transport: _FakeTransport(
              (String m, Uri u, Map<String, String> h, String? b) async =>
                  const AuthHttpResponse(statusCode: 200, body: '{}'),
            ),
          ),
          store: store,
          googleAdapter: google,
          isWeb: false,
          now: clock.now,
          enablePeriodicTimer: false,
        );
        expect(await m.restoreSession(), SessionBootstrapState.signedOut);
        expect(google.requestCount, 1);
        expect(await store.readMigrationAttempted(), isTrue);
        m.dispose();
        c.dispose();
        await verifySecondLaunchNeverSilentlySignsIn(kv);
      }

      // 11b: After 90-day inactivity expiry -> 2nd launch never silently signs in.
      {
        final _FakeClock localClock =
            _FakeClock(DateTime.utc(2026, 1, 1, 0, 0));
        final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
        final PersistedSessionStore store = PersistedSessionStore(
          store: kv,
          apiBaseUrl: _testApiBaseUrl,
          googleClientId: _testGoogleClientId,
          now: localClock.now,
        );
        await store.saveVerifiedSession(
          _googleSession(
            token: 'old-tok',
            expiresAtUtc: localClock.now().add(const Duration(hours: 24)),
          ),
        );
        localClock.advance(const Duration(days: 91));
        final StudioController c = StudioController();
        final SessionManager m = SessionManager(
          controller: c,
          authService: AuthService(
            apiBaseUrl: _testApiBaseUrl,
            transport: _FakeTransport(
              (String m, Uri u, Map<String, String> h, String? b) async =>
                  const AuthHttpResponse(statusCode: 200, body: '{}'),
            ),
          ),
          store: store,
          googleAdapter: _FakeGoogleSilentAuthAdapter(),
          isWeb: false,
          now: localClock.now,
          enablePeriodicTimer: false,
        );
        expect(await m.restoreSession(), SessionBootstrapState.signedOut);
        m.dispose();
        c.dispose();
        await verifySecondLaunchNeverSilentlySignsIn(kv);
      }

      // 11c: After server revocation (unexpired 401) -> 2nd launch never silently signs in.
      {
        final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
        final PersistedSessionStore store = PersistedSessionStore(
          store: kv,
          apiBaseUrl: _testApiBaseUrl,
          googleClientId: _testGoogleClientId,
          now: clock.now,
        );
        await store.saveVerifiedSession(
          _googleSession(
            token: 'revoked-tok',
            expiresAtUtc: clock.now().add(const Duration(hours: 12)),
          ),
        );
        final StudioController c = StudioController();
        final SessionManager m = SessionManager(
          controller: c,
          authService: AuthService(
            apiBaseUrl: _testApiBaseUrl,
            transport: _FakeTransport(
              (String m, Uri u, Map<String, String> h, String? b) async =>
                  const AuthHttpResponse(statusCode: 401, body: '{}'),
            ),
          ),
          store: store,
          googleAdapter: _FakeGoogleSilentAuthAdapter(),
          isWeb: false,
          now: clock.now,
          enablePeriodicTimer: false,
        );
        expect(await m.restoreSession(), SessionBootstrapState.signedOut);
        m.dispose();
        c.dispose();
        await verifySecondLaunchNeverSilentlySignsIn(kv);
      }

      // 11d: After wrong-account mismatch -> 2nd launch never silently signs in.
      {
        final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
        final PersistedSessionStore store = PersistedSessionStore(
          store: kv,
          apiBaseUrl: _testApiBaseUrl,
          googleClientId: _testGoogleClientId,
          now: clock.now,
        );
        await store.saveVerifiedSession(
          _googleSession(
            userId: 'google:user-a',
            tenantId: 'tenant:user-a',
            token: 'expired-a',
            expiresAtUtc: clock.now().subtract(const Duration(hours: 1)),
          ),
        );
        final StudioController c = StudioController();
        final SessionManager m = SessionManager(
          controller: c,
          authService: AuthService(
            apiBaseUrl: _testApiBaseUrl,
            transport: _FakeTransport(
              (String m, Uri u, Map<String, String> h, String? b) async =>
                  _authSuccessResponse(
                _googleSession(
                  userId: 'google:user-b',
                  tenantId: 'tenant:user-b',
                  token: 'fresh-b',
                  expiresAtUtc: clock.now().add(const Duration(hours: 24)),
                ),
              ),
            ),
          ),
          store: store,
          googleAdapter: _FakeGoogleSilentAuthAdapter(
            onRequest: (bool forceRefresh) async =>
                const GoogleSilentAuthResult.token('id-b'),
          ),
          isWeb: false,
          now: clock.now,
          enablePeriodicTimer: false,
        );
        expect(await m.restoreSession(), SessionBootstrapState.signedOut);
        m.dispose();
        c.dispose();
        await verifySecondLaunchNeverSilentlySignsIn(kv);
      }

      // 11e: After corrupted persisted session -> 2nd launch never silently signs in.
      {
        final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
        final PersistedSessionStore store = PersistedSessionStore(
          store: kv,
          apiBaseUrl: _testApiBaseUrl,
          googleClientId: _testGoogleClientId,
          now: clock.now,
        );
        await kv.write(store.sessionKey, '{not-valid-json');
        final StudioController c = StudioController();
        final SessionManager m = SessionManager(
          controller: c,
          authService: AuthService(
            apiBaseUrl: _testApiBaseUrl,
            transport: _FakeTransport(
              (String m, Uri u, Map<String, String> h, String? b) async =>
                  const AuthHttpResponse(statusCode: 200, body: '{}'),
            ),
          ),
          store: store,
          googleAdapter: _FakeGoogleSilentAuthAdapter(),
          isWeb: false,
          now: clock.now,
          enablePeriodicTimer: false,
        );
        expect(await m.restoreSession(), SessionBootstrapState.signedOut);
        m.dispose();
        c.dispose();
        await verifySecondLaunchNeverSilentlySignsIn(kv);
      }

      // 11f: After interactive reviewer_demo login -> 2nd launch never silently signs in.
      {
        final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
        final PersistedSessionStore store = PersistedSessionStore(
          store: kv,
          apiBaseUrl: _testApiBaseUrl,
          googleClientId: _testGoogleClientId,
          now: clock.now,
        );
        final StudioController c = StudioController();
        final SessionManager m = SessionManager(
          controller: c,
          authService: AuthService(
            apiBaseUrl: _testApiBaseUrl,
            transport: _FakeTransport(
              (String m, Uri u, Map<String, String> h, String? b) async =>
                  const AuthHttpResponse(statusCode: 200, body: '{}'),
            ),
          ),
          store: store,
          googleAdapter: _FakeGoogleSilentAuthAdapter(),
          isWeb: false,
          now: clock.now,
          enablePeriodicTimer: false,
        );
        final AuthSession reviewer = _reviewerSession(
          expiresAtUtc: clock.now().add(const Duration(hours: 24)),
        );
        c.setAuthenticatedSession(reviewer);
        await m.onInteractiveSignInSucceeded(reviewer);
        expect(await store.readMigrationAttempted(), isTrue);
        m.dispose();
        c.dispose();
        await verifySecondLaunchNeverSilentlySignsIn(kv);
      }

      // 11g: After explicit sign-out -> 2nd launch never silently signs in.
      {
        final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
        final PersistedSessionStore store = PersistedSessionStore(
          store: kv,
          apiBaseUrl: _testApiBaseUrl,
          googleClientId: _testGoogleClientId,
          now: clock.now,
        );
        final StudioController c = StudioController();
        final SessionManager m = SessionManager(
          controller: c,
          authService: AuthService(
            apiBaseUrl: _testApiBaseUrl,
            transport: _FakeTransport(
              (String m, Uri u, Map<String, String> h, String? b) async =>
                  const AuthHttpResponse(statusCode: 200, body: '{}'),
            ),
          ),
          store: store,
          googleAdapter: _FakeGoogleSilentAuthAdapter(),
          isWeb: false,
          now: clock.now,
          enablePeriodicTimer: false,
        );
        await m.signOut();
        m.dispose();
        c.dispose();
        await verifySecondLaunchNeverSilentlySignsIn(kv);
      }
    });

    test(
        '(12) Web keeps valid session for full remaining TTL without early near-expiry sign-out or timer',
        () async {
      final _FakeClock clock = _FakeClock(DateTime.utc(2026, 12, 24, 12, 0));
      final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
      final PersistedSessionStore store = PersistedSessionStore(
        store: kv,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );

      // Session has only 5 minutes left (< 15m refreshLeadTime) — still valid on Web!
      final AuthSession webSession = _googleSession(
        token: 'web-tok-5m-left',
        expiresAtUtc: clock.now().add(const Duration(minutes: 5)),
      );
      await store.saveVerifiedSession(webSession);

      final _FakeTransport transport = _FakeTransport(
        (String method, Uri uri, Map<String, String> headers, String? body) async {
          if (method == 'GET' && uri.path == '/api/v1/auth/session') {
            return _authSuccessResponse(webSession);
          }
          return const AuthHttpResponse(statusCode: 404, body: '{}');
        },
      );
      final _FakeGoogleSilentAuthAdapter google =
          _FakeGoogleSilentAuthAdapter();
      final StudioController controller = StudioController();
      final SessionManager manager = SessionManager(
        controller: controller,
        authService: AuthService(
          apiBaseUrl: _testApiBaseUrl,
          transport: transport,
        ),
        store: store,
        googleAdapter: google,
        isWeb: true,
        now: clock.now,
        refreshLeadTime: const Duration(minutes: 15),
        enablePeriodicTimer: true,
      );

      // Cold-start restore at 5 minutes remaining succeeds via fetchSession (no early expiry!).
      expect(
        await manager.restoreSession(),
        SessionBootstrapState.authenticated,
      );
      expect(controller.authSession?.accessToken, 'web-tok-5m-left');
      expect(google.requestCount, 0);

      // onAppResumed() at 1 minute remaining keeps user signed in.
      clock.advance(const Duration(minutes: 4));
      expect(await manager.onAppResumed(), isTrue);
      expect(manager.bootstrapState, SessionBootstrapState.authenticated);
      expect(controller.isGoogleBetaSession, isTrue);

      // Once full TTL elapses (now >= expiresAt), onAppResumed() expires cleanly.
      clock.advance(const Duration(minutes: 2));
      expect(await manager.onAppResumed(), isFalse);
      expect(manager.bootstrapState, SessionBootstrapState.signedOut);
      expect(controller.sessionMode, StudioSessionMode.signedOut);
      expect((await store.readSession()).status, SessionStoreReadStatus.empty);

      manager.dispose();
      controller.dispose();
    });

    test(
        '(13) native near-expiry transient failure retains working session, backs off exponentially, and resets on success/sign-out',
        () async {
      final _FakeClock clock = _FakeClock(DateTime.utc(2026, 12, 24, 12, 0));
      final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
      final PersistedSessionStore store = PersistedSessionStore(
        store: kv,
        apiBaseUrl: _testApiBaseUrl,
        googleClientId: _testGoogleClientId,
        now: clock.now,
      );

      bool backendOnline = false;
      final _FakeTransport transport = _FakeTransport(
        (String method, Uri uri, Map<String, String> headers, String? body) async {
          if (method == 'POST' && uri.path == '/api/v1/auth/google') {
            if (!backendOnline) {
              return const AuthHttpResponse(statusCode: 503, body: 'offline');
            }
            return _authSuccessResponse(
              _googleSession(
                token: 'tok-recovered-after-backoff',
                expiresAtUtc: clock.now().add(const Duration(hours: 24)),
              ),
            );
          }
          return const AuthHttpResponse(statusCode: 404, body: '{}');
        },
      );
      final _FakeGoogleSilentAuthAdapter google = _FakeGoogleSilentAuthAdapter(
        onRequest: (bool forceRefresh) async =>
            const GoogleSilentAuthResult.token('google-id-backoff'),
      );
      final StudioController controller = StudioController();
      const List<Duration> testBackoff = <Duration>[
        Duration(milliseconds: 30),
        Duration(milliseconds: 80),
        Duration(milliseconds: 160),
      ];
      final SessionManager manager = SessionManager(
        controller: controller,
        authService: AuthService(
          apiBaseUrl: _testApiBaseUrl,
          transport: transport,
        ),
        store: store,
        googleAdapter: google,
        isWeb: false,
        now: clock.now,
        refreshLeadTime: const Duration(minutes: 15),
        enablePeriodicTimer: true,
        refreshBackoffDelays: testBackoff,
      );

      final AuthSession initial = _googleSession(
        token: 'tok-still-valid-10m',
        expiresAtUtc: clock.now().add(const Duration(hours: 24)),
      );
      controller.setAuthenticatedSession(initial);
      await manager.onInteractiveSignInSucceeded(initial);

      // Advance into proactive near-expiry window (10 minutes still remaining — unexpired!).
      clock.advance(const Duration(hours: 23, minutes: 50));

      // Attempt 1 fails with 503 -> retains working session, schedules 1st backoff (30ms).
      expect(await manager.onAppResumed(), isFalse);
      expect(controller.isGoogleBetaSession, isTrue);
      expect(controller.authSession?.accessToken, 'tok-still-valid-10m');
      expect(manager.bootstrapState, SessionBootstrapState.authenticated);
      expect(manager.refreshBackoffAttempt, 1);
      expect(manager.lastScheduledBackoffDelay, testBackoff[0]);

      // Attempt 2 fails with 503 -> retains working session, escalates to 2nd backoff (80ms).
      expect(await manager.onAppResumed(), isFalse);
      expect(controller.isGoogleBetaSession, isTrue);
      expect(manager.refreshBackoffAttempt, 2);
      expect(manager.lastScheduledBackoffDelay, testBackoff[1]);

      // Attempt 3 fails with 503 -> escalates to cap (160ms) and stays capped on attempt 4.
      expect(await manager.onAppResumed(), isFalse);
      expect(manager.refreshBackoffAttempt, 3);
      expect(manager.lastScheduledBackoffDelay, testBackoff[2]);

      expect(await manager.onAppResumed(), isFalse);
      expect(manager.refreshBackoffAttempt, 3);
      expect(manager.lastScheduledBackoffDelay, testBackoff[2]);
      expect((await store.readSession()).status, SessionStoreReadStatus.found);

      // Backend recovers -> refresh succeeds, rotates token, and resets backoff to 0!
      backendOnline = true;
      expect(await manager.onAppResumed(), isTrue);
      expect(controller.authSession?.accessToken, 'tok-recovered-after-backoff');
      expect(manager.refreshBackoffAttempt, 0);
      expect(manager.lastScheduledBackoffDelay, isNull);

      // Sign-out also resets backoff cleanly.
      await manager.signOut();
      expect(manager.refreshBackoffAttempt, 0);
      expect(manager.lastScheduledBackoffDelay, isNull);

      manager.dispose();
      controller.dispose();
    });
  });
}
