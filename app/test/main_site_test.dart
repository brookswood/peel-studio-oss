import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/main_site.dart';
import 'package:peel_studio/screens/editor_screen.dart';
import 'package:peel_studio/screens/export_drawer.dart';
import 'package:peel_studio/screens/projects_home_screen.dart';
import 'package:peel_studio/site/site_browser_bridge.dart';
import 'package:peel_studio/state/studio_controller.dart';
import 'package:peel_studio/state/theme_controller.dart';
import 'package:peel_studio/widgets/quota_badge.dart';

class _FakeSiteBrowserBridge extends SiteBrowserBridge {
  _FakeSiteBrowserBridge({
    this.onCheckSession,
  });

  Future<SiteSessionStatus> Function()? onCheckSession;

  int checkSessionCalls = 0;
  int logoutCalls = 0;
  final List<String> replacedLocations = <String>[];
  final List<String> openedLegalPaths = <String>[];
  final List<String> callOrder = <String>[];

  @override
  Future<SiteSessionStatus> checkSession() async {
    checkSessionCalls++;
    callOrder.add('checkSession');
    final Future<SiteSessionStatus> Function()? handler = onCheckSession;
    if (handler != null) {
      return handler();
    }
    return SiteSessionStatus.unauthorized;
  }

  @override
  Future<void> logout() async {
    logoutCalls++;
    callOrder.add('logout');
  }

  @override
  void replaceLocation(String url) {
    replacedLocations.add(url);
    callOrder.add('replaceLocation:$url');
  }

  @override
  void openLegalPath(String path) {
    openedLegalPaths.add(path);
    callOrder.add('openLegalPath:$path');
  }
}

