import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_sign_in/google_sign_in.dart';

import 'screens/editor_screen.dart';
import 'screens/intake_screen.dart';
import 'screens/projects_home_screen.dart';
import 'screens/sign_in_screen.dart';
import 'services/apple_auth_adapter.dart';
import 'services/auth_service.dart';
import 'services/generate_service.dart';
import 'services/persisted_session_store.dart';
import 'services/session_manager.dart';
import 'services/session_storage.dart';
import 'state/studio_controller.dart';
import 'state/theme_controller.dart';
import 'theme/peel_theme.dart';
import 'widgets/peel_logo_mark.dart';
import 'widgets/settings_sheet.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final ThemeController themeController = ThemeController();
  try {
    await themeController.load().timeout(const Duration(milliseconds: 500));
  } catch (_) {
    // Fallback safely to System if storage stalls or fails.
  }
  runApp(PeelStudioApp(themeController: themeController));
}

enum _StudioRoute {
  signIn,
  projectsHome,
  intake,
  editor,
}

class _PluginGoogleSilentAuthAdapter implements GoogleSilentAuthAdapter {
  _PluginGoogleSilentAuthAdapter({
    required bool isWeb,
    required String Function() resolveClientId,
    required GoogleSignIn? Function() getGoogleSignIn,
    required void Function(GoogleSignIn instance) setGoogleSignIn,
  })  : _isWeb = isWeb,
        _resolveClientId = resolveClientId,
        _getGoogleSignIn = getGoogleSignIn,
        _setGoogleSignIn = setGoogleSignIn;

  final bool _isWeb;
  final String Function() _resolveClientId;
  final GoogleSignIn? Function() _getGoogleSignIn;
  final void Function(GoogleSignIn instance) _setGoogleSignIn;

  GoogleSignIn? _ensureGoogleSignIn() {
    final GoogleSignIn? existing = _getGoogleSignIn();
    if (existing != null) {
      return existing;
    }
    final String clientId = _resolveClientId();
    if (clientId.isEmpty) {
      return null;
    }
    final GoogleSignIn created = GoogleSignIn(
      scopes: const <String>['email', 'profile'],
      clientId: clientId,
    );
    _setGoogleSignIn(created);
    return created;
  }

  @override
  Future<GoogleSilentAuthResult> requestSilentIdToken({
    required bool forceRefresh,
  }) async {
    // On Web, NEVER call signInSilently to avoid unsolicited One Tap UI popups.
    if (_isWeb) {
      return const GoogleSilentAuthResult.noAccount();
    }
    final GoogleSignIn? googleSignIn = _ensureGoogleSignIn();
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
      final String? rawIdToken = auth.idToken;
      final String? cleanIdToken =
          (rawIdToken != null && rawIdToken.trim().isNotEmpty)
              ? rawIdToken.trim()
              : null;
      if (cleanIdToken == null) {
        return const GoogleSilentAuthResult.noAccount();
      }
      return GoogleSilentAuthResult.token(cleanIdToken);
    } on MissingPluginException {
      return const GoogleSilentAuthResult.noAccount();
    } on PlatformException catch (error) {
      final String code = error.code.toLowerCase();
      final String message = (error.message ?? '').toLowerCase();
      if (code.contains('sign_in_required') ||
          code.contains('sign_in_canceled') ||
          code.contains('canceled') ||
          code.contains('cancelled') ||
          code.contains('no_account') ||
          message.contains('hasnoauthinkeychain') ||
          message.contains('sign_in_required') ||
          message.contains('sign in required') ||
          message.contains('no current user')) {
        return const GoogleSilentAuthResult.noAccount();
      }
      if (code.contains('network') ||
          code.contains('timeout') ||
          code.contains('offline') ||
          code.contains('unavailable') ||
          message.contains('network') ||
          message.contains('offline') ||
          message.contains('timed out')) {
        return const GoogleSilentAuthResult.transientError();
      }
      return const GoogleSilentAuthResult.noAccount();
    } on TimeoutException {
      return const GoogleSilentAuthResult.transientError();
    } catch (_) {
      return const GoogleSilentAuthResult.transientError();
    }
  }

  @override
  Future<void> signOutBestEffort() async {
    try {
      await _getGoogleSignIn()?.signOut();
    } catch (_) {
      // Ignore Google sign-out errors when offline or unconfigured.
    }
  }
}

