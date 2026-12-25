import 'dart:convert';

import 'auth_service.dart';
import 'session_storage.dart';

/// Injectable UTC clock provider for deterministic inactivity TTL testing.
typedef ClockNow = DateTime Function();

/// Result status returned when reading a persisted studio session.
enum SessionStoreReadStatus {
  found,
  empty,
  explicitlySignedOut,
  expiredInactivity,
  lockedOrUnavailable,
  corrupted,
}

/// Persisted verified studio session record with inactivity metadata.
class PersistedSessionRecord {
  const PersistedSessionRecord({
    required this.session,
    required this.lastVerifiedAtUtc,
    required this.sessionStartedAtUtc,
  });

  final AuthSession session;
  final DateTime lastVerifiedAtUtc;
  final DateTime sessionStartedAtUtc;

  /// Never leaks `accessToken` or bearer secrets in diagnostic strings.
  @override
  String toString() =>
      'PersistedSessionRecord('
      'userId: ${session.userId}, '
      'tenantId: ${session.tenantId}, '
      'role: ${session.role}, '
      'authProvider: ${session.authProvider}, '
      'lastVerifiedAtUtc: ${lastVerifiedAtUtc.toUtc().toIso8601String()}, '
      'sessionStartedAtUtc: ${sessionStartedAtUtc.toUtc().toIso8601String()}'
      ')';
}

/// Structured outcome of [PersistedSessionStore.readSession].
class SessionStoreReadResult {
  const SessionStoreReadResult({
    required this.status,
    this.record,
    this.explicitlySignedOut = false,
  });

  final SessionStoreReadStatus status;
  final PersistedSessionRecord? record;
  final bool explicitlySignedOut;
}

/// Scoped secure persistence store for verified Google studio sessions.
///
/// Security & lifecycle invariants:
/// - Storage keys are deterministically scoped to normalized `apiBaseUrl` +
///   `googleClientId` via 64-bit FNV-1a hex hash and NEVER include build version.
/// - Persists ONLY verified Google sessions (`authProvider == 'google'`,
///   non-empty `userId`, `tenantId`, `email`, `accessToken`, and never
///   `reviewer_demo` or local offline sessions).
/// - Never persists Google ID/refresh/access tokens or passwords.
/// - Enforces a 90-day inactivity TTL measured from `lastVerifiedAtUtc`.
/// - Preserves an explicit logout flag across app restarts until the user
///   completes a new verified sign-in or explicitly clears the flag.
/// - Preserves stored data on transient storage lock errors (e.g., locked iOS
///   Keychain) and fails closed by deleting corrupted records.
class PersistedSessionStore {
  PersistedSessionStore({
    required SessionKeyValueStore store,
    required String apiBaseUrl,
    required String googleClientId,
    ClockNow? now,
    this.inactivityTtl = defaultInactivityTtl,
  })  : _store = store,
        _now = now ?? _defaultClockNow,
        _isAppleStore = false,
        _scopeHash = _computeScopeHash(
          apiBaseUrl: apiBaseUrl,
          googleClientId: googleClientId,
        );

  /// Isolated Keychain namespace for verified Sign in with Apple beta sessions.
  PersistedSessionStore.forApple({
    required SessionKeyValueStore store,
    required String betaAuthBaseUrl,
    ClockNow? now,
    this.inactivityTtl = defaultInactivityTtl,
  })  : _store = store,
        _now = now ?? _defaultClockNow,
        _isAppleStore = true,
        _scopeHash = _computeScopeHash(
          apiBaseUrl: betaAuthBaseUrl,
          googleClientId: 'apple',
        );

  static const Duration defaultInactivityTtl = Duration(days: 90);
  static const int _schemaVersion = 1;
  static const String _logoutFlagValue = '1';
  static const String _migrationAttemptedValue = '1';

  static final BigInt _fnvOffsetBasis64 =
      BigInt.parse('cbf29ce484222325', radix: 16);
  static final BigInt _fnvPrime64 = BigInt.parse('100000001b3', radix: 16);
  static final BigInt _mask64 = BigInt.parse('ffffffffffffffff', radix: 16);

  final SessionKeyValueStore _store;
  final ClockNow _now;
  final bool _isAppleStore;
  final String _scopeHash;
  final Duration inactivityTtl;

  /// Stable app-only key scoped to provider + normalized base URL (NEVER build version).
  String get sessionKey => _isAppleStore
      ? 'peel_studio.apple_session.v1.$_scopeHash'
      : 'peel_studio.session.v1.$_scopeHash';

  /// Stable app-only explicit logout flag key scoped identically to [sessionKey].
  String get logoutFlagKey => _isAppleStore
      ? 'peel_studio.apple_logout_flag.v1.$_scopeHash'
      : 'peel_studio.logout_flag.v1.$_scopeHash';

  /// Stable app-only migration tombstone key scoped identically to [sessionKey].
  String get migrationAttemptedKey => _isAppleStore
      ? 'peel_b13_apple_mig_v1_$_scopeHash'
      : 'peel_b10_mig_v1_$_scopeHash';

