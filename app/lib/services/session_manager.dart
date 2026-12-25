import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:google_sign_in/google_sign_in.dart';

import '../state/studio_controller.dart';
import 'apple_auth_adapter.dart';
import 'auth_service.dart';
import 'persisted_session_store.dart';

/// Cold-start and lifecycle state of the Peel Studio cloud session.
enum SessionBootstrapState {
  restoring,
  authenticated,
  signedOut,
  transientOfflineError,
}

/// Outcome of a silent Google ID-token request.
class GoogleSilentAuthResult {
  const GoogleSilentAuthResult.token(this.idToken)
      : isTransientError = false,
        hasAccount = true;
  const GoogleSilentAuthResult.noAccount()
      : idToken = null,
        isTransientError = false,
        hasAccount = false;
  const GoogleSilentAuthResult.transientError()
      : idToken = null,
        isTransientError = true,
        hasAccount = false;

  final String? idToken;
  final bool isTransientError;
  final bool hasAccount;
}

/// Platform adapter for silent Google OIDC ID-token renewal and sign-out.
abstract class GoogleSilentAuthAdapter {
  /// On native iOS (`google_sign_in` 6.3.0):
  /// - Uses `signInSilently(suppressErrors: false, reAuthenticate: forceRefresh)`
  ///   to obtain a fresh OIDC `idToken`.
  /// On Web:
  /// - NEVER calls `signInSilently` (avoids unsolicited One Tap UI popups);
  ///   returns `GoogleSilentAuthResult.noAccount()`.
  Future<GoogleSilentAuthResult> requestSilentIdToken({
    required bool forceRefresh,
  });

  Future<void> signOutBestEffort();
}

/// Default production adapter backed by `package:google_sign_in`.
class DefaultGoogleSilentAuthAdapter implements GoogleSilentAuthAdapter {
  DefaultGoogleSilentAuthAdapter({
    required GoogleSignIn? Function() googleSignInProvider,
    required bool isWeb,
    required String clientId,
  })  : _googleSignInProvider = googleSignInProvider,
        _isWeb = isWeb,
        _clientId = clientId.trim();

  final GoogleSignIn? Function() _googleSignInProvider;
  final bool _isWeb;
  final String _clientId;

  @override
  Future<GoogleSilentAuthResult> requestSilentIdToken({
    required bool forceRefresh,
  }) async {
    if (_isWeb || _clientId.isEmpty) {
      return const GoogleSilentAuthResult.noAccount();
    }
    final GoogleSignIn? googleSignIn = _googleSignInProvider();
    if (googleSignIn == null) {
      return const GoogleSilentAuthResult.noAccount();
    }
    try {
      final GoogleSignInAccount? account = await googleSignIn.signInSilently(
        suppressErrors: false,
        reAuthenticate: forceRefresh,
      );
      if (account == null) {
        return const GoogleSilentAuthResult.noAccount();
      }
      final GoogleSignInAuthentication auth = await account.authentication;
      final String? rawIdToken = auth.idToken?.trim();
      if (rawIdToken == null || rawIdToken.isEmpty) {
        return const GoogleSilentAuthResult.noAccount();
      }
      return GoogleSilentAuthResult.token(rawIdToken);
    } on PlatformException catch (error) {
      final String code = error.code.toLowerCase();
      final String message = (error.message ?? '').toLowerCase();
      if (code == 'network_error' ||
          code.contains('network') ||
          code.contains('timeout') ||
          code.contains('unavailable') ||
          message.contains('network') ||
          message.contains('offline') ||
          message.contains('internet') ||
          message.contains('timed out')) {
        return const GoogleSilentAuthResult.transientError();
      }
      return const GoogleSilentAuthResult.noAccount();
    } catch (_) {
      return const GoogleSilentAuthResult.noAccount();
    }
  }

  @override
  Future<void> signOutBestEffort() async {
    try {
      final GoogleSignIn? googleSignIn = _googleSignInProvider();
      if (googleSignIn != null) {
        await googleSignIn.signOut();
      }
    } catch (_) {
      // Best-effort Google SDK sign-out; local session state is already cleared.
    }
  }
}

/// Manages cold-start session restoration, 90-day sliding persistence,
/// one-time iOS Build 9 migration, silent Google OIDC renewal, bounded
/// near-expiry backoff timers, request coalescing, and async epoch safety.
class SessionManager extends ChangeNotifier {
  SessionManager({
    required StudioController controller,
    required AuthService authService,
    required PersistedSessionStore store,
    required GoogleSilentAuthAdapter googleAdapter,
    required bool isWeb,
    AuthService? betaAuthService,
    PersistedSessionStore? appleStore,
    AppleSignInAdapter? appleAdapter,
    ClockNow? now,
    this.refreshLeadTime = const Duration(minutes: 15),
    this.enablePeriodicTimer = true,
    List<Duration>? refreshBackoffDelays,
  })  : _controller = controller,
        _authService = authService,
        _store = store,
        _googleAdapter = googleAdapter,
        _isWeb = isWeb,
        _betaAuthService = betaAuthService,
        _appleStore = appleStore,
        _appleAdapter = appleAdapter,
        _now = now ?? _defaultNowUtc,
        _refreshBackoffDelays =
            (refreshBackoffDelays != null && refreshBackoffDelays.isNotEmpty)
                ? List<Duration>.unmodifiable(refreshBackoffDelays)
                : defaultRefreshBackoffDelays,
        _bootstrapState = (authService.isConfigured ||
                (appleStore != null &&
                    betaAuthService != null &&
                    betaAuthService.isConfigured))
            ? SessionBootstrapState.restoring
            : SessionBootstrapState.signedOut;

