import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/persisted_session_store.dart';
import 'package:peel_studio/services/session_storage.dart';

class _StubTransport implements AuthHttpTransport {
  _StubTransport(this.responder);

  final Future<AuthHttpResponse> Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) responder;

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) {
    return responder(method, uri, headers, body);
  }
}

AuthSession _googleSession({
  String userId = 'google:sub-42',
  String tenantId = 'tenant:sub-42',
  String role = 'beta_creator',
  bool isAdmin = false,
  String authProvider = 'google',
  String? email = 'creator@example.com',
  String? displayName = 'Maya Creator',
  String? accessToken = 'secret-bearer-token-abc123',
  String? expiresAt = '2026-12-25T00:00:00Z',
}) {
  return AuthSession(
    userId: userId,
    tenantId: tenantId,
    role: role,
    isAdmin: isAdmin,
    authProvider: authProvider,
    email: email,
    displayName: displayName,
    accessToken: accessToken,
    expiresAt: expiresAt,
  );
}

void main() {
  group('PersistedSessionStore', () {
    test('derives stable keys across app updates and isolates by scope', () {
      final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();

      final PersistedSessionStore build10 = PersistedSessionStore(
        store: kv,
        apiBaseUrl: 'https://api.peelstudio.example/',
        googleClientId: 'client-id-prod.apps.googleusercontent.com',
      );
      final PersistedSessionStore build11 = PersistedSessionStore(
        store: kv,
        apiBaseUrl: '  HTTPS://API.PEELSTUDIO.EXAMPLE  ',
        googleClientId: '  client-id-prod.apps.googleusercontent.com  ',
      );
      final PersistedSessionStore differentApi = PersistedSessionStore(
        store: kv,
        apiBaseUrl: 'https://staging.peelstudio.example',
        googleClientId: 'client-id-prod.apps.googleusercontent.com',
      );
      final PersistedSessionStore differentClient = PersistedSessionStore(
        store: kv,
        apiBaseUrl: 'https://api.peelstudio.example',
        googleClientId: 'client-id-other.apps.googleusercontent.com',
      );

      expect(build10.sessionKey, equals(build11.sessionKey));
      expect(build10.logoutFlagKey, equals(build11.logoutFlagKey));
      expect(
        build10.migrationAttemptedKey,
        equals(build11.migrationAttemptedKey),
      );
      expect(build10.sessionKey, isNot(equals(differentApi.sessionKey)));
      expect(build10.sessionKey, isNot(equals(differentClient.sessionKey)));
      expect(build10.logoutFlagKey, isNot(equals(differentApi.logoutFlagKey)));
      expect(
        build10.logoutFlagKey,
        isNot(equals(differentClient.logoutFlagKey)),
      );
      expect(
        build10.migrationAttemptedKey,
        isNot(equals(differentApi.migrationAttemptedKey)),
      );
      expect(
        build10.migrationAttemptedKey,
        isNot(equals(differentClient.migrationAttemptedKey)),
      );
    });

    test('saves and reads verified Google session round-trip', () async {
      final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
      final DateTime now = DateTime.utc(2026, 12, 24, 12, 0, 0);
      final DateTime started = DateTime.utc(2026, 12, 20, 8, 30, 0);

      final PersistedSessionStore store = PersistedSessionStore(
        store: kv,
        apiBaseUrl: 'https://api.peelstudio.example',
        googleClientId: 'client-123',
        now: () => now,
      );

      final AuthSession session = _googleSession(isAdmin: true);
      await store.saveVerifiedSession(session, sessionStartedAtUtc: started);

      final SessionStoreReadResult result = await store.readSession();
      expect(result.status, SessionStoreReadStatus.found);
      expect(result.explicitlySignedOut, isFalse);
      expect(result.record, isNotNull);
      expect(result.record!.session.userId, session.userId);
      expect(result.record!.session.tenantId, session.tenantId);
      expect(result.record!.session.role, session.role);
      expect(result.record!.session.isAdmin, isTrue);
      expect(result.record!.session.authProvider, 'google');
      expect(result.record!.session.email, session.email);
      expect(result.record!.session.displayName, session.displayName);
      expect(result.record!.session.accessToken, session.accessToken);
      expect(result.record!.session.expiresAt, session.expiresAt);
      expect(result.record!.lastVerifiedAtUtc, now);
      expect(result.record!.sessionStartedAtUtc, started);
    });

    test(
      'refuses to persist review_password, reviewer_demo, offline, or incomplete sessions',
      () async {
        final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
        final PersistedSessionStore store = PersistedSessionStore(
          store: kv,
          apiBaseUrl: 'https://api.peelstudio.example',
          googleClientId: 'client-123',
        );

        final List<AuthSession> ineligible = <AuthSession>[
          _googleSession(
            authProvider: 'review_password',
            role: 'reviewer_demo',
            email: null,
          ),
          _googleSession(role: 'reviewer_demo'),
          _googleSession(authProvider: 'local_offline'),
          _googleSession(email: null),
          _googleSession(email: '   '),
          _googleSession(accessToken: null),
          _googleSession(accessToken: ''),
          _googleSession(userId: ''),
          _googleSession(tenantId: '   '),
        ];

        for (final AuthSession candidate in ineligible) {
          expect(
            PersistedSessionStore.isEligibleForPersistence(candidate),
            isFalse,
          );
          await store.saveVerifiedSession(candidate);
        }

        expect(kv.debugSnapshot, isEmpty);
        final SessionStoreReadResult read = await store.readSession();
        expect(read.status, SessionStoreReadStatus.empty);
      },
    );

    test(
      'enforces 90-day inactivity sliding window (valid at 89d, expired & cleared at 90d+1s)',
      () async {
        final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
        DateTime currentTime = DateTime.utc(2026, 1, 1, 0, 0, 0);

        final PersistedSessionStore store = PersistedSessionStore(
          store: kv,
          apiBaseUrl: 'https://api.peelstudio.example',
          googleClientId: 'client-123',
          now: () => currentTime,
        );

        await store.saveVerifiedSession(_googleSession());

        // 89 days later -> still valid.
        currentTime = currentTime.add(const Duration(days: 89));
        final SessionStoreReadResult at89Days = await store.readSession();
        expect(at89Days.status, SessionStoreReadStatus.found);
        expect(at89Days.record, isNotNull);

        // 90 days + 1 second from lastVerifiedAtUtc -> expired & cleared.
        currentTime = DateTime.utc(2026, 1, 1, 0, 0, 0)
            .add(const Duration(days: 90, seconds: 1));
        final SessionStoreReadResult at90DaysPlus1s = await store.readSession();
        expect(at90DaysPlus1s.status, SessionStoreReadStatus.expiredInactivity);
        expect(at90DaysPlus1s.record, isNull);
        expect(kv.debugSnapshot.containsKey(store.sessionKey), isFalse);

        // Subsequent read returns empty.
        final SessionStoreReadResult afterExpiry = await store.readSession();
        expect(afterExpiry.status, SessionStoreReadStatus.empty);
      },
    );

    test(
      'explicit logout flag persists across restarts and clears on new verified save',
      () async {
        final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
        final DateTime now = DateTime.utc(2026, 12, 24, 15, 0, 0);

        final PersistedSessionStore store1 = PersistedSessionStore(
          store: kv,
          apiBaseUrl: 'https://api.peelstudio.example',
          googleClientId: 'client-123',
          now: () => now,
        );

        await store1.saveVerifiedSession(_googleSession());
        await store1.clearSession(markExplicitLogout: true);

        expect(kv.debugSnapshot.containsKey(store1.sessionKey), isFalse);
        expect(kv.debugSnapshot[store1.logoutFlagKey], '1');

        // Simulate app restart with a fresh PersistedSessionStore instance.
        final PersistedSessionStore store2 = PersistedSessionStore(
          store: kv,
          apiBaseUrl: 'https://api.peelstudio.example',
          googleClientId: 'client-123',
          now: () => now,
        );

        expect(await store2.readExplicitlySignedOut(), isTrue);
        final SessionStoreReadResult afterRestart = await store2.readSession();
        expect(afterRestart.status, SessionStoreReadStatus.explicitlySignedOut);
        expect(afterRestart.explicitlySignedOut, isTrue);
        expect(afterRestart.record, isNull);

        // New verified sign-in clears the logout flag.
        await store2.saveVerifiedSession(_googleSession());
        expect(await store2.readExplicitlySignedOut(), isFalse);
        expect(kv.debugSnapshot.containsKey(store2.logoutFlagKey), isFalse);

        final SessionStoreReadResult restored = await store2.readSession();
        expect(restored.status, SessionStoreReadStatus.found);
        expect(restored.explicitlySignedOut, isFalse);
      },
    );

    test(
      'returns lockedOrUnavailable on transient storage error without deleting stored data',
      () async {
        final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
        final DateTime now = DateTime.utc(2026, 12, 24, 15, 0, 0);

        final PersistedSessionStore store = PersistedSessionStore(
          store: kv,
          apiBaseUrl: 'https://api.peelstudio.example',
          googleClientId: 'client-123',
          now: () => now,
        );

        await store.saveVerifiedSession(_googleSession());
        kv.simulateTransientError = true;

        final SessionStoreReadResult locked = await store.readSession();
        expect(locked.status, SessionStoreReadStatus.lockedOrUnavailable);
        expect(locked.record, isNull);
        expect(kv.debugSnapshot.containsKey(store.sessionKey), isTrue);

        // Unlocking Keychain restores the intact session.
        kv.simulateTransientError = false;
        final SessionStoreReadResult unlocked = await store.readSession();
        expect(unlocked.status, SessionStoreReadStatus.found);
        expect(unlocked.record?.session.accessToken, 'secret-bearer-token-abc123');
      },
    );

    test('fails closed on corrupted JSON and clears bad entry', () async {
      final InMemorySessionKeyValueStore kv = InMemorySessionKeyValueStore();
      final PersistedSessionStore store = PersistedSessionStore(
        store: kv,
        apiBaseUrl: 'https://api.peelstudio.example',
        googleClientId: 'client-123',
      );

      // Case 1: malformed JSON
      await kv.write(store.sessionKey, '{not valid json');
      final SessionStoreReadResult malformed = await store.readSession();
      expect(malformed.status, SessionStoreReadStatus.corrupted);
      expect(kv.debugSnapshot.containsKey(store.sessionKey), isFalse);

      // Case 2: valid JSON but disallowed provider (reviewer_demo)
      await kv.write(
        store.sessionKey,
        jsonEncode(<String, Object?>{
          'version': 1,
          'userId': 'demo-apple-review',
          'tenantId': 'demo-apple-review',
          'role': 'reviewer_demo',
          'isAdmin': false,
          'authProvider': 'review_password',
          'email': 'demo@example.com',
          'accessToken': 'bad-demo-token',
          'lastVerifiedAtUtc': '2026-12-24T12:00:00Z',
          'sessionStartedAtUtc': '2026-12-24T12:00:00Z',
        }),
      );
      final SessionStoreReadResult badSchema = await store.readSession();
      expect(badSchema.status, SessionStoreReadStatus.corrupted);
      expect(kv.debugSnapshot.containsKey(store.sessionKey), isFalse);
    });

    test('PersistedSessionRecord.toString never leaks accessToken', () {
      const String secretToken = 'super-secret-bearer-999888777';
      final PersistedSessionRecord record = PersistedSessionRecord(
        session: _googleSession(accessToken: secretToken),
        lastVerifiedAtUtc: DateTime.utc(2026, 12, 24, 12, 0, 0),
        sessionStartedAtUtc: DateTime.utc(2026, 12, 20, 12, 0, 0),
      );

      final String rendered = record.toString();
      expect(rendered, isNot(contains(secretToken)));
      expect(rendered, contains('google:sub-42'));
    });

    test(
      'tracks one-time Build 9 migration marker across lifecycle transitions and app updates',
      () async {
        // 1. Starts false and becomes true after explicit markMigrationAttempted(),
        //    surviving simulated app updates under the same scope.
        final InMemorySessionKeyValueStore kv1 = InMemorySessionKeyValueStore();
        final PersistedSessionStore build10 = PersistedSessionStore(
          store: kv1,
          apiBaseUrl: 'https://api.peelstudio.example/',
          googleClientId: 'client-123',
        );
        expect(await build10.readMigrationAttempted(), isFalse);
        await build10.markMigrationAttempted();
        expect(await build10.readMigrationAttempted(), isTrue);

        final PersistedSessionStore build11 = PersistedSessionStore(
          store: kv1,
          apiBaseUrl: 'HTTPS://API.PEELSTUDIO.EXAMPLE',
          googleClientId: '  client-123  ',
        );
        expect(await build11.readMigrationAttempted(), isTrue);

        // 2. Automatically marked on saveVerifiedSession().
        final InMemorySessionKeyValueStore kv2 = InMemorySessionKeyValueStore();
        final PersistedSessionStore saveStore = PersistedSessionStore(
          store: kv2,
          apiBaseUrl: 'https://api.peelstudio.example',
          googleClientId: 'client-123',
        );
        expect(await saveStore.readMigrationAttempted(), isFalse);
        await saveStore.saveVerifiedSession(_googleSession());
        expect(await saveStore.readMigrationAttempted(), isTrue);

        // 3. Automatically marked on clearSession(markExplicitLogout: true) and false.
        for (final bool markLogout in <bool>[true, false]) {
          final InMemorySessionKeyValueStore kvClear =
              InMemorySessionKeyValueStore();
          final PersistedSessionStore clearStore = PersistedSessionStore(
            store: kvClear,
            apiBaseUrl: 'https://api.peelstudio.example',
            googleClientId: 'client-123',
          );
          expect(await clearStore.readMigrationAttempted(), isFalse);
          await clearStore.clearSession(markExplicitLogout: markLogout);
          expect(await clearStore.readMigrationAttempted(), isTrue);
        }

        // 4. Automatically marked on 90-day expiredInactivity cleanup.
        final InMemorySessionKeyValueStore kvExp =
            InMemorySessionKeyValueStore();
        DateTime currentTime = DateTime.utc(2026, 1, 1, 0, 0, 0);
        final PersistedSessionStore expStore = PersistedSessionStore(
          store: kvExp,
          apiBaseUrl: 'https://api.peelstudio.example',
          googleClientId: 'client-123',
          now: () => currentTime,
        );
        await expStore.saveVerifiedSession(_googleSession());
        // Simulate pre-existing persisted session without migration marker.
        await kvExp.delete(expStore.migrationAttemptedKey);
        expect(await expStore.readMigrationAttempted(), isFalse);

        currentTime =
            currentTime.add(const Duration(days: 90, seconds: 1));
        final SessionStoreReadResult expired = await expStore.readSession();
        expect(expired.status, SessionStoreReadStatus.expiredInactivity);
        expect(await expStore.readMigrationAttempted(), isTrue);

        // 5. Automatically marked on corrupted session cleanup.
        final InMemorySessionKeyValueStore kvBad =
            InMemorySessionKeyValueStore();
        final PersistedSessionStore badStore = PersistedSessionStore(
          store: kvBad,
          apiBaseUrl: 'https://api.peelstudio.example',
          googleClientId: 'client-123',
        );
        await kvBad.write(badStore.sessionKey, '{corrupted-json');
        expect(await badStore.readMigrationAttempted(), isFalse);

        final SessionStoreReadResult bad = await badStore.readSession();
        expect(bad.status, SessionStoreReadStatus.corrupted);
        expect(await badStore.readMigrationAttempted(), isTrue);
      },
    );
  });

  group('AuthFailureKind on AuthResult', () {
    test('maps HTTP statuses, network errors, and unconfigured state accurately',
        () async {
      final AuthService unconfigured = AuthService(apiBaseUrl: '');
      final AuthResult unconfRes =
          await unconfigured.fetchSession(sessionToken: 'tok');
      expect(unconfRes.failureKind, AuthFailureKind.unconfigured);
      expect(unconfRes.isTransientFailure, isFalse);
      expect(unconfRes.isAuthRejected, isFalse);

      Future<AuthResult> statusCall(int status) {
        final AuthService svc = AuthService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _StubTransport(
            (String m, Uri u, Map<String, String> h, String? b) async =>
                AuthHttpResponse(statusCode: status, body: '{}'),
          ),
        );
        return svc.fetchSession(sessionToken: 'tok');
      }

      final AuthResult r401 = await statusCall(401);
      expect(r401.failureKind, AuthFailureKind.invalidOrRevoked);
      expect(r401.isAuthRejected, isTrue);
      expect(r401.isTransientFailure, isFalse);

      final AuthResult r403 = await statusCall(403);
      expect(r403.failureKind, AuthFailureKind.forbidden);
      expect(r403.isAuthRejected, isTrue);
      expect(r403.isTransientFailure, isFalse);

      final AuthResult r429 = await statusCall(429);
      expect(r429.failureKind, AuthFailureKind.rateLimited);
      expect(r429.isTransientFailure, isTrue);
      expect(r429.isAuthRejected, isFalse);

      final AuthResult r503 = await statusCall(503);
      expect(r503.failureKind, AuthFailureKind.transientNetwork);
      expect(r503.isTransientFailure, isTrue);
      expect(r503.isAuthRejected, isFalse);

      final AuthService networkDown = AuthService(
        apiBaseUrl: 'https://api.peelstudio.example',
        transport: _StubTransport(
          (String m, Uri u, Map<String, String> h, String? b) async {
            throw Exception('SocketException: offline');
          },
        ),
      );
      final AuthResult netRes =
          await networkDown.fetchSession(sessionToken: 'tok');
      expect(netRes.failureKind, AuthFailureKind.transientNetwork);
      expect(netRes.isTransientFailure, isTrue);
      expect(netRes.isAuthRejected, isFalse);

      final AuthResult ok = AuthResult.authenticated(_googleSession());
      expect(ok.failureKind, AuthFailureKind.none);
      expect(ok.isTransientFailure, isFalse);
      expect(ok.isAuthRejected, isFalse);
    });
  });
}