  /// Returns true ONLY for verified Google sessions (`authProvider == 'google'`,
  /// non-empty `userId`/`tenantId`/`email`/`accessToken`, never `reviewer_demo`
  /// or local offline sessions).
  static bool isEligibleForPersistence(AuthSession session) {
    final String provider = session.authProvider.trim();
    if (provider != 'google') return false;

    final String role = session.role.trim();
    if (role.isEmpty || role == 'reviewer_demo') return false;

    if (session.userId.trim().isEmpty) return false;
    if (session.tenantId.trim().isEmpty) return false;

    final String? email = session.email?.trim();
    if (email == null || email.isEmpty) return false;

    final String? accessToken = session.accessToken?.trim();
    if (accessToken == null || accessToken.isEmpty) return false;

    return true;
  }

  /// Returns true ONLY for verified Apple beta sessions (`authProvider == 'apple'`,
  /// `role == 'editor'`, non-empty `userId`/`tenantId`/`accessToken`, email NOT required,
  /// never `reviewer_demo` or `google`).
  static bool isEligibleForApplePersistence(AuthSession session) {
    final String provider = session.authProvider.trim();
    if (provider != 'apple') return false;

    final String role = session.role.trim();
    if (role != 'editor') return false;

    if (session.userId.trim().isEmpty) return false;
    if (session.tenantId.trim().isEmpty) return false;

    final String? accessToken = session.accessToken?.trim();
    if (accessToken == null || accessToken.isEmpty) return false;

    return true;
  }

  bool _isEligible(AuthSession session) => _isAppleStore
      ? isEligibleForApplePersistence(session)
      : isEligibleForPersistence(session);

  Future<SessionStoreReadResult> readSession() async {
    try {
      final String? logoutFlag = await _store.read(logoutFlagKey);
      if (logoutFlag == _logoutFlagValue) {
        return const SessionStoreReadResult(
          status: SessionStoreReadStatus.explicitlySignedOut,
          explicitlySignedOut: true,
        );
      }

      final String? raw = await _store.read(sessionKey);
      if (raw == null || raw.trim().isEmpty) {
        return const SessionStoreReadResult(
          status: SessionStoreReadStatus.empty,
        );
      }

      final PersistedSessionRecord? record =
          _decodeRecord(raw, isAppleStore: _isAppleStore);
      if (record == null) {
        await _store.delete(sessionKey);
        await markMigrationAttempted();
        return const SessionStoreReadResult(
          status: SessionStoreReadStatus.corrupted,
        );
      }

      final DateTime nowUtc = _now().toUtc();
      final Duration elapsed = nowUtc.difference(record.lastVerifiedAtUtc);
      if (elapsed > inactivityTtl) {
        await _store.delete(sessionKey);
        await markMigrationAttempted();
        return const SessionStoreReadResult(
          status: SessionStoreReadStatus.expiredInactivity,
        );
      }

      return SessionStoreReadResult(
        status: SessionStoreReadStatus.found,
        record: record,
        explicitlySignedOut: false,
      );
    } on SessionStorageException {
      return const SessionStoreReadResult(
        status: SessionStoreReadStatus.lockedOrUnavailable,
      );
    }
  }

  Future<bool> readExplicitlySignedOut() async {
    final String? logoutFlag = await _store.read(logoutFlagKey);
    return logoutFlag == _logoutFlagValue;
  }

  /// Returns `true` if the one-time Build 9 migration tombstone has been recorded
  /// for this scope. Rethrows [SessionStorageException] on transient storage errors.
  Future<bool> readMigrationAttempted() async {
    final String? marker = await _store.read(migrationAttemptedKey);
    return marker == _migrationAttemptedValue;
  }

  /// Persists the one-time Build 9 migration tombstone for this scope.
  Future<void> markMigrationAttempted() async {
    await _store.write(migrationAttemptedKey, _migrationAttemptedValue);
  }

  Future<void> saveVerifiedSession(
    AuthSession session, {
    DateTime? sessionStartedAtUtc,
  }) async {
    if (!_isEligible(session)) {
      return;
    }

    final DateTime nowUtc = _now().toUtc();
    final DateTime startedUtc = (sessionStartedAtUtc ?? nowUtc).toUtc();

    final Map<String, Object?> payload = <String, Object?>{
      'version': _schemaVersion,
      'userId': session.userId.trim(),
      'tenantId': session.tenantId.trim(),
      'role': session.role.trim(),
      'isAdmin': session.isAdmin,
      'authProvider': session.authProvider.trim(),
      'email': _nonEmptyOrNull(session.email),
      'displayName': _nonEmptyOrNull(session.displayName),
      'accessToken': session.accessToken!.trim(),
      'expiresAt': _nonEmptyOrNull(session.expiresAt),
      'lastVerifiedAtUtc': nowUtc.toIso8601String(),
      'sessionStartedAtUtc': startedUtc.toIso8601String(),
    };
    if (_isAppleStore) {
      final String? appleUserId = _nonEmptyOrNull(session.appleUserIdentifier);
      if (appleUserId != null) {
        payload['apple_user_identifier'] = appleUserId;
      }
    }

    await _store.write(sessionKey, jsonEncode(payload));
    await _store.delete(logoutFlagKey);
    await markMigrationAttempted();
  }