  static DateTime _defaultNowUtc() => DateTime.now().toUtc();

  static const Duration _maxTimerDelay = Duration(days: 7);
  static const List<Duration> defaultRefreshBackoffDelays = <Duration>[
    Duration(seconds: 30),
    Duration(minutes: 2),
    Duration(minutes: 5),
  ];

  final StudioController _controller;
  final AuthService _authService;
  final PersistedSessionStore _store;
  final GoogleSilentAuthAdapter _googleAdapter;
  final bool _isWeb;
  final AuthService? _betaAuthService;
  final PersistedSessionStore? _appleStore;
  final AppleSignInAdapter? _appleAdapter;
  final ClockNow _now;
  final Duration refreshLeadTime;
  final bool enablePeriodicTimer;
  final List<Duration> _refreshBackoffDelays;

  SessionBootstrapState _bootstrapState;
  String? _statusMessage;
  String? _lastFailedRestoreProvider;
  int _sessionEpoch = 0;
  DateTime? _sessionStartedAtUtc;
  Timer? _refreshTimer;
  Future<bool>? _inFlightRefresh;
  int _refreshBackoffIndex = 0;
  Duration? _lastScheduledBackoffDelay;
  bool _isDisposed = false;

  SessionBootstrapState get bootstrapState => _bootstrapState;
  String? get statusMessage => _statusMessage;
  bool get isRefreshing => _inFlightRefresh != null;

  /// Current backoff attempt counter for native near-expiry retries (resets to 0 on success or sign-out).
  int get refreshBackoffAttempt => _refreshBackoffIndex;

  /// Most recent backoff delay scheduled after a transient native near-expiry failure.
  Duration? get lastScheduledBackoffDelay => _lastScheduledBackoffDelay;

  bool get _isAppleRestoreConfigured =>
      _appleStore != null && (_betaAuthService?.isConfigured ?? false);

  bool get _hasAnyRestoreConfigured =>
      _authService.isConfigured || _isAppleRestoreConfigured;

  /// Cold-start restore before SignInScreen renders.
  /// Checks isolated Apple Keychain storage first (when configured), then falls
  /// through to Google restore ONLY when no Apple session is present and
  /// private `authService` is configured.
  Future<SessionBootstrapState> restoreSession() async {
    if (_isDisposed) return _bootstrapState;

    if (!_hasAnyRestoreConfigured) {
      _cancelRefreshTimer();
      _resetRefreshBackoff();
      _inFlightRefresh = null;
      _lastFailedRestoreProvider = null;
      _setState(SessionBootstrapState.signedOut, message: null);
      return _bootstrapState;
    }

    final int epoch = ++_sessionEpoch;
    _cancelRefreshTimer();
    _resetRefreshBackoff();
    _inFlightRefresh = null;
    _lastFailedRestoreProvider = null;
    _setState(SessionBootstrapState.restoring, message: null);

    // 1. Provider-isolated Apple restore (never touches private authService or Google SDK).
    final PersistedSessionStore? appleStore = _appleStore;
    final AuthService? betaAuth = _betaAuthService;
    if (appleStore != null && betaAuth != null && betaAuth.isConfigured) {
      final SessionStoreReadResult appleReadResult =
          await appleStore.readSession();
      if (_isStale(epoch)) return _bootstrapState;

      switch (appleReadResult.status) {
        case SessionStoreReadStatus.lockedOrUnavailable:
          _lastFailedRestoreProvider = 'apple';
          _setState(
            SessionBootstrapState.transientOfflineError,
            message:
                'Secure storage is temporarily unavailable. Unlock your device and try again.',
          );
          return _bootstrapState;

        case SessionStoreReadStatus.found:
          final PersistedSessionRecord? appleRecord = appleReadResult.record;
          if (appleRecord == null ||
              !PersistedSessionStore.isEligibleForApplePersistence(
                appleRecord.session,
              )) {
            await _clearAppleSessionBestEffort(markExplicitLogout: false);
            if (_isStale(epoch)) return _bootstrapState;
            _setState(SessionBootstrapState.signedOut, message: null);
            return _bootstrapState;
          }
          return _handleFoundAppleRecordColdStart(
            epoch: epoch,
            record: appleRecord,
            betaAuth: betaAuth,
          );

        case SessionStoreReadStatus.expiredInactivity:
          if (!_authService.isConfigured) {
            _setState(
              SessionBootstrapState.signedOut,
              message:
                  'Your session expired after inactivity. Sign in again to continue.',
            );
            return _bootstrapState;
          }
          break;

        case SessionStoreReadStatus.explicitlySignedOut:
        case SessionStoreReadStatus.corrupted:
        case SessionStoreReadStatus.empty:
          break;
      }
    }

    // 2. Google restore ONLY when private authService is configured.
    if (!_authService.isConfigured) {
      _setState(SessionBootstrapState.signedOut, message: null);
      return _bootstrapState;
    }

    final SessionStoreReadResult readResult = await _store.readSession();
    if (_isStale(epoch)) return _bootstrapState;

    switch (readResult.status) {
      case SessionStoreReadStatus.lockedOrUnavailable:
        _lastFailedRestoreProvider = 'google';
        _setState(
          SessionBootstrapState.transientOfflineError,
          message:
              'Secure storage is temporarily unavailable. Unlock your device and try again.',
        );
        return _bootstrapState;

      case SessionStoreReadStatus.explicitlySignedOut:
        _setState(SessionBootstrapState.signedOut, message: null);
        return _bootstrapState;

      case SessionStoreReadStatus.expiredInactivity:
        await _markMigrationAttemptedBestEffort();
        if (_isStale(epoch)) return _bootstrapState;
        _setState(
          SessionBootstrapState.signedOut,
          message:
              'Your session expired after inactivity. Sign in again to continue.',
        );
        return _bootstrapState;

      case SessionStoreReadStatus.corrupted:
        await _markMigrationAttemptedBestEffort();
        if (_isStale(epoch)) return _bootstrapState;
        _setState(SessionBootstrapState.signedOut, message: null);
        return _bootstrapState;

      case SessionStoreReadStatus.empty:
        return _handleEmptyStoreColdStart(
          epoch: epoch,
          explicitlySignedOut: readResult.explicitlySignedOut,
        );

      case SessionStoreReadStatus.found:
        final PersistedSessionRecord? record = readResult.record;
        if (record == null ||
            !PersistedSessionStore.isEligibleForPersistence(record.session)) {
          await _clearSessionBestEffort(markExplicitLogout: false);
          await _markMigrationAttemptedBestEffort();
          if (_isStale(epoch)) return _bootstrapState;
          _setState(SessionBootstrapState.signedOut, message: null);
          return _bootstrapState;
        }
        return _handleFoundRecordColdStart(epoch: epoch, record: record);
    }
  }