class PeelStudioApp extends StatefulWidget {
  const PeelStudioApp({
    super.key,
    this.controller,
    this.authService,
    this.betaAuthService,
    this.appleSignInAdapter,
    this.isIosOverride,
    this.generateService,
    this.imagePickerCallback,
    this.googleIdTokenProvider,
    this.googleClientIdOverride,
    this.googleSignInInvoker,
    this.isWebOverride,
    this.webGoogleAccountStream,
    this.webGoogleButtonBuilder,
    this.sessionKeyValueStore,
    this.googleSilentAuthAdapter,
    this.clockNow,
    this.enableAutoRestore = true,
    this.themeController,
    this.themePreferenceStore,
  });

  final StudioController? controller;
  final AuthService? authService;
  final AuthService? betaAuthService;
  final AppleSignInAdapter? appleSignInAdapter;
  final bool? isIosOverride;
  final GenerateService? generateService;
  final ImagePickerCallback? imagePickerCallback;
  final Future<String?> Function()? googleIdTokenProvider;
  final String? googleClientIdOverride;
  final Future<String?> Function(String clientId)? googleSignInInvoker;

  /// Optional test overrides for deterministic Web GIS testing on non-Web VMs.
  final bool? isWebOverride;
  final Stream<GoogleSignInAccount?>? webGoogleAccountStream;
  final Widget Function()? webGoogleButtonBuilder;

  /// Optional injectable session persistence & silent renewal dependencies.
  final SessionKeyValueStore? sessionKeyValueStore;
  final GoogleSilentAuthAdapter? googleSilentAuthAdapter;
  final ClockNow? clockNow;
  final bool enableAutoRestore;

  /// Optional injectable theme controller / preference store for appearance settings.
  final ThemeController? themeController;
  final ThemePreferenceStore? themePreferenceStore;

  @override
  State<PeelStudioApp> createState() => _PeelStudioAppState();
}