  Future<void> clearSession({required bool markExplicitLogout}) async {
    await _store.delete(sessionKey);
    if (markExplicitLogout) {
      await _store.write(logoutFlagKey, _logoutFlagValue);
    }
    await markMigrationAttempted();
  }

  Future<void> clearExplicitLogoutFlag() async {
    await _store.delete(logoutFlagKey);
  }

  static DateTime _defaultClockNow() => DateTime.now().toUtc();

  static String _computeScopeHash({
    required String apiBaseUrl,
    required String googleClientId,
  }) {
    final String normalizedBaseUrl = _normalizeApiBaseUrlForScope(apiBaseUrl);
    final String normalizedClientId = googleClientId.trim();
    return _fnv1a64Hex('$normalizedBaseUrl\u0000$normalizedClientId');
  }

  static String _normalizeApiBaseUrlForScope(String raw) {
    final String trimmed = raw.trim().replaceFirst(RegExp(r'/+$'), '');
    if (trimmed.isEmpty) return '';
    final Uri? parsed = Uri.tryParse(trimmed);
    if (parsed == null || parsed.scheme.isEmpty || parsed.host.isEmpty) {
      return trimmed;
    }
    final Uri normalized = parsed.replace(
      scheme: parsed.scheme.toLowerCase(),
      host: parsed.host.toLowerCase(),
      path: parsed.path.replaceFirst(RegExp(r'/+$'), ''),
    );
    return normalized.toString().replaceFirst(RegExp(r'/+$'), '');
  }

  static String _fnv1a64Hex(String input) {
    BigInt hash = _fnvOffsetBasis64;
    for (final int byte in utf8.encode(input)) {
      hash = hash ^ BigInt.from(byte);
      hash = (hash * _fnvPrime64) & _mask64;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }

  static PersistedSessionRecord? _decodeRecord(
    String raw, {
    required bool isAppleStore,
  }) {
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) {
        return null;
      }
      if (decoded['version'] != _schemaVersion) {
        return null;
      }

      final String? userId = _nonEmptyOrNull(decoded['userId']);
      final String? tenantId = _nonEmptyOrNull(decoded['tenantId']);
      final String? role = _nonEmptyOrNull(decoded['role']);
      final Object? rawIsAdmin = decoded['isAdmin'];
      final String? authProvider = _nonEmptyOrNull(decoded['authProvider']);
      final String? email = _nonEmptyOrNull(decoded['email']);
      final String? displayName = _nonEmptyOrNull(decoded['displayName']);
      final String? accessToken = _nonEmptyOrNull(decoded['accessToken']);
      final String? expiresAt = _nonEmptyOrNull(decoded['expiresAt']);
      final String? appleUserIdentifier =
          _nonEmptyOrNull(decoded['apple_user_identifier']);
      final String? rawLastVerified =
          _nonEmptyOrNull(decoded['lastVerifiedAtUtc']);
      final String? rawSessionStarted =
          _nonEmptyOrNull(decoded['sessionStartedAtUtc']);

      if (userId == null ||
          tenantId == null ||
          role == null ||
          rawIsAdmin is! bool ||
          authProvider == null ||
          (!isAppleStore && email == null) ||
          accessToken == null ||
          rawLastVerified == null ||
          rawSessionStarted == null) {
        return null;
      }

      final DateTime? lastVerifiedAtUtc =
          DateTime.tryParse(rawLastVerified)?.toUtc();
      final DateTime? sessionStartedAtUtc =
          DateTime.tryParse(rawSessionStarted)?.toUtc();
      if (lastVerifiedAtUtc == null || sessionStartedAtUtc == null) {
        return null;
      }

      final AuthSession session = AuthSession(
        userId: userId,
        tenantId: tenantId,
        role: role,
        isAdmin: rawIsAdmin,
        authProvider: authProvider,
        displayName: displayName,
        email: email,
        accessToken: accessToken,
        expiresAt: expiresAt,
        appleUserIdentifier: isAppleStore ? appleUserIdentifier : null,
      );

      final bool eligible = isAppleStore
          ? isEligibleForApplePersistence(session)
          : isEligibleForPersistence(session);
      if (!eligible) {
        return null;
      }

      return PersistedSessionRecord(
        session: session,
        lastVerifiedAtUtc: lastVerifiedAtUtc,
        sessionStartedAtUtc: sessionStartedAtUtc,
      );
    } catch (_) {
      return null;
    }
  }

  static String? _nonEmptyOrNull(Object? raw) {
    if (raw is! String) return null;
    final String trimmed = raw.trim();
    return trimmed.isEmpty ? null : trimmed;
  }
}