  /// Called after an interactive sign-in succeeds.
  /// - Apple editor sessions persist ONLY to `_appleStore` (never Google store).
  /// - Google beta sessions persist ONLY to `_store` (never Apple store).
  /// - `reviewer_demo` / `review_password` sessions NEVER persist to either store.
  Future<void> onInteractiveSignInSucceeded(AuthSession session) async {
    if (_isDisposed) return;
    final int epoch = ++_sessionEpoch;
    _cancelRefreshTimer();
    _resetRefreshBackoff();
    _inFlightRefresh = null;
    _lastFailedRestoreProvider = null;

    final String provider = session.authProvider.trim();
    if (provider == 'apple') {
      if (_appleStore != null &&
          PersistedSessionStore.isEligibleForApplePersistence(session)) {
        final DateTime nowUtc = _now().toUtc();
        _sessionStartedAtUtc = nowUtc;
        await _saveAppleSessionBestEffort(session, sessionStartedAtUtc: nowUtc);
        if (_isStale(epoch)) return;
      } else {
        _sessionStartedAtUtc = null;
      }
      _setState(SessionBootstrapState.authenticated, message: null);
      return;
    }

    if (provider == 'google' &&
        PersistedSessionStore.isEligibleForPersistence(session)) {
      final DateTime nowUtc = _now().toUtc();
      _sessionStartedAtUtc = nowUtc;
      await _saveSessionBestEffort(session, sessionStartedAtUtc: nowUtc);
      await _markMigrationAttemptedBestEffort();
      if (_isStale(epoch)) return;
      _scheduleNearExpiryRefresh(session);
    } else {
      _sessionStartedAtUtc = null;
      await _markMigrationAttemptedBestEffort();
      if (_isStale(epoch)) return;
    }

    _setState(SessionBootstrapState.authenticated, message: null);
  }

  /// Called on `AppLifecycleState.resumed` BEFORE cloud sync.
  /// - If in `transientOfflineError`, retries restore automatically.
  /// - If authenticated Google session, validates/refreshes if near/past expiry
  ///   (native) or past full TTL (Web) without resetting editor, jobs, or quota.
  /// Returns `true` if an authenticated Google session is ready for cloud sync.
  Future<bool> onAppResumed() async {
    if (_isDisposed || !_hasAnyRestoreConfigured) {
      return false;
    }
    if (_bootstrapState == SessionBootstrapState.transientOfflineError) {
      final SessionBootstrapState restored = await restoreSession();
      return restored == SessionBootstrapState.authenticated &&
          _controller.isGoogleBetaSession;
    }
    if (!_authService.isConfigured ||
        _bootstrapState != SessionBootstrapState.authenticated ||
        !_controller.isGoogleBetaSession ||
        _controller.isReviewerDemoSession) {
      return false;
    }
    return _refreshActiveSession();
  }