void main() {
  group('SiteBrowserBridge helpers & non-Web stub', () {
    test(
      'classifySessionResponse distinguishes authenticated, unauthorized, and transient errors',
      () {
        expect(
          classifySessionResponse(
            statusCode: 200,
            decodedJson: <String, Object?>{'authenticated': true},
          ),
          SiteSessionStatus.authenticated,
        );
        expect(
          classifySessionResponse(
            statusCode: 200,
            decodedJson: <String, Object?>{'authenticated': false},
          ),
          SiteSessionStatus.unauthorized,
        );
        expect(
          classifySessionResponse(
            statusCode: 200,
            decodedJson: <String, Object?>{'authenticated': 'true'},
          ),
          SiteSessionStatus.unauthorized,
        );
        expect(
          classifySessionResponse(
            statusCode: 401,
            decodedJson: <String, Object?>{'authenticated': true},
          ),
          SiteSessionStatus.unauthorized,
        );
        expect(
          classifySessionResponse(statusCode: 403),
          SiteSessionStatus.unauthorized,
        );
        expect(
          classifySessionResponse(statusCode: 500),
          SiteSessionStatus.transientError,
        );
        expect(
          classifySessionResponse(statusCode: 503),
          SiteSessionStatus.transientError,
        );
        expect(
          classifySessionResponse(
            statusCode: 200,
            decodedJson: const <Object?>['authenticated'],
          ),
          SiteSessionStatus.transientError,
        );
      },
    );

    test('isAuthenticatedSessionPayload strictly requires 200 and authenticated: true', () {
      expect(
        isAuthenticatedSessionPayload(
          statusCode: 200,
          decodedJson: <String, Object?>{'authenticated': true},
        ),
        isTrue,
      );
      expect(
        isAuthenticatedSessionPayload(
          statusCode: 200,
          decodedJson: <String, Object?>{'authenticated': false},
        ),
        isFalse,
      );
      expect(
        isAuthenticatedSessionPayload(
          statusCode: 200,
          decodedJson: <String, Object?>{'authenticated': 'true'},
        ),
        isFalse,
      );
      expect(
        isAuthenticatedSessionPayload(
          statusCode: 401,
          decodedJson: <String, Object?>{'authenticated': true},
        ),
        isFalse,
      );
      expect(
        isAuthenticatedSessionPayload(
          statusCode: 200,
          decodedJson: const <Object?>['authenticated'],
        ),
        isFalse,
      );
    });

    test('non-Web conditional stub fails closed', () async {
      final SiteBrowserBridge stub = createSiteBrowserBridge();
      expect(await stub.checkSession(), SiteSessionStatus.unauthorized);
      await stub.logout();
      stub.replaceLocation('/landing');
      stub.openLegalPath('/privacy');
    });
  });

  group('PeelSiteApp session gate & redirects', () {
    testWidgets(
      'shows branded loading state while checking and redirects unauthorized visitor to /landing without rendering editor',
      (WidgetTester tester) async {
        final Completer<SiteSessionStatus> sessionCompleter =
            Completer<SiteSessionStatus>();
        final _FakeSiteBrowserBridge bridge = _FakeSiteBrowserBridge(
          onCheckSession: () => sessionCompleter.future,
        );
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          PeelSiteApp(
            bridge: bridge,
            controller: controller,
            themePreferenceStore: InMemoryThemeStore(),
          ),
        );

        // Branded loading screen shown immediately; zero editor or home flash.
        expect(find.byKey(const Key('site-session-checking-view')), findsOneWidget);
        expect(find.byType(ProjectsHomeScreen), findsNothing);
        expect(find.byType(EditorScreen), findsNothing);
        expect(bridge.replacedLocations, isEmpty);

        // Unauthorized response triggers immediate redirect to /landing.
        sessionCompleter.complete(SiteSessionStatus.unauthorized);
        await tester.pump();
        await tester.pump();

        expect(bridge.checkSessionCalls, 1);
        expect(bridge.replacedLocations, <String>['/landing']);
        expect(find.byKey(const Key('site-session-redirecting-view')), findsOneWidget);
        expect(find.byType(ProjectsHomeScreen), findsNothing);
        expect(find.byType(EditorScreen), findsNothing);
        expect(controller.isAuthenticated, isFalse);
      },
    );

    testWidgets(
      'shows connection error with Retry on transient network error without redirect loop and unlocks editor on retry',
      (WidgetTester tester) async {
        int attempt = 0;
        final _FakeSiteBrowserBridge bridge = _FakeSiteBrowserBridge(
          onCheckSession: () {
            attempt++;
            if (attempt == 1) {
              return Future<SiteSessionStatus>.error(
                StateError('network error'),
              );
            }
            return Future<SiteSessionStatus>.value(
              SiteSessionStatus.authenticated,
            );
          },
        );
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          PeelSiteApp(
            bridge: bridge,
            controller: controller,
            themePreferenceStore: InMemoryThemeStore(),
          ),
        );
        await tester.pumpAndSettle();

        expect(bridge.checkSessionCalls, 1);
        expect(bridge.replacedLocations, isEmpty);
        expect(find.byKey(const Key('site-session-error-view')), findsOneWidget);
        expect(find.byKey(const Key('site-session-retry-button')), findsOneWidget);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.byType(ProjectsHomeScreen), findsNothing);
        expect(find.byType(EditorScreen), findsNothing);
        expect(controller.isAuthenticated, isFalse);

        // Tapping Retry re-checks /web/auth/session and unlocks Projects Home.
        await tester.tap(find.byKey(const Key('site-session-retry-button')));
        await tester.pumpAndSettle();

        expect(bridge.checkSessionCalls, 2);
        expect(bridge.replacedLocations, isEmpty);
        expect(find.byType(ProjectsHomeScreen), findsOneWidget);
        expect(controller.isAuthenticated, isTrue);
      },
    );

    testWidgets(
      'shows connection error on transientError status and allows optional Sign-In navigation',
      (WidgetTester tester) async {
        final _FakeSiteBrowserBridge bridge = _FakeSiteBrowserBridge(
          onCheckSession: () async => SiteSessionStatus.transientError,
        );
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          PeelSiteApp(
            bridge: bridge,
            controller: controller,
            themePreferenceStore: InMemoryThemeStore(),
          ),
        );
        await tester.pumpAndSettle();

        expect(bridge.replacedLocations, isEmpty);
        expect(find.byKey(const Key('site-session-error-view')), findsOneWidget);
        expect(find.byKey(const Key('site-session-signin-button')), findsOneWidget);

        await tester.tap(find.byKey(const Key('site-session-signin-button')));
        await tester.pump();
        await tester.pump();

        expect(bridge.replacedLocations, <String>['/landing']);
        expect(find.byKey(const Key('site-session-redirecting-view')), findsOneWidget);
        expect(controller.isAuthenticated, isFalse);
      },
    );
  });

  group('PeelSiteApp authorized web editor experience', () {
    testWidgets(
      'unlocks Projects Home, creates new design, opens Editor, toggles layers/effects, and hides AI/quota/misleading copy',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1440, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final _FakeSiteBrowserBridge bridge = _FakeSiteBrowserBridge(
          onCheckSession: () async => SiteSessionStatus.authenticated,
        );
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          PeelSiteApp(
            bridge: bridge,
            controller: controller,
            themePreferenceStore: InMemoryThemeStore(),
          ),
        );
        await tester.pumpAndSettle();

        // Authorized boot opens Projects Home directly.
        expect(find.byType(ProjectsHomeScreen), findsOneWidget);
        expect(find.text('Your Projects'), findsOneWidget);
        expect(find.text(PeelSiteApp.accountSubtitle), findsOneWidget);
        expect(bridge.replacedLocations, isEmpty);

        // Site mode uses local editor only (no private-backend Google beta or Apple/reviewer modes).
        expect(controller.isAuthenticated, isTrue);
        expect(controller.isGoogleBetaSession, isFalse);
        expect(controller.isAppleBetaSession, isFalse);
        expect(controller.isReviewerDemoSession, isFalse);

        // Zero AI / quota badge / misleading copy on Projects Home.
        expect(find.byType(QuotaBadge), findsNothing);
        expect(find.byKey(const Key('home-open-intake-button')), findsNothing);
        expect(find.textContaining('Apple'), findsNothing);
        expect(find.textContaining('Reviewer'), findsNothing);
        expect(find.textContaining('peel-review'), findsNothing);
        expect(find.textContaining('guest'), findsNothing);
        expect(find.textContaining('Local Studio'), findsNothing);

        // Create a new design from social preset picker -> opens Editor directly.
        await tester.tap(find.byKey(const Key('home-new-design-button')));
        await tester.pumpAndSettle();
        expect(find.text('Choose a Social Preset'), findsOneWidget);
        expect(find.textContaining('AI Generate'), findsNothing);

        await tester.tap(find.text('1:1 Square'));
        await tester.pumpAndSettle();

        expect(find.byType(EditorScreen), findsOneWidget);

        // Zero AI tools in desktop rail or inspector.
        expect(find.byKey(const Key('editor-rail-ai')), findsNothing);
        expect(find.byKey(const Key('mobile-nav-ai')), findsNothing);
        expect(
          find.byKey(const Key('editor-open-layer-reprompt-button')),
          findsNothing,
        );
        expect(find.text('AI Re-Prompt Layer'), findsNothing);

        // Add a text layer, toggle Layers & Effects panels.
        await tester.tap(find.byKey(const Key('editor-rail-text')));
        await tester.pumpAndSettle();
        expect(controller.activeProject!.layers, isNotEmpty);

        await tester.tap(find.byKey(const Key('editor-rail-layers')));
        await tester.pumpAndSettle();
        expect(
          find.byKey(const Key('layers-reorderable-list')),
          findsOneWidget,
        );

        await tester.tap(find.byKey(const Key('editor-rail-effects')));
        await tester.pumpAndSettle();

        // Open Export drawer and verify zero AI/quota card and truthful Sign Out label.
        await tester.tap(find.byKey(const Key('editor-export-button')));
        await tester.pumpAndSettle();

        expect(find.byType(ExportDrawerSheet), findsOneWidget);
        expect(find.text('AI Quota & Studio Limits'), findsNothing);
        expect(find.text('Return to Sign-In'), findsNothing);
        expect(find.text('Sign Out'), findsOneWidget);
        expect(find.textContaining('DRAFT'), findsNothing);
        expect(find.textContaining('Apple Beta'), findsNothing);
        expect(find.textContaining('Reviewer Demo'), findsNothing);
      },
    );

    testWidgets(
      'legal links in Settings and Export open /privacy and /terms via bridge without draft dialog',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1440, 960);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final _FakeSiteBrowserBridge bridge = _FakeSiteBrowserBridge(
          onCheckSession: () async => SiteSessionStatus.authenticated,
        );
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          PeelSiteApp(
            bridge: bridge,
            controller: controller,
            themePreferenceStore: InMemoryThemeStore(),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Settings sheet legal links
        await tester.tap(find.byKey(const Key('home-settings-button')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('studio-settings-sheet')), findsOneWidget);
        expect(find.text(PeelSiteApp.accountDisplayLabel), findsOneWidget);

        final Finder settingsPrivacy =
            find.byKey(const Key('settings-privacy-link'));
        await tester.ensureVisible(settingsPrivacy);
        await tester.tap(settingsPrivacy);
        await tester.pumpAndSettle();

        final Finder settingsTerms =
            find.byKey(const Key('settings-terms-link'));
        await tester.ensureVisible(settingsTerms);
        await tester.tap(settingsTerms);
        await tester.pumpAndSettle();

        expect(bridge.openedLegalPaths, <String>['/privacy', '/terms']);
        expect(find.text('DRAFT'), findsNothing);

        // Close Settings sheet.
        await tester.tap(find.byKey(const Key('settings-close-button')));
        await tester.pumpAndSettle();

        // 2. Open Editor -> Export drawer legal links
        await tester.tap(find.byKey(const Key('home-new-design-button')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('1:1 Square'));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('editor-export-button')));
        await tester.pumpAndSettle();

        final Finder exportPrivacy =
            find.byKey(const Key('export-privacy-link'));
        await tester.ensureVisible(exportPrivacy);
        await tester.tap(exportPrivacy);
        await tester.pumpAndSettle();

        final Finder exportTerms =
            find.byKey(const Key('export-terms-link'));
        await tester.ensureVisible(exportTerms);
        await tester.tap(exportTerms);
        await tester.pumpAndSettle();

        expect(
          bridge.openedLegalPaths,
          <String>['/privacy', '/terms', '/privacy', '/terms'],
        );
        expect(find.text('DRAFT'), findsNothing);
      },
    );

    testWidgets(
      'Sign Out calls logout() then replaceLocation(/landing) and clears local session',
      (WidgetTester tester) async {
        final _FakeSiteBrowserBridge bridge = _FakeSiteBrowserBridge(
          onCheckSession: () async => SiteSessionStatus.authenticated,
        );
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          PeelSiteApp(
            bridge: bridge,
            controller: controller,
            themePreferenceStore: InMemoryThemeStore(),
          ),
        );
        await tester.pumpAndSettle();

        expect(controller.isAuthenticated, isTrue);

        await tester.tap(find.byTooltip('Sign out'));
        await tester.pump();
        await tester.pump();

        expect(bridge.logoutCalls, 1);
        expect(bridge.replacedLocations, <String>['/landing']);
        expect(
          bridge.callOrder,
          <String>['checkSession', 'logout', 'replaceLocation:/landing'],
        );
        expect(controller.isAuthenticated, isFalse);
        expect(find.byKey(const Key('site-session-redirecting-view')), findsOneWidget);
      },
    );

    testWidgets(
      'session expiry on app lifecycle resume redirects to /landing',
      (WidgetTester tester) async {
        SiteSessionStatus sessionStatus = SiteSessionStatus.authenticated;
        final _FakeSiteBrowserBridge bridge = _FakeSiteBrowserBridge(
          onCheckSession: () async => sessionStatus,
        );
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          PeelSiteApp(
            bridge: bridge,
            controller: controller,
            themePreferenceStore: InMemoryThemeStore(),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(ProjectsHomeScreen), findsOneWidget);
        expect(bridge.checkSessionCalls, 1);

        // Transient error on resume should NOT kick the authenticated user out.
        sessionStatus = SiteSessionStatus.transientError;
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pumpAndSettle();

        expect(bridge.checkSessionCalls, 2);
        expect(bridge.replacedLocations, isEmpty);
        expect(controller.isAuthenticated, isTrue);
        expect(find.byType(ProjectsHomeScreen), findsOneWidget);

        // Confirmed unauthorized on resume redirects to /landing.
        sessionStatus = SiteSessionStatus.unauthorized;
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();
        await tester.pump();

        expect(bridge.checkSessionCalls, 3);
        expect(bridge.replacedLocations, <String>['/landing']);
        expect(controller.isAuthenticated, isFalse);
        expect(find.byKey(const Key('site-session-redirecting-view')), findsOneWidget);
        expect(find.byType(ProjectsHomeScreen), findsNothing);
      },
    );

    testWidgets(
      'session expiry via injected sessionRecheckTrigger redirects to /landing',
      (WidgetTester tester) async {
        SiteSessionStatus sessionStatus = SiteSessionStatus.authenticated;
        final StreamController<void> recheckController =
            StreamController<void>.broadcast();
        addTearDown(recheckController.close);

        final _FakeSiteBrowserBridge bridge = _FakeSiteBrowserBridge(
          onCheckSession: () async => sessionStatus,
        );
        final StudioController controller = StudioController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          PeelSiteApp(
            bridge: bridge,
            controller: controller,
            themePreferenceStore: InMemoryThemeStore(),
            sessionRecheckTrigger: recheckController.stream,
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byType(ProjectsHomeScreen), findsOneWidget);

        sessionStatus = SiteSessionStatus.unauthorized;
        recheckController.add(null);
        await tester.pump();
        await tester.pump();

        expect(bridge.checkSessionCalls, 2);
        expect(bridge.replacedLocations, <String>['/landing']);
        expect(controller.isAuthenticated, isFalse);
        expect(find.byKey(const Key('site-session-redirecting-view')), findsOneWidget);
      },
    );
  });
}