class _PeelStudioAppState extends State<PeelStudioApp>
    with WidgetsBindingObserver {
  static const String _googleClientId = String.fromEnvironment(
    'PEEL_GOOGLE_CLIENT_ID',
    defaultValue: '',
  );

  late final StudioController _controller;
  late final AuthService _authService;
  late final AuthService _betaAuthService;
  late final GenerateService _generateService;
  late final PersistedSessionStore _persistedSessionStore;
  late final PersistedSessionStore _appleSessionStore;
  late final GoogleSilentAuthAdapter _googleSilentAuthAdapter;
  late final AppleSignInAdapter _appleSignInAdapter;
  late final SessionManager _sessionManager;
  late final ThemeController _themeController;
  late final bool _ownsController;
  late final bool _ownsThemeController;
  GoogleSignIn? _googleSignIn;
  StreamSubscription<GoogleSignInAccount?>? _webGoogleUserSub;
  final StreamController<String?> _webGoogleIdTokenController =
      StreamController<String?>.broadcast();
  bool _webGoogleInitialized = false;
  _StudioRoute _route = _StudioRoute.signIn;
  int _authNavigationEpoch = 0;
  String? _pendingEditorLayerEditJobId;
  Timer? _quotaResetTimer;
  String? _scheduledResetAt;

  bool get _isWeb => widget.isWebOverride ?? kIsWeb;

  bool get _isIos =>
      widget.isIosOverride ??
      (!_isWeb && defaultTargetPlatform == TargetPlatform.iOS);

  String get _resolvedGoogleClientId =>
      (widget.googleClientIdOverride ?? _googleClientId).trim();

  bool get _isWebGoogleConfigured =>
      _isWeb &&
      _authService.isConfigured &&
      _resolvedGoogleClientId.isNotEmpty;

  bool get _hasLegacyAuthTestStubs =>
      widget.googleIdTokenProvider != null ||
      widget.googleSignInInvoker != null ||
      widget.webGoogleAccountStream != null ||
      widget.webGoogleButtonBuilder != null;

  bool get _hasExplicitSessionTestDeps =>
      widget.sessionKeyValueStore != null ||
      widget.googleSilentAuthAdapter != null;

  bool get _shouldAutoRestore {
    if (!widget.enableAutoRestore) {
      return false;
    }
    if (!_authService.isConfigured && !_betaAuthService.isConfigured) {
      return false;
    }
    if (_hasExplicitSessionTestDeps) {
      return true;
    }
    if (_hasLegacyAuthTestStubs) {
      return false;
    }
    // Production session persistence: enabled whenever beta auth is configured
    // (Apple Beta sessions) or when Google auth + Google client ID are configured.
    return _betaAuthService.isConfigured ||
        (_authService.isConfigured && _resolvedGoogleClientId.isNotEmpty);
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _ownsController = widget.controller == null;
    _controller = widget.controller ?? StudioController();
    _ownsThemeController = widget.themeController == null;
    _themeController = widget.themeController ??
        ThemeController(store: widget.themePreferenceStore);
    if (!_themeController.isLoaded) {
      unawaited(_themeController.load());
    }
    _authService = widget.authService ?? AuthService();
    _betaAuthService = widget.betaAuthService ?? AuthService.betaAuth();
    _generateService = widget.generateService ??
        GenerateService(apiBaseUrl: _authService.apiBaseUrl);
    final SessionKeyValueStore kvStore =
        widget.sessionKeyValueStore ?? SecureSessionKeyValueStore();
    _persistedSessionStore = PersistedSessionStore(
      store: kvStore,
      apiBaseUrl: _authService.apiBaseUrl,
      googleClientId: _resolvedGoogleClientId,
      now: widget.clockNow,
    );
    _appleSessionStore = PersistedSessionStore.forApple(
      store: kvStore,
      betaAuthBaseUrl: _betaAuthService.apiBaseUrl,
      now: widget.clockNow,
    );
    _googleSilentAuthAdapter = widget.googleSilentAuthAdapter ??
        _PluginGoogleSilentAuthAdapter(
          isWeb: _isWeb,
          resolveClientId: () => _resolvedGoogleClientId,
          getGoogleSignIn: () => _googleSignIn,
          setGoogleSignIn: (GoogleSignIn instance) {
            _googleSignIn = instance;
          },
        );
    _appleSignInAdapter =
        widget.appleSignInAdapter ?? const DefaultAppleSignInAdapter();
    _sessionManager = SessionManager(
      controller: _controller,
      authService: _authService,
      store: _persistedSessionStore,
      googleAdapter: _googleSilentAuthAdapter,
      isWeb: _isWeb,
      now: widget.clockNow,
      enablePeriodicTimer: _shouldAutoRestore,
      betaAuthService: _betaAuthService,
      appleStore: _appleSessionStore,
      appleAdapter: _appleSignInAdapter,
    );
    _controller.addListener(_handleControllerChanged);
    _sessionManager.addListener(_handleSessionManagerChanged);

    if (_shouldAutoRestore) {
      unawaited(_sessionManager.restoreSession());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _controller.removeListener(_handleControllerChanged);
    _sessionManager.removeListener(_handleSessionManagerChanged);
    _sessionManager.dispose();
    _cancelQuotaResetTimer();
    _webGoogleUserSub?.cancel();
    _webGoogleIdTokenController.close();
    if (_ownsController) {
      _controller.dispose();
    }
    if (_ownsThemeController) {
      _themeController.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_handleAppResumed());
    }
  }

  Future<void> _handleAppResumed() async {
    if (_shouldAutoRestore) {
      final bool readyForSync = await _sessionManager.onAppResumed();
      if (!mounted) return;
      if (readyForSync) {
        _syncCloudStateIfEligible();
      }
      return;
    }
    _syncCloudStateIfEligible();
  }

  void _handleSessionManagerChanged() {
    if (!mounted) return;
    final SessionBootstrapState bootstrapState = _sessionManager.bootstrapState;

    if (bootstrapState == SessionBootstrapState.authenticated &&
        _route == _StudioRoute.signIn &&
        _controller.isAuthenticated) {
      _authNavigationEpoch++;
      setState(() {
        _pendingEditorLayerEditJobId = null;
        _route = _StudioRoute.projectsHome;
      });
      _syncCloudStateIfEligible();
      return;
    }

    if (bootstrapState == SessionBootstrapState.signedOut &&
        _route != _StudioRoute.signIn &&
        !_controller.isAuthenticated) {
      _cancelQuotaResetTimer();
      setState(() {
        _pendingEditorLayerEditJobId = null;
        _route = _StudioRoute.signIn;
      });
      return;
    }

    setState(() {});
  }

  void _handleControllerChanged() {
    final String? resetAt = _controller.quotaResetAt;
    if (!_controller.isGoogleBetaSession ||
        !_generateService.isConfigured ||
        resetAt == null) {
      _cancelQuotaResetTimer();
      return;
    }
    if (resetAt == _scheduledResetAt) {
      return;
    }
    _cancelQuotaResetTimer();
    final DateTime? parsed = DateTime.tryParse(resetAt.trim())?.toUtc();
    if (parsed == null) return;
    final Duration delay = parsed.difference(DateTime.now().toUtc());
    if (delay <= Duration.zero) {
      return;
    }
    if (delay > const Duration(days: 2)) {
      return;
    }
    _scheduledResetAt = resetAt;
    _quotaResetTimer = Timer(delay + const Duration(seconds: 1), () {
      if (!mounted) return;
      _syncQuotaIfEligible();
    });
  }

  void _cancelQuotaResetTimer() {
    _quotaResetTimer?.cancel();
    _quotaResetTimer = null;
    _scheduledResetAt = null;
  }

  void _syncQuotaIfEligible() {
    if (_controller.isGoogleBetaSession && _generateService.isConfigured) {
      unawaited(_controller.syncQuotaStatus(_generateService));
    }
  }

  void _syncCloudStateIfEligible() {
    if (_controller.isGoogleBetaSession && _generateService.isConfigured) {
      unawaited(_controller.syncQuotaStatus(_generateService));
      unawaited(_controller.syncBackgroundJobs(_generateService));
    }
  }

  /// Web-only GIS initialization: subscribes to `GoogleSignIn.onCurrentUserChanged`
  /// and strictly reads `account.authentication.idToken` (NEVER `accessToken`).
  void _ensureWebGoogleSignInInitialized() {
    if (!_isWebGoogleConfigured || _webGoogleInitialized) {
      return;
    }
    _webGoogleInitialized = true;

    final Stream<GoogleSignInAccount?> accountStream;
    if (widget.webGoogleAccountStream != null) {
      accountStream = widget.webGoogleAccountStream!;
    } else {
      _googleSignIn ??= GoogleSignIn(
        scopes: const <String>['email', 'profile'],
        clientId: _resolvedGoogleClientId,
      );
      accountStream = _googleSignIn!.onCurrentUserChanged;
      unawaited(_warmUpWebGoogleSignIn(_googleSignIn!));
    }

    _webGoogleUserSub = accountStream.listen(
      (GoogleSignInAccount? account) async {
        if (account == null) return;
        try {
          final GoogleSignInAuthentication auth = await account.authentication;
          // Strictly use idToken only — NEVER fall back to accessToken.
          final String? rawIdToken = auth.idToken;
          final String? cleanIdToken =
              (rawIdToken != null && rawIdToken.trim().isNotEmpty)
                  ? rawIdToken.trim()
                  : null;
          if (!_webGoogleIdTokenController.isClosed) {
            _webGoogleIdTokenController.add(cleanIdToken);
          }
        } catch (_) {
          if (!_webGoogleIdTokenController.isClosed) {
            _webGoogleIdTokenController.add(null);
          }
        }
      },
      onError: (Object error) {
        if (!_webGoogleIdTokenController.isClosed) {
          _webGoogleIdTokenController.add(null);
        }
      },
    );
  }

  Future<void> _warmUpWebGoogleSignIn(GoogleSignIn instance) async {
    try {
      await instance.signInSilently(suppressErrors: true);
    } catch (_) {
      // Ignore silent sign-in failures; user completes sign-in via renderButton().
    }
  }

  /// Native iOS / non-Web Google Sign-In flow (preserved unchanged with empty client ID guard).
  Future<String?> _requestGoogleIdToken() async {
    if (!_authService.isConfigured) {
      return null;
    }
    final String clientId = _resolvedGoogleClientId;
    if (clientId.isEmpty) {
      return null;
    }
    try {
      final Future<String?> Function(String clientId)? invoker =
          widget.googleSignInInvoker;
      if (invoker != null) {
        return await invoker(clientId);
      }
      _googleSignIn ??= GoogleSignIn(
        scopes: const <String>['email', 'profile'],
        clientId: clientId,
      );
      final GoogleSignInAccount? account = await _googleSignIn!.signIn();
      if (account == null) return null;
      final GoogleSignInAuthentication auth = await account.authentication;
      return auth.idToken;
    } catch (_) {
      // Fail closed whenever native Google OAuth is unconfigured or canceled.
      return null;
    }
  }

  void _navigateTo(_StudioRoute next) {
    final _StudioRoute resolved =
        (next != _StudioRoute.signIn && !_controller.isAuthenticated)
            ? _StudioRoute.signIn
            : next;
    setState(() {
      if (resolved != _StudioRoute.editor) {
        _pendingEditorLayerEditJobId = null;
      }
      _route = resolved;
    });
  }

  void _openEditorForLayerEditJob(String jobId) {
    if (!_controller.isAuthenticated) {
      _navigateTo(_StudioRoute.signIn);
      return;
    }
    setState(() {
      _pendingEditorLayerEditJobId = jobId;
      _route = _StudioRoute.editor;
    });
  }

  void _handleEnterStudio() {
    if (!_controller.isAuthenticated) {
      return;
    }
    _authNavigationEpoch++;
    final AuthSession? session = _controller.authSession;
    if (session != null &&
        (_controller.isGoogleBetaSession || _controller.isAppleBetaSession)) {
      unawaited(
        _sessionManager.onInteractiveSignInSucceeded(session),
      );
    }
    _navigateTo(_StudioRoute.projectsHome);
    _syncCloudStateIfEligible();
  }

  Future<void> _handleSignOut() async {
    final int signOutEpoch = ++_authNavigationEpoch;
    _cancelQuotaResetTimer();
    await _sessionManager.signOut();
    if (!mounted ||
        signOutEpoch != _authNavigationEpoch ||
        _controller.isAuthenticated) {
      return;
    }
    _navigateTo(_StudioRoute.signIn);
  }

  void _openStudioSettings(BuildContext context) {
    unawaited(
      showStudioSettingsSheet(
        context: context,
        themeController: _themeController,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _themeController,
      builder: (BuildContext context, Widget? child) {
        return MaterialApp(
          title: 'Peel Studio',
          debugShowCheckedModeBanner: false,
          theme: PeelTheme.light(),
          darkTheme: PeelTheme.dark(),
          themeMode: _themeController.themeMode,
          home: Builder(
            builder: (BuildContext appContext) {
              return _buildCurrentScreen(appContext);
            },
          ),
        );
      },
    );
  }

  Widget _buildRestoringView(BuildContext context) {
    final PeelPalette peel = context.peel;
    return Scaffold(
      key: const Key('session-restoring-view'),
      backgroundColor: peel.studioBackdrop,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 380),
              child: Card(
                color: peel.studioSurface,
                child: Padding(
                  padding: const EdgeInsets.all(28),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      const PeelLogoMark(size: 64),
                      const SizedBox(height: 20),
                      SizedBox(
                        width: 28,
                        height: 28,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.6,
                          color: peel.primaryInk,
                        ),
                      ),
                      const SizedBox(height: 18),
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          'Restoring your studio session...',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: peel.primaryInk,
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            height: 1.4,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildOfflineRecoveryView(BuildContext context) {
    final PeelPalette peel = context.peel;
    final bool isBusy = _sessionManager.isRefreshing;
    final String rawMessage = (_sessionManager.statusMessage ?? '').trim();
    final String displayMessage = rawMessage.isNotEmpty
        ? rawMessage
        : 'We couldn\u2019t verify your Peel Studio session because you appear to be offline. Your session is still saved on this device.';

    return Scaffold(
      key: const Key('session-offline-recovery-view'),
      backgroundColor: peel.studioBackdrop,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Card(
                color: peel.studioSurface,
                child: Padding(
                  padding: const EdgeInsets.all(28),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: <Widget>[
                      const Center(child: PeelLogoMark(size: 56)),
                      const SizedBox(height: 16),
                      Text(
                        'Connection interrupted',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: peel.primaryInk,
                          fontSize: 22,
                          fontWeight: FontWeight.w800,
                          letterSpacing: -0.4,
                        ),
                      ),
                      const SizedBox(height: 10),
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          displayMessage,
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: peel.secondaryInk,
                            fontSize: 14,
                            height: 1.45,
                          ),
                        ),
                      ),
                      const SizedBox(height: 24),
                      FilledButton(
                        key: const Key('session-retry-button'),
                        style: FilledButton.styleFrom(
                          backgroundColor: peel.peelGold,
                          foregroundColor: peel.onPeelGold,
                          minimumSize: const Size(
                            PeelTheme.minTouchTarget,
                            48,
                          ),
                        ),
                        onPressed: isBusy
                            ? null
                            : () => unawaited(_sessionManager.retryRestore()),
                        child: isBusy
                            ? SizedBox(
                                width: 20,
                                height: 20,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2.2,
                                  color: peel.onPeelGold,
                                ),
                              )
                            : const Text('Retry'),
                      ),
                      const SizedBox(height: 12),
                      OutlinedButton(
                        key: const Key('session-offline-signout-button'),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: peel.primaryInk,
                          side: BorderSide(color: peel.borderStrong),
                          minimumSize: const Size(
                            PeelTheme.minTouchTarget,
                            46,
                          ),
                        ),
                        onPressed:
                            isBusy ? null : () => unawaited(_handleSignOut()),
                        child: const Text('Sign Out'),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCurrentScreen(BuildContext context) {
    if (_shouldAutoRestore) {
      final SessionBootstrapState bootstrapState =
          _sessionManager.bootstrapState;
      if (bootstrapState == SessionBootstrapState.restoring &&
          _route == _StudioRoute.signIn) {
        return _buildRestoringView(context);
      }
      if (bootstrapState == SessionBootstrapState.transientOfflineError) {
        return _buildOfflineRecoveryView(context);
      }
    }

    final _StudioRoute effectiveRoute =
        _controller.isAuthenticated ? _route : _StudioRoute.signIn;

    switch (effectiveRoute) {
      case _StudioRoute.signIn:
        return SignInScreen(
          controller: _controller,
          authService: _authService,
          betaAuthService: _betaAuthService,
          appleSignInAdapter: _appleSignInAdapter,
          showAppleSignIn: _isIos,
          googleIdTokenProvider:
              widget.googleIdTokenProvider ?? _requestGoogleIdToken,
          isWebGoogleFlow: _isWeb,
          isWebGoogleConfigured: _isWebGoogleConfigured,
          onActivateWebGoogleSignIn: _ensureWebGoogleSignInInitialized,
          webGoogleIdTokenStream: _webGoogleIdTokenController.stream,
          webGoogleButtonBuilder: widget.webGoogleButtonBuilder,
          initialStatusMessage:
              _shouldAutoRestore ? _sessionManager.statusMessage : null,
          onEnterStudio: _handleEnterStudio,
          onOpenSettings: () => _openStudioSettings(context),
        );
      case _StudioRoute.projectsHome:
        return ProjectsHomeScreen(
          controller: _controller,
          generateService: _generateService,
          onOpenEditor: () => _navigateTo(_StudioRoute.editor),
          onOpenLayerEditJob: _openEditorForLayerEditJob,
          onOpenIntake: () => _navigateTo(_StudioRoute.intake),
          onSignOut: _handleSignOut,
          onRefreshQuota: _generateService.isConfigured
              ? () => _controller.syncQuotaStatus(_generateService)
              : null,
          onOpenSettings: () => _openStudioSettings(context),
        );
      case _StudioRoute.intake:
        return IntakeScreen(
          controller: _controller,
          generateService: _generateService,
          imagePickerCallback: widget.imagePickerCallback,
          onBackToProjects: () => _navigateTo(_StudioRoute.projectsHome),
          onOpenEditor: () => _navigateTo(_StudioRoute.editor),
        );
      case _StudioRoute.editor:
        return EditorScreen(
          controller: _controller,
          generateService: _generateService,
          initialLayerEditJobId: _pendingEditorLayerEditJobId,
          onConsumedInitialLayerEditJob: () {
            if (_pendingEditorLayerEditJobId != null) {
              setState(() => _pendingEditorLayerEditJobId = null);
            }
          },
          onBackToProjects: () => _navigateTo(_StudioRoute.projectsHome),
          onReturnToSignIn: _handleSignOut,
          onOpenSettings: () => _openStudioSettings(context),
        );
    }
  }
}