  /// Explicit user-triggered retry from the transient offline recovery view.
  Future<SessionBootstrapState> retryRestore() {
    return restoreSession();
  }

  /// Explicit sign-out: clears ONLY the active provider's persisted store,
  /// marks its explicit logout flag, signs out controller IMMEDIATELY, then
  /// performs best-effort remote logout ONLY on the matching auth service.
  Future<void> signOut() async {
    if (_isDisposed) return;
    ++_sessionEpoch;
    _cancelRefreshTimer();
    _resetRefreshBackoff();
    _inFlightRefresh = null;
    _sessionStartedAtUtc = null;

    final AuthSession? activeSession = _controller.authSession;
    final String? activeProvider = activeSession?.authProvider.trim();
    final String? token = activeSession?.accessToken?.trim();
    final String? failedProvider = _lastFailedRestoreProvider;
    _lastFailedRestoreProvider = null;

    _controller.signOut();
    _setState(SessionBootstrapState.signedOut, message: null);

    if (activeProvider == 'apple' ||
        (activeProvider == null && failedProvider == 'apple')) {
      await _clearAppleSessionBestEffort(markExplicitLogout: true);
      if (token != null && token.isNotEmpty) {
        try {
          await _betaAuthService?.logout(sessionToken: token);
        } catch (_) {
          // Best-effort remote logout; local Apple session is already cleared.
        }
      }
      return;
    }

    if (activeProvider == 'review_password') {
      final AuthService? betaAuth = _betaAuthService;
      final AuthService logoutTarget =
          (betaAuth != null && betaAuth.isConfigured)
              ? betaAuth
              : _authService;
      try {
        await logoutTarget.logout(sessionToken: token);
      } catch (_) {
        // Best-effort remote logout; reviewer demo sessions are never persisted.
      }
      return;
    }

    await _clearSessionBestEffort(markExplicitLogout: true);
    await _markMigrationAttemptedBestEffort();
    try {
      await _googleAdapter.signOutBestEffort();
    } catch (_) {
      // Best-effort Google sign-out; explicit logout flag blocks silent re-entry.
    }
    try {
      await _authService.logout(sessionToken: token);
    } catch (_) {
      // Best-effort remote logout; local session and Google SDK state are already cleared.
    }
  }

  @override
  void dispose() {
    _isDisposed = true;
    ++_sessionEpoch;
    _cancelRefreshTimer();
    _resetRefreshBackoff();
    _inFlightRefresh = null;
    super.dispose();
  }

  Future<SessionBootstrapState> _handleFoundAppleRecordColdStart({
    required int epoch,
    required PersistedSessionRecord record,
    required AuthService betaAuth,
  }) async {
    // 1. Optional native Apple ID credential state check when userIdentifier is stored.
    final AppleSignInAdapter? appleAdapter = _appleAdapter;
    final String? appleUserId = record.session.appleUserIdentifier?.trim();
    if (appleAdapter != null &&
        appleUserId != null &&
        appleUserId.isNotEmpty) {
      final AppleCredentialStatus credStatus =
          await appleAdapter.getCredentialState(appleUserId);
      if (_isStale(epoch)) return _bootstrapState;

      if (credStatus == AppleCredentialStatus.revoked ||
          credStatus == AppleCredentialStatus.notFound) {
        await _clearAppleSessionBestEffort(markExplicitLogout: false);
        if (_isStale(epoch)) return _bootstrapState;
        _setState(
          SessionBootstrapState.signedOut,
          message:
              'Your Apple sign-in was revoked or removed. Please sign in again.',
        );
        return _bootstrapState;
      }
    }

    // 2. Validate stored Apple bearer token strictly against betaAuthService.
    final AuthResult fetchResult = await betaAuth.fetchSession(
      sessionToken: record.session.accessToken,
    );
    if (_isStale(epoch)) return _bootstrapState;

    if (fetchResult.isAuthenticated && fetchResult.session != null) {
      final AuthSession verified = fetchResult.session!.copyWith(
        appleUserIdentifier: record.session.appleUserIdentifier,
      );
      if (verified.userId != record.session.userId ||
          verified.tenantId != record.session.tenantId ||
          !PersistedSessionStore.isEligibleForApplePersistence(verified)) {
        await _clearAppleSessionBestEffort(markExplicitLogout: false);
        if (_isStale(epoch)) return _bootstrapState;
        _setState(
          SessionBootstrapState.signedOut,
          message: 'Account mismatch detected. Please sign in again.',
        );
        return _bootstrapState;
      }

      await _saveAppleSessionBestEffort(
        verified,
        sessionStartedAtUtc: record.sessionStartedAtUtc,
      );
      if (_isStale(epoch)) return _bootstrapState;
      _sessionStartedAtUtc = record.sessionStartedAtUtc;
      _resetRefreshBackoff();
      _controller.setAuthenticatedSession(verified);
      _setState(SessionBootstrapState.authenticated, message: null);
      return _bootstrapState;
    }

    if (fetchResult.isTransientFailure) {
      _lastFailedRestoreProvider = 'apple';
      _setState(
        SessionBootstrapState.transientOfflineError,
        message:
            'We couldn\u2019t reach Peel Studio right now. Check your connection and try again.',
      );
      return _bootstrapState;
    }

    if (fetchResult.isAuthRejected) {
      await _clearAppleSessionBestEffort(markExplicitLogout: false);
      if (_isStale(epoch)) return _bootstrapState;
      _setState(
        SessionBootstrapState.signedOut,
        message: fetchResult.message,
      );
      return _bootstrapState;
    }

    if (!fetchResult.isBackendConfigured) {
      _setState(SessionBootstrapState.signedOut, message: null);
    } else {
      _lastFailedRestoreProvider = 'apple';
      _setState(
        SessionBootstrapState.transientOfflineError,
        message:
            'We couldn\u2019t verify your session right now. Please try again.',
      );
    }
    return _bootstrapState;
  }

