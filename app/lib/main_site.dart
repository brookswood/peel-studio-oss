import 'dart:async';

import 'package:flutter/material.dart';

import 'screens/editor_screen.dart';
import 'screens/projects_home_screen.dart';
import 'services/auth_service.dart';
import 'services/generate_service.dart';
import 'site/site_browser_bridge.dart';
import 'state/studio_controller.dart';
import 'state/theme_controller.dart';
import 'theme/peel_theme.dart';
import 'widgets/peel_logo_mark.dart';
import 'widgets/settings_sheet.dart';

/// Web-only production entrypoint for `peel.pvitt.com` (`flutter build web -t lib/main_site.dart --base-href /`).
///
/// Boots against the same-origin session gateway (`/web/auth/session` and
/// `/web/auth/logout`), redirects unauthorized visitors to `/landing`, and
/// unlocks the full local layered editor for signed-in invited Google accounts
/// with zero private-backend AI or quota calls.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final ThemeController themeController = ThemeController();
  try {
    await themeController.load().timeout(const Duration(milliseconds: 500));
  } catch (_) {
    // Fallback safely to System if storage stalls or fails.
  }
  runApp(PeelSiteApp(themeController: themeController));
}

enum _SiteGateState {
  checking,
  authenticated,
  connectionError,
  redirecting,
}

enum _SiteRoute {
  projectsHome,
  editor,
}

/// Production web-site shell for `peel.pvitt.com`.
class PeelSiteApp extends StatefulWidget {
  const PeelSiteApp({
    super.key,
    this.bridge,
    this.controller,
    this.themeController,
    this.themePreferenceStore,
    this.imagePickerCallback,
    this.sessionRecheckTrigger,
  });

  static const String landingPath = '/landing';
  static const String privacyPath = '/privacy';
  static const String termsPath = '/terms';
  static const String accountDisplayLabel = 'Invited Google Account';
  static const String accountSubtitle =
      'Signed in with Google \u2022 Private workspace';

  /// Injectable browser bridge for deterministic widget/unit tests.
  final SiteBrowserBridge? bridge;

  /// Optional injectable studio controller.
  final StudioController? controller;

  /// Optional injectable theme controller / preference store.
  final ThemeController? themeController;
  final ThemePreferenceStore? themePreferenceStore;

  /// Optional injectable local PNG picker for editor tests.
  final EditorImagePickerCallback? imagePickerCallback;

  /// Optional trigger stream that re-verifies `/web/auth/session` on demand.
  final Stream<void>? sessionRecheckTrigger;

  @override
  State<PeelSiteApp> createState() => _PeelSiteAppState();
}

class _PeelSiteAppState extends State<PeelSiteApp> with WidgetsBindingObserver {
  static const AuthSession _webSiteAuthSession = AuthSession(
    userId: 'web-site-session',
    tenantId: 'web-site',
    role: 'editor',
    isAdmin: false,
    authProvider: 'google_web_site',
    displayName: PeelSiteApp.accountDisplayLabel,
  );

  late final SiteBrowserBridge _bridge;
  late final StudioController _controller;
  late final ThemeController _themeController;
  late final GenerateService _disabledGenerateService;
  late final bool _ownsController;
  late final bool _ownsThemeController;

  StreamSubscription<void>? _recheckSubscription;
  _SiteGateState _gateState = _SiteGateState.checking;
  _SiteRoute _route = _SiteRoute.projectsHome;
  bool _isCheckingSession = false;
  bool _isSigningOut = false;
  bool _redirectedToLanding = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _bridge = widget.bridge ?? createSiteBrowserBridge();
    _ownsController = widget.controller == null;
    _controller = widget.controller ?? StudioController();
    _ownsThemeController = widget.themeController == null;
    _themeController = widget.themeController ??
        ThemeController(store: widget.themePreferenceStore);
    if (!_themeController.isLoaded) {
      unawaited(_themeController.load());
    }
    // Always unconfigured in site mode — zero private-backend or AI calls.
    _disabledGenerateService = GenerateService(apiBaseUrl: '');