  Future<SessionBootstrapState> _handleEmptyStoreColdStart({
    required int epoch,
    required bool explicitlySignedOut,
  }) async {
    // Web NEVER calls signInSilently to avoid unsolicited One Tap popups.
    // Explicit logout strictly blocks silent re-entry on all platforms.
    if (_isWeb || explicitlySignedOut) {
      _setState(SessionBootstrapState.signedOut, message: null);
      return _bootstrapState;
    }

    // One-time Build 9 iOS migration tombstone: strictly ONCE per install/scope.
    final bool migrationAttempted = await _readMigrationAttemptedBestEffort();
    if (_isStale(epoch)) return _bootstrapState;
    if (migrationAttempted) {
      _setState(SessionBootstrapState.signedOut, message: null);
      return _bootstrapState;
    }

    // Native iOS Build 9 one-time migration when persisted store is empty.
    final GoogleSilentAuthResult googleResult =
        await _googleAdapter.requestSilentIdToken(forceRefresh: false);
    if (_isStale(epoch)) return _bootstrapState;

    if (googleResult.isTransientError) {
      // Do NOT mark migration attempted on transient offline error so retry can succeed.
      _setState(
        SessionBootstrapState.transientOfflineError,
        message:
            'We couldn\u2019t reconnect your session right now. Check your connection and try again.',
      );
      return _bootstrapState;
    }

    final String? idToken = googleResult.idToken?.trim();
    if (idToken == null || idToken.isEmpty) {
      await _markMigrationAttemptedBestEffort();
      if (_isStale(epoch)) return _bootstrapState;
      _setState(SessionBootstrapState.signedOut, message: null);
      return _bootstrapState;
    }

    final AuthResult exchangeResult =
        await _authService.googleSignIn(idToken: idToken);
    if (_isStale(epoch)) return _bootstrapState;

    if (exchangeResult.isTransientFailure) {
      // Do NOT mark migration attempted on transient network error.
      _setState(
        SessionBootstrapState.transientOfflineError,
        message:
            'We couldn\u2019t reach Peel Studio right now. Check your connection and try again.',
      );
      return _bootstrapState;
    }

    final AuthSession? migrated = exchangeResult.session;
    if (exchangeResult.isAuthenticated &&
        migrated != null &&
        PersistedSessionStore.isEligibleForPersistence(migrated)) {
      final DateTime nowUtc = _now().toUtc();
      await _saveSessionBestEffort(migrated, sessionStartedAtUtc: nowUtc);
      await _markMigrationAttemptedBestEffort();
      if (_isStale(epoch)) return _bootstrapState;
      _sessionStartedAtUtc = nowUtc;
      _resetRefreshBackoff();
      _controller.setAuthenticatedSession(migrated);
      _scheduleNearExpiryRefresh(migrated);
      _setState(SessionBootstrapState.authenticated, message: null);
      return _bootstrapState;
    }

    // Definitive non-transient rejection or ineligible account: mark migration done.
    await _markMigrationAttemptedBestEffort();
    if (_isStale(epoch)) return _bootstrapState;
    _setState(
      SessionBootstrapState.signedOut,
      message: exchangeResult.isAuthRejected ? exchangeResult.message : null,
    );
    return _bootstrapState;
  }

  Future<SessionBootstrapState> _handleFoundRecordColdStart({
    required int epoch,
    required PersistedSessionRecord record,
  }) async {
    final bool isUnexpired = _isStrictlyUnexpired(record.session);
    // On Web, keep a valid session for its FULL remaining TTL (now < expiresAt).
    // On native iOS, proactively renew when expired or within refreshLeadTime.
    final bool shouldRenewInsteadOfValidate =
        _isWeb ? !isUnexpired : _isExpiredOrNearExpiry(record.session);

    if (!shouldRenewInsteadOfValidate) {
      final AuthResult fetchResult = await _authService.fetchSession(
        sessionToken: record.session.accessToken,
      );
      if (_isStale(epoch)) return _bootstrapState;

      if (fetchResult.isAuthenticated && fetchResult.session != null) {
        final AuthSession verified = fetchResult.session!;
        if (verified.userId != record.session.userId ||
            verified.tenantId != record.session.tenantId ||
            !PersistedSessionStore.isEligibleForPersistence(verified)) {
          await _clearSessionBestEffort(markExplicitLogout: false);
          await _markMigrationAttemptedBestEffort();
          if (_isStale(epoch)) return _bootstrapState;
          _setState(
            SessionBootstrapState.signedOut,
            message: 'Account mismatch detected. Please sign in again.',
          );
          return _bootstrapState;
        }

        await _saveSessionBestEffort(
          verified,
          sessionStartedAtUtc: record.sessionStartedAtUtc,
        );
        if (_isStale(epoch)) return _bootstrapState;
        _sessionStartedAtUtc = record.sessionStartedAtUtc;
        _resetRefreshBackoff();
        _controller.setAuthenticatedSession(verified);
        _scheduleNearExpiryRefresh(verified);
        _setState(SessionBootstrapState.authenticated, message: null);
        return _bootstrapState;
      }

      if (fetchResult.isTransientFailure) {
        _setState(
          SessionBootstrapState.transientOfflineError,
          message:
              'We couldn\u2019t reach Peel Studio right now. Check your connection and try again.',
        );
        return _bootstrapState;
      }

      if (fetchResult.isAuthRejected) {
        // Unexpired HTTP 401 or 403 from /api/v1/auth/session is genuine
        // server-side revocation/invalidation — NEVER silently reauthorize!
        if (_isStrictlyUnexpired(record.session) ||
            fetchResult.failureKind == AuthFailureKind.forbidden) {
          await _clearSessionBestEffort(markExplicitLogout: false);
          await _markMigrationAttemptedBestEffort();
          if (_isStale(epoch)) return _bootstrapState;
          _setState(
            SessionBootstrapState.signedOut,
            message: fetchResult.message,
          );
          return _bootstrapState;
        }
        // Only if the token actually expired while fetchSession was in flight
        // and returned 401 do we fall through to silent renewal below.
      } else {
        if (!fetchResult.isBackendConfigured) {
          _setState(SessionBootstrapState.signedOut, message: null);
        } else {
          _setState(
            SessionBootstrapState.transientOfflineError,
            message:
                'We couldn\u2019t verify your session right now. Please try again.',
          );
        }
        return _bootstrapState;
      }
    }

    // Silent Google renewal on cold start (expired on Web/native, or native near-expiry).
    if (_isWeb) {
      await _clearSessionBestEffort(markExplicitLogout: false);
      await _markMigrationAttemptedBestEffort();
      if (_isStale(epoch)) return _bootstrapState;
      _setState(
        SessionBootstrapState.signedOut,
        message: 'Your session expired. Sign in again to continue.',
      );
      return _bootstrapState;
    }

    final GoogleSilentAuthResult googleResult =
        await _googleAdapter.requestSilentIdToken(forceRefresh: true);
    if (_isStale(epoch)) return _bootstrapState;

    if (googleResult.isTransientError) {
      _setState(
        SessionBootstrapState.transientOfflineError,
        message:
            'We couldn\u2019t renew your session right now. Check your connection and try again.',
      );
      return _bootstrapState;
    }

    final String? idToken = googleResult.idToken?.trim();
    if (idToken == null || idToken.isEmpty) {
      await _clearSessionBestEffort(markExplicitLogout: false);
      await _markMigrationAttemptedBestEffort();
      if (_isStale(epoch)) return _bootstrapState;
      _setState(
        SessionBootstrapState.signedOut,
        message: 'Your session expired. Sign in again to continue.',
      );
      return _bootstrapState;
    }

    final AuthResult exchangeResult =
        await _authService.googleSignIn(idToken: idToken);
    if (_isStale(epoch)) return _bootstrapState;

    if (exchangeResult.isTransientFailure) {
      _setState(
        SessionBootstrapState.transientOfflineError,
        message:
            'We couldn\u2019t reach Peel Studio right now. Check your connection and try again.',
      );
      return _bootstrapState;
    }

    final AuthSession? renewed = exchangeResult.session;
    if (exchangeResult.isAuthenticated && renewed != null) {
      if (renewed.userId != record.session.userId ||
          renewed.tenantId != record.session.tenantId ||
          !PersistedSessionStore.isEligibleForPersistence(renewed)) {
        await _clearSessionBestEffort(markExplicitLogout: false);
        await _markMigrationAttemptedBestEffort();
        if (_isStale(epoch)) return _bootstrapState;
        _setState(
          SessionBootstrapState.signedOut,
          message: 'Google account changed. Please sign in again.',
        );
        return _bootstrapState;
      }

      await _saveSessionBestEffort(
        renewed,
        sessionStartedAtUtc: record.sessionStartedAtUtc,
      );
      if (_isStale(epoch)) return _bootstrapState;
      _sessionStartedAtUtc = record.sessionStartedAtUtc;
      _resetRefreshBackoff();
      _controller.setAuthenticatedSession(renewed);
      _scheduleNearExpiryRefresh(renewed);
      _setState(SessionBootstrapState.authenticated, message: null);
      return _bootstrapState;
    }

    if (exchangeResult.isAuthRejected) {
      await _clearSessionBestEffort(markExplicitLogout: false);
      await _markMigrationAttemptedBestEffort();
      if (_isStale(epoch)) return _bootstrapState;
      _setState(
        SessionBootstrapState.signedOut,
        message: exchangeResult.message,
      );
      return _bootstrapState;
    }

    _setState(
      SessionBootstrapState.transientOfflineError,
      message:
          'We couldn\u2019t renew your session right now. Please try again.',
    );
    return _bootstrapState;
  }