    _recheckSubscription = widget.sessionRecheckTrigger?.listen((_) {
      unawaited(_verifySession(isInitialCheck: false));
    });

    unawaited(_verifySession(isInitialCheck: true));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _recheckSubscription?.cancel();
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
    if (state == AppLifecycleState.resumed &&
        _gateState == _SiteGateState.authenticated &&
        !_isSigningOut) {
      unawaited(_verifySession(isInitialCheck: false));
    }
  }

  Future<void> _verifySession({required bool isInitialCheck}) async {
    if (_isCheckingSession || _isSigningOut || _redirectedToLanding) {
      return;
    }
    _isCheckingSession = true;
    SiteSessionStatus status;
    try {
      status = await _bridge.checkSession();
    } catch (_) {
      status = SiteSessionStatus.transientError;
    } finally {
      _isCheckingSession = false;
    }

    if (!mounted || _isSigningOut) {
      return;
    }

    switch (status) {
      case SiteSessionStatus.authenticated:
        if (!_controller.isAuthenticated) {
          _controller.setAuthenticatedSession(_webSiteAuthSession);
        }
        if (_gateState != _SiteGateState.authenticated || isInitialCheck) {
          setState(() {
            _gateState = _SiteGateState.authenticated;
          });
        }
      case SiteSessionStatus.unauthorized:
        _redirectUnauthorized();
      case SiteSessionStatus.transientError:
        if (_gateState != _SiteGateState.authenticated) {
          setState(() {
            _gateState = _SiteGateState.connectionError;
          });
        }
    }
  }

  void _retrySessionCheck() {
    if (_isCheckingSession || _isSigningOut || _redirectedToLanding) {
      return;
    }
    setState(() {
      _gateState = _SiteGateState.checking;
    });
    unawaited(_verifySession(isInitialCheck: true));
  }

  void _redirectUnauthorized() {
    if (_redirectedToLanding) {
      return;
    }
    _redirectedToLanding = true;
    if (_controller.isAuthenticated) {
      _controller.signOut();
    }
    if (mounted) {
      setState(() {
        _route = _SiteRoute.projectsHome;
        _gateState = _SiteGateState.redirecting;
      });
    }
    _bridge.replaceLocation(PeelSiteApp.landingPath);
  }

  Future<void> _handleSignOut() async {
    if (_isSigningOut) {
      return;
    }
    _isSigningOut = true;
    try {
      await _bridge.logout();
    } catch (_) {
      // Proceed with local cleanup and landing redirect even if network fails.
    }
    _controller.signOut();
    _redirectedToLanding = true;
    if (mounted) {
      setState(() {
        _route = _SiteRoute.projectsHome;
        _gateState = _SiteGateState.redirecting;
      });
    }
    _bridge.replaceLocation(PeelSiteApp.landingPath);
  }

  void _openPrivacyPolicy() {
    _bridge.openLegalPath(PeelSiteApp.privacyPath);
  }

  void _openTermsOfService() {
    _bridge.openLegalPath(PeelSiteApp.termsPath);
  }

  void _navigateTo(_SiteRoute next) {
    if (_gateState != _SiteGateState.authenticated ||
        !_controller.isAuthenticated) {
      return;
    }
    setState(() {
      _route = next;
    });
  }

  void _openStudioSettings(BuildContext context) {
    unawaited(
      showStudioSettingsSheet(
        context: context,
        themeController: _themeController,
        accountLabel: PeelSiteApp.accountDisplayLabel,
        accountSubtitle: 'Signed in with Google',
        onOpenPrivacyPolicy: _openPrivacyPolicy,
        onOpenTermsOfService: _openTermsOfService,
        onSignOut: _handleSignOut,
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

  Widget _buildGateStatusView(
    BuildContext context, {
    required Key viewKey,
    required String message,
  }) {
    final PeelPalette peel = context.peel;
    return Scaffold(
      key: viewKey,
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
                          message,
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

  Widget _buildConnectionErrorView(BuildContext context) {
    final PeelPalette peel = context.peel;
    return Scaffold(
      key: const Key('site-session-error-view'),
      backgroundColor: peel.studioBackdrop,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 32),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 400),
              child: Card(
                color: peel.studioSurface,
                child: Padding(
                  padding: const EdgeInsets.all(28),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      const PeelLogoMark(size: 64),
                      const SizedBox(height: 20),
                      Icon(
                        Icons.wifi_off_rounded,
                        size: 32,
                        color: peel.secondaryInk,
                        semanticLabel: 'Connection error',
                      ),
                      const SizedBox(height: 14),
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          'Unable to verify your session',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            color: peel.primaryInk,
                            fontSize: 17,
                            fontWeight: FontWeight.w700,
                            height: 1.3,
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        'Check your internet connection and try again. '
                        'Your session was not signed out.',
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          color: peel.secondaryInk,
                          fontSize: 14,
                          height: 1.45,
                        ),
                      ),
                      const SizedBox(height: 22),
                      SizedBox(
                        width: double.infinity,
                        child: FilledButton(
                          key: const Key('site-session-retry-button'),
                          onPressed: _retrySessionCheck,
                          style: FilledButton.styleFrom(
                            backgroundColor: peel.peelGold,
                            foregroundColor: peel.onPeelGold,
                            minimumSize: const Size(double.infinity, 48),
                          ),
                          child: const Text('Retry'),
                        ),
                      ),
                      const SizedBox(height: 8),
                      SizedBox(
                        width: double.infinity,
                        child: TextButton(
                          key: const Key('site-session-signin-button'),
                          onPressed: _redirectUnauthorized,
                          style: TextButton.styleFrom(
                            foregroundColor: peel.secondaryInk,
                            minimumSize: const Size(double.infinity, 44),
                          ),
                          child: const Text('Go to Sign-In'),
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

  Widget _buildCurrentScreen(BuildContext context) {
    switch (_gateState) {
      case _SiteGateState.checking:
        return _buildGateStatusView(
          context,
          viewKey: const Key('site-session-checking-view'),
          message: 'Checking your Peel Studio session\u2026',
        );
      case _SiteGateState.connectionError:
        return _buildConnectionErrorView(context);
      case _SiteGateState.redirecting:
        return _buildGateStatusView(
          context,
          viewKey: const Key('site-session-redirecting-view'),
          message: 'Redirecting to Peel Studio\u2026',
        );
      case _SiteGateState.authenticated:
        if (!_controller.isAuthenticated) {
          return _buildGateStatusView(
            context,
            viewKey: const Key('site-session-redirecting-view'),
            message: 'Redirecting to Peel Studio\u2026',
          );
        }
        switch (_route) {
          case _SiteRoute.projectsHome:
            return ProjectsHomeScreen(
              controller: _controller,
              generateService: _disabledGenerateService,
              hideAiAndQuota: true,
              accountSubtitle: PeelSiteApp.accountSubtitle,
              onOpenEditor: () => _navigateTo(_SiteRoute.editor),
              onOpenIntake: () {},
              onSignOut: _handleSignOut,
              onOpenSettings: () => _openStudioSettings(context),
            );
          case _SiteRoute.editor:
            return EditorScreen(
              controller: _controller,
              generateService: _disabledGenerateService,
              hideAiAndQuota: true,
              signOutLabel: 'Sign Out',
              onOpenPrivacyPolicy: _openPrivacyPolicy,
              onOpenTermsOfService: _openTermsOfService,
              imagePickerCallback: widget.imagePickerCallback,
              onBackToProjects: () => _navigateTo(_SiteRoute.projectsHome),
              onReturnToSignIn: _handleSignOut,
              onOpenSettings: () => _openStudioSettings(context),
            );
        }
    }
  }
}