  Future<bool> _refreshActiveSession() {
    final Future<bool>? existing = _inFlightRefresh;
    if (existing != null) {
      return existing;
    }
    final Future<bool> run = _performActiveSessionRefresh();
    _inFlightRefresh = run;
    _safeNotifyListeners();
    run.whenComplete(() {
      if (identical(_inFlightRefresh, run)) {
        _inFlightRefresh = null;
        _safeNotifyListeners();
      }
    });
    return run;
  }

  Future<bool> _performActiveSessionRefresh() async {
    final int epoch = _sessionEpoch;
    final AuthSession? current = _controller.authSession;
    if (_isStale(epoch) ||
        current == null ||
        !_controller.isGoogleBetaSession ||
        _controller.isReviewerDemoSession ||
        !PersistedSessionStore.isEligibleForPersistence(current)) {
      return false;
    }

    if (_isWeb) {
      // On Web, keep a valid session for its FULL remaining TTL (now < expiresAt).
      // Never sign out early within refreshLeadTime and never call signInSilently.
      if (_isStrictlyUnexpired(current)) {
        return true;
      }
      await _expireActiveSession(
        epoch: epoch,
        message: 'Your session expired. Sign in again to continue.',
      );
      return false;
    }

    // Native iOS active-session refresh: only renew when expired or within refreshLeadTime.
    if (!_isExpiredOrNearExpiry(current)) {
      return true;
    }

    final GoogleSilentAuthResult googleResult =
        await _googleAdapter.requestSilentIdToken(forceRefresh: true);
    if (_isStale(epoch)) return false;

    if (googleResult.isTransientError) {
      // Retain working session and back off cleanly (never a busy timer loop).
      _scheduleBackoffRetryIfUnexpired(current);
      return false;
    }

    final String? idToken = googleResult.idToken?.trim();
    if (idToken == null || idToken.isEmpty) {
      if (!_isStrictlyUnexpired(current)) {
        await _expireActiveSession(
          epoch: epoch,
          message: 'Your session expired. Sign in again to continue.',
        );
      } else {
        _scheduleBackoffRetryIfUnexpired(current);
      }
      return false;
    }

    final AuthResult exchangeResult =
        await _authService.googleSignIn(idToken: idToken);
    if (_isStale(epoch)) return false;

    if (exchangeResult.isTransientFailure) {
      // Retain working session and back off cleanly.
      _scheduleBackoffRetryIfUnexpired(current);
      return false;
    }

    final AuthSession? renewed = exchangeResult.session;
    if (exchangeResult.isAuthenticated && renewed != null) {
      if (renewed.userId != current.userId ||
          renewed.tenantId != current.tenantId ||
          !PersistedSessionStore.isEligibleForPersistence(renewed)) {
        await _expireActiveSession(
          epoch: epoch,
          message: 'Google account changed. Please sign in again.',
        );
        return false;
      }

      final bool updated = _controller.updateSameUserRefreshedSession(renewed);
      if (!updated) return false;

      final DateTime startedAt = _sessionStartedAtUtc ?? _now().toUtc();
      await _saveSessionBestEffort(renewed, sessionStartedAtUtc: startedAt);
      if (_isStale(epoch)) return false;
      _resetRefreshBackoff();
      _scheduleNearExpiryRefresh(renewed);
      return true;
    }

    if (exchangeResult.isAuthRejected) {
      await _expireActiveSession(
        epoch: epoch,
        message: exchangeResult.message,
      );
      return false;
    }

    _scheduleBackoffRetryIfUnexpired(current);
    return false;
  }

  Future<void> _expireActiveSession({
    required int epoch,
    required String message,
  }) async {
    if (_isStale(epoch)) return;
    ++_sessionEpoch;
    _cancelRefreshTimer();
    _resetRefreshBackoff();
    _sessionStartedAtUtc = null;
    await _clearSessionBestEffort(markExplicitLogout: false);
    await _markMigrationAttemptedBestEffort();
    if (_isDisposed) return;
    _controller.signOut();
    _setState(SessionBootstrapState.signedOut, message: message);
  }

  void _scheduleNearExpiryRefresh(AuthSession session) {
    _cancelRefreshTimer();
    // Web NEVER schedules an early near-expiry sign-out/refresh timer.
    if (_isDisposed ||
        _isWeb ||
        !enablePeriodicTimer ||
        !_authService.isConfigured) {
      return;
    }
    final DateTime? expiresAtUtc = _parseUtc(session.expiresAt);
    if (expiresAtUtc == null) {
      return;
    }
    final Duration remaining = expiresAtUtc.difference(_now().toUtc());
    Duration delay = remaining - refreshLeadTime;
    if (delay <= Duration.zero) {
      delay = _consumeNextBackoffDelay();
    } else if (delay > _maxTimerDelay) {
      delay = _maxTimerDelay;
    }
    final int scheduledEpoch = _sessionEpoch;
    _refreshTimer = Timer(delay, () {
      if (_isStale(scheduledEpoch)) return;
      unawaited(_refreshActiveSession());
    });
  }

  void _scheduleBackoffRetryIfUnexpired(AuthSession session) {
    _cancelRefreshTimer();
    if (_isDisposed ||
        _isWeb ||
        !enablePeriodicTimer ||
        !_authService.isConfigured) {
      return;
    }
    if (!_isStrictlyUnexpired(session)) {
      return;
    }
    final Duration delay = _consumeNextBackoffDelay();
    final int scheduledEpoch = _sessionEpoch;
    _refreshTimer = Timer(delay, () {
      if (_isStale(scheduledEpoch)) return;
      unawaited(_refreshActiveSession());
    });
  }

  Duration _consumeNextBackoffDelay() {
    final int idx =
        _refreshBackoffIndex.clamp(0, _refreshBackoffDelays.length - 1);
    final Duration delay = _refreshBackoffDelays[idx];
    if (_refreshBackoffIndex < _refreshBackoffDelays.length) {
      _refreshBackoffIndex++;
    }
    _lastScheduledBackoffDelay = delay;
    return delay;
  }

  void _resetRefreshBackoff() {
    _refreshBackoffIndex = 0;
    _lastScheduledBackoffDelay = null;
  }

  void _cancelRefreshTimer() {
    _refreshTimer?.cancel();
    _refreshTimer = null;
  }

  bool _isStrictlyUnexpired(AuthSession session) {
    final DateTime? expiresAtUtc = _parseUtc(session.expiresAt);
    if (expiresAtUtc == null) {
      return false;
    }
    return _now().toUtc().isBefore(expiresAtUtc);
  }

  bool _isExpiredOrNearExpiry(AuthSession session) {
    final DateTime? expiresAtUtc = _parseUtc(session.expiresAt);
    if (expiresAtUtc == null) {
      return true;
    }
    final DateTime threshold = _now().toUtc().add(refreshLeadTime);
    return !expiresAtUtc.isAfter(threshold);
  }

  DateTime? _parseUtc(String? raw) {
    if (raw == null) return null;
    final String trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    return DateTime.tryParse(trimmed)?.toUtc();
  }

  bool _isStale(int epoch) => _isDisposed || epoch != _sessionEpoch;

  void _setState(SessionBootstrapState next, {required String? message}) {
    if (_isDisposed) return;
    _bootstrapState = next;
    _statusMessage = message;
    _safeNotifyListeners();
  }

  void _safeNotifyListeners() {
    if (_isDisposed) return;
    notifyListeners();
  }

  Future<void> _saveAppleSessionBestEffort(
    AuthSession session, {
    DateTime? sessionStartedAtUtc,
  }) async {
    final PersistedSessionStore? store = _appleStore;
    if (store == null) return;
    try {
      await store.saveVerifiedSession(
        session,
        sessionStartedAtUtc: sessionStartedAtUtc,
      );
    } catch (_) {
      // Best-effort secure storage write; do not crash active session.
    }
  }

  Future<void> _clearAppleSessionBestEffort({
    required bool markExplicitLogout,
  }) async {
    final PersistedSessionStore? store = _appleStore;
    if (store == null) return;
    try {
      await store.clearSession(markExplicitLogout: markExplicitLogout);
    } catch (_) {
      // Best-effort secure storage clear.
    }
  }

  Future<void> _saveSessionBestEffort(
    AuthSession session, {
    DateTime? sessionStartedAtUtc,
  }) async {
    try {
      await _store.saveVerifiedSession(
        session,
        sessionStartedAtUtc: sessionStartedAtUtc,
      );
    } catch (_) {
      // Best-effort secure storage write; do not crash active session.
    }
  }

  Future<void> _clearSessionBestEffort({
    required bool markExplicitLogout,
  }) async {
    try {
      await _store.clearSession(markExplicitLogout: markExplicitLogout);
    } catch (_) {
      // Best-effort secure storage clear.
    }
  }

  Future<bool> _readMigrationAttemptedBestEffort() async {
    try {
      return await _store.readMigrationAttempted();
    } catch (_) {
      // Fail closed (do not silently re-enter) if storage read fails unexpectedly.
      return true;
    }
  }

  Future<void> _markMigrationAttemptedBestEffort() async {
    try {
      await _store.markMigrationAttempted();
    } catch (_) {
      // Best-effort tombstone write.
    }
  }
}
