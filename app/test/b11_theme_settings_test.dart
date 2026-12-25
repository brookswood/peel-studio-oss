import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/main.dart';
import 'package:peel_studio/models/layer_model.dart';
import 'package:peel_studio/models/project_model.dart';
import 'package:peel_studio/screens/editor_screen.dart';
import 'package:peel_studio/screens/intake_screen.dart';
import 'package:peel_studio/screens/projects_home_screen.dart';
import 'package:peel_studio/screens/sign_in_screen.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/services/svg_exporter.dart';
import 'package:peel_studio/state/studio_controller.dart';
import 'package:peel_studio/state/theme_controller.dart';
import 'package:peel_studio/theme/peel_theme.dart';
import 'package:peel_studio/widgets/settings_sheet.dart';

class _FakeB11AuthTransport implements AuthHttpTransport {
  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    return AuthHttpResponse(
      statusCode: 200,
      body: jsonEncode(<String, Object?>{
        'access_token': 'b11-google-token',
        'token_type': 'bearer',
        'expires_at': '2026-12-25T00:00:00Z',
        'session': <String, Object?>{
          'user_id': 'google:b11-user',
          'tenant_id': 'tenant:b11-user',
          'role': 'beta_creator',
          'is_admin': false,
          'auth_provider': 'google',
          'display_name': 'B11 Creator',
          'email': 'b11@peelstudio.test',
          'expires_at': '2026-12-25T00:00:00Z',
        },
      }),
    );
  }
}

AuthService _buildB11AuthService() {
  return AuthService(
    apiBaseUrl: 'https://api.peelstudio.test',
    transport: _FakeB11AuthTransport(),
  );
}

AuthSession _b11GoogleSession() {
  return const AuthSession(
    userId: 'google:b11-user',
    tenantId: 'tenant:b11-user',
    role: 'beta_creator',
    isAdmin: false,
    authProvider: 'google',
    displayName: 'B11 Creator',
    email: 'b11@peelstudio.test',
    accessToken: 'b11-google-token',
    expiresAt: '2026-12-25T00:00:00Z',
  );
}

Future<void> _signInToStudio(WidgetTester tester) async {
  await tester.enterText(
    find.byKey(const Key('signin-username-field')),
    'b11@peelstudio.test',
  );
  await tester.pump();
  await _tapScrollable(
    tester,
    find.byKey(const Key('signin-continue-button')),
  );
}

double _linearizeChannel(double channel) {
  if (channel <= 0.03928) {
    return channel / 12.92;
  }
  return math.pow((channel + 0.055) / 1.055, 2.4).toDouble();
}

double _relativeLuminance(Color color) {
  final double r = _linearizeChannel(color.r);
  final double g = _linearizeChannel(color.g);
  final double b = _linearizeChannel(color.b);
  return 0.2126 * r + 0.7152 * g + 0.0722 * b;
}

double _contrastRatio(Color foreground, Color background) {
  final double l1 = _relativeLuminance(foreground);
  final double l2 = _relativeLuminance(background);
  final double lighter = math.max(l1, l2);
  final double darker = math.min(l1, l2);
  return (lighter + 0.05) / (darker + 0.05);
}

Future<void> _tapScrollable(
  WidgetTester tester,
  Finder target, {
  bool preferLastScrollable = false,
}) async {
  final Finder scrollables = find.byType(Scrollable);
  if (target.evaluate().isEmpty && scrollables.evaluate().isNotEmpty) {
    await tester.scrollUntilVisible(
      target,
      150.0,
      scrollable: preferLastScrollable ? scrollables.last : scrollables.first,
    );
    await tester.pumpAndSettle();
  }
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  group('Build 1.0 (11) ThemeController unit tests', () {
    test(
      '1. Defaults to system, parses valid values, and falls back safely to system on malformed/null/missing storage',
      () async {
        final InMemoryThemeStore emptyStore = InMemoryThemeStore();
        final ThemeController controller = ThemeController(store: emptyStore);
        addTearDown(controller.dispose);

        expect(controller.preference, AppThemePreference.system);
        expect(controller.themeMode, ThemeMode.system);
        expect(controller.isLoaded, isFalse);

        await controller.load();
        expect(controller.isLoaded, isTrue);
        expect(controller.preference, AppThemePreference.system);
        expect(controller.themeMode, ThemeMode.system);

        expect(ThemeController.parse('system'), AppThemePreference.system);
        expect(ThemeController.parse('light'), AppThemePreference.light);
        expect(ThemeController.parse('dark'), AppThemePreference.dark);
        expect(ThemeController.parse(null), AppThemePreference.system);
        expect(ThemeController.parse(''), AppThemePreference.system);
        expect(ThemeController.parse('   '), AppThemePreference.system);
        expect(ThemeController.parse('sepia'), AppThemePreference.system);
        expect(ThemeController.parse('auto'), AppThemePreference.system);

        expect(
          ThemeController.serialize(AppThemePreference.system),
          'system',
        );
        expect(
          ThemeController.serialize(AppThemePreference.light),
          'light',
        );
        expect(
          ThemeController.serialize(AppThemePreference.dark),
          'dark',
        );

        final InMemoryThemeStore malformedStore = InMemoryThemeStore(
          initialValue: 'corrupted-theme-token',
        );
        final ThemeController malformedController = ThemeController(
          store: malformedStore,
        );
        addTearDown(malformedController.dispose);

        await malformedController.load();
        expect(malformedController.isLoaded, isTrue);
        expect(malformedController.preference, AppThemePreference.system);
        expect(malformedController.themeMode, ThemeMode.system);
      },
    );

    test(
      '2. Persists preference via InMemoryThemeStore across cold re-create and survives sign-out',
      () async {
        final InMemoryThemeStore sharedStore = InMemoryThemeStore();
        final ThemeController firstController = ThemeController(
          store: sharedStore,
        );
        addTearDown(firstController.dispose);

        await firstController.load();
        await firstController.setPreference(AppThemePreference.dark);

        expect(firstController.preference, AppThemePreference.dark);
        expect(firstController.themeMode, ThemeMode.dark);
        expect(sharedStore.value, 'dark');
        expect(sharedStore.writeCount, 1);

        // Signing out of StudioController must NOT reset or clear theme preference.
        final StudioController studioController = StudioController();
        addTearDown(studioController.dispose);
        studioController.setAuthenticatedSession(_b11GoogleSession());
        studioController.signOut();

        expect(studioController.sessionMode, StudioSessionMode.signedOut);
        expect(sharedStore.value, 'dark');

        // Cold re-create with a fresh ThemeController reads the persisted choice.
        final ThemeController rehydratedController = ThemeController(
          store: sharedStore,
        );
        addTearDown(rehydratedController.dispose);

        await rehydratedController.load();
        expect(rehydratedController.isLoaded, isTrue);
        expect(rehydratedController.preference, AppThemePreference.dark);
        expect(rehydratedController.themeMode, ThemeMode.dark);
      },
    );

    test(
      '3. Rapid toggles (dark -> light -> dark) notify synchronously and persist final choice cleanly',
      () async {
        final InMemoryThemeStore store = InMemoryThemeStore();
        final ThemeController controller = ThemeController(store: store);
        addTearDown(controller.dispose);

        final List<AppThemePreference> observed = <AppThemePreference>[];
        controller.addListener(() {
          observed.add(controller.preference);
        });

        final Future<void> t1 =
            controller.setPreference(AppThemePreference.dark);
        expect(controller.preference, AppThemePreference.dark);
        final Future<void> t2 =
            controller.setPreference(AppThemePreference.light);
        expect(controller.preference, AppThemePreference.light);
        final Future<void> t3 =
            controller.setPreference(AppThemePreference.dark);
        expect(controller.preference, AppThemePreference.dark);

        await Future.wait<void>(<Future<void>>[t1, t2, t3]);

        expect(
          observed,
          const <AppThemePreference>[
            AppThemePreference.dark,
            AppThemePreference.light,
            AppThemePreference.dark,
          ],
        );
        expect(controller.preference, AppThemePreference.dark);
        expect(controller.themeMode, ThemeMode.dark);
        expect(store.value, 'dark');

        final ThemeController reloaded = ThemeController(store: store);
        addTearDown(reloaded.dispose);
        await reloaded.load();
        expect(reloaded.preference, AppThemePreference.dark);
      },
    );

    test(
      '4. Late async load() completion NEVER clobbers a user interactive setPreference(dark)',
      () async {
        final Completer<String?> readCompleter = Completer<String?>();
        final InMemoryThemeStore store = InMemoryThemeStore(
          initialValue: 'light',
        );
        store.onRead = () => readCompleter.future;

        final ThemeController controller = ThemeController(store: store);
        addTearDown(controller.dispose);

        // Start cold load, which suspends waiting on slow storage.
        final Future<void> pendingLoad = controller.load();

        // User interactively switches to Dark before storage returns.
        await controller.setPreference(AppThemePreference.dark);
        expect(controller.preference, AppThemePreference.dark);
        expect(controller.themeMode, ThemeMode.dark);

        // Slow storage finally resolves with stale 'light'.
        readCompleter.complete('light');
        await pendingLoad;

        // Interactive user choice must win and remain persisted.
        expect(controller.isLoaded, isTrue);
        expect(controller.preference, AppThemePreference.dark);
        expect(controller.themeMode, ThemeMode.dark);
        expect(store.value, 'dark');
      },
    );
  });

  group('Build 1.0 (11) PeelStudioApp & StudioSettingsSheet widget tests', () {
    testWidgets(
      '5. System default tracks live platformBrightnessTestValue changes immediately',
      (WidgetTester tester) async {
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        tester.platformDispatcher.platformBrightnessTestValue =
            Brightness.light;

        final StudioController studioController = StudioController();
        addTearDown(studioController.dispose);
        final ThemeController themeController = ThemeController(
          store: InMemoryThemeStore(),
        );
        addTearDown(themeController.dispose);

        await tester.pumpWidget(
          PeelStudioApp(
            controller: studioController,
            authService: AuthService(apiBaseUrl: ''),
            generateService: GenerateService(apiBaseUrl: ''),
            themeController: themeController,
          ),
        );
        await tester.pumpAndSettle();

        BuildContext screenContext =
            tester.element(find.byKey(const Key('signin-username-field')));
        expect(themeController.preference, AppThemePreference.system);
        expect(Theme.of(screenContext).brightness, Brightness.light);
        expect(screenContext.peel.isDark, isFalse);

        // Live OS/browser switch to Dark Mode.
        tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
        await tester.pumpAndSettle();

        screenContext =
            tester.element(find.byKey(const Key('signin-username-field')));
        expect(Theme.of(screenContext).brightness, Brightness.dark);
        expect(screenContext.peel.isDark, isTrue);

        // Live OS/browser switch back to Light Mode.
        tester.platformDispatcher.platformBrightnessTestValue =
            Brightness.light;
        await tester.pumpAndSettle();

        screenContext =
            tester.element(find.byKey(const Key('signin-username-field')));
        expect(Theme.of(screenContext).brightness, Brightness.light);
        expect(screenContext.peel.isDark, isFalse);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '6. Explicit Dark and Light overrides ignore live platform brightness changes',
      (WidgetTester tester) async {
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        tester.platformDispatcher.platformBrightnessTestValue =
            Brightness.light;

        final StudioController studioController = StudioController();
        addTearDown(studioController.dispose);
        final ThemeController themeController = ThemeController(
          store: InMemoryThemeStore(),
        );
        addTearDown(themeController.dispose);

        await tester.pumpWidget(
          PeelStudioApp(
            controller: studioController,
            authService: AuthService(apiBaseUrl: ''),
            generateService: GenerateService(apiBaseUrl: ''),
            themeController: themeController,
          ),
        );
        await tester.pumpAndSettle();

        // Explicit Dark ignores Light & Dark platform changes.
        await themeController.setPreference(AppThemePreference.dark);
        await tester.pumpAndSettle();
        expect(
          Theme.of(
            tester.element(find.byKey(const Key('signin-username-field'))),
          ).brightness,
          Brightness.dark,
        );

        tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
        await tester.pumpAndSettle();
        expect(
          Theme.of(
            tester.element(find.byKey(const Key('signin-username-field'))),
          ).brightness,
          Brightness.dark,
        );

        tester.platformDispatcher.platformBrightnessTestValue =
            Brightness.light;
        await tester.pumpAndSettle();
        expect(
          Theme.of(
            tester.element(find.byKey(const Key('signin-username-field'))),
          ).brightness,
          Brightness.dark,
        );

        // Explicit Light ignores Dark & Light platform changes.
        await themeController.setPreference(AppThemePreference.light);
        await tester.pumpAndSettle();
        expect(
          Theme.of(
            tester.element(find.byKey(const Key('signin-username-field'))),
          ).brightness,
          Brightness.light,
        );

        tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
        await tester.pumpAndSettle();
        expect(
          Theme.of(
            tester.element(find.byKey(const Key('signin-username-field'))),
          ).brightness,
          Brightness.light,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '7. Opens StudioSettingsSheet from SignInScreen, ProjectsHomeScreen, and EditorScreen -> ExportDrawer and updates sheet brightness live',
      (WidgetTester tester) async {
        addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
        tester.platformDispatcher.platformBrightnessTestValue =
            Brightness.light;

        final StudioController studioController = StudioController();
        addTearDown(studioController.dispose);
        final InMemoryThemeStore store = InMemoryThemeStore();
        final ThemeController themeController = ThemeController(store: store);
        addTearDown(themeController.dispose);

        await tester.pumpWidget(
          PeelStudioApp(
            controller: studioController,
            authService: _buildB11AuthService(),
            generateService: GenerateService(apiBaseUrl: ''),
            isWebOverride: false,
            googleIdTokenProvider: () async => 'b11-google-id-token',
            themeController: themeController,
          ),
        );
        await tester.pumpAndSettle();

        // A. Open from SignInScreen & verify live brightness update inside sheet.
        final Finder signInSettingsBtn =
            find.byKey(const Key('signin-settings-button'));
        expect(signInSettingsBtn, findsOneWidget);
        final Size signInBtnSize = tester.getSize(signInSettingsBtn);
        expect(signInBtnSize.width, greaterThanOrEqualTo(44.0));
        expect(signInBtnSize.height, greaterThanOrEqualTo(44.0));

        await tester.tap(signInSettingsBtn);
        await tester.pumpAndSettle();

        final Finder sheetFinder =
            find.byKey(const Key('studio-settings-sheet'));
        expect(sheetFinder, findsOneWidget);
        expect(
          Theme.of(tester.element(sheetFinder)).brightness,
          Brightness.light,
        );

        await _tapScrollable(
          tester,
          find.byKey(const Key('settings-theme-option-dark')),
          preferLastScrollable: true,
        );
        expect(themeController.preference, AppThemePreference.dark);
        expect(
          Theme.of(tester.element(sheetFinder)).brightness,
          Brightness.dark,
        );

        await tester.tap(find.byKey(const Key('settings-close-button')));
        await tester.pumpAndSettle();
        expect(sheetFinder, findsNothing);

        // B. Sign in with authenticated Google session -> open from ProjectsHomeScreen.
        await _signInToStudio(tester);
        expect(find.text('Your Projects'), findsOneWidget);

        final Finder homeSettingsBtn =
            find.byKey(const Key('home-settings-button'));
        expect(homeSettingsBtn, findsOneWidget);
        final Size homeBtnSize = tester.getSize(homeSettingsBtn);
        expect(homeBtnSize.width, greaterThanOrEqualTo(44.0));
        expect(homeBtnSize.height, greaterThanOrEqualTo(44.0));

        await tester.tap(homeSettingsBtn);
        await tester.pumpAndSettle();
        expect(sheetFinder, findsOneWidget);
        expect(
          Theme.of(tester.element(sheetFinder)).brightness,
          Brightness.dark,
        );

        await _tapScrollable(
          tester,
          find.byKey(const Key('settings-theme-option-light')),
          preferLastScrollable: true,
        );
        expect(themeController.preference, AppThemePreference.light);
        expect(
          Theme.of(tester.element(sheetFinder)).brightness,
          Brightness.light,
        );

        await tester.tap(find.byKey(const Key('settings-close-button')));
        await tester.pumpAndSettle();
        expect(sheetFinder, findsNothing);

        // C. Open first project -> EditorScreen -> ExportDrawer -> Settings sheet.
        await _tapScrollable(
          tester,
          find.text('Creator Drop — 1:1 Launch'),
        );
        expect(find.byKey(const Key('editor-export-button')), findsOneWidget);

        await tester.tap(find.byKey(const Key('editor-export-button')));
        await tester.pumpAndSettle();

        final Finder exportSettingsBtn =
            find.byKey(const Key('export-open-settings-button'));
        await _tapScrollable(
          tester,
          exportSettingsBtn,
          preferLastScrollable: true,
        );

        expect(sheetFinder, findsOneWidget);
        expect(
          Theme.of(tester.element(sheetFinder)).brightness,
          Brightness.light,
        );

        await _tapScrollable(
          tester,
          find.byKey(const Key('settings-theme-option-dark')),
          preferLastScrollable: true,
        );
        expect(themeController.preference, AppThemePreference.dark);
        expect(
          Theme.of(tester.element(sheetFinder)).brightness,
          Brightness.dark,
        );

        await tester.tap(find.byKey(const Key('settings-close-button')));
        await tester.pumpAndSettle();
        expect(sheetFinder, findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '8. Switching themes preserves EditorScreen route, active project, selected layer, undo stack, and session state',
      (WidgetTester tester) async {
        final StudioController studioController = StudioController();
        addTearDown(studioController.dispose);
        final InMemoryThemeStore store = InMemoryThemeStore();
        final ThemeController themeController = ThemeController(store: store);
        addTearDown(themeController.dispose);

        await tester.pumpWidget(
          PeelStudioApp(
            controller: studioController,
            authService: _buildB11AuthService(),
            generateService: GenerateService(apiBaseUrl: ''),
            isWebOverride: false,
            googleIdTokenProvider: () async => 'b11-google-id-token',
            themeController: themeController,
          ),
        );
        await tester.pumpAndSettle();

        await _signInToStudio(tester);
        await _tapScrollable(
          tester,
          find.text('Creator Drop — 1:1 Launch'),
        );
        expect(find.byKey(const Key('editor-export-button')), findsOneWidget);

        final StudioProject initialProject = studioController.activeProject!;
        final String projectId = initialProject.id;
        final String targetLayerId = initialProject.layers.last.id;
        final double originalOpacity = initialProject.layers.last.opacity;

        studioController.selectLayer(targetLayerId);
        studioController.setLayerOpacity(targetLayerId, 0.55);
        await tester.pumpAndSettle();

        expect(studioController.canUndo, isTrue);
        expect(studioController.selectedLayerId, targetLayerId);
        expect(studioController.selectedLayer?.opacity, closeTo(0.55, 0.001));

        // Open Settings from Editor Export Drawer and toggle themes multiple times.
        await tester.tap(find.byKey(const Key('editor-export-button')));
        await tester.pumpAndSettle();
        await _tapScrollable(
          tester,
          find.byKey(const Key('export-open-settings-button')),
          preferLastScrollable: true,
        );

        await _tapScrollable(
          tester,
          find.byKey(const Key('settings-theme-option-dark')),
          preferLastScrollable: true,
        );
        await _tapScrollable(
          tester,
          find.byKey(const Key('settings-theme-option-light')),
          preferLastScrollable: true,
        );
        await _tapScrollable(
          tester,
          find.byKey(const Key('settings-theme-option-dark')),
          preferLastScrollable: true,
        );
        await tester.tap(find.byKey(const Key('settings-close-button')));
        await tester.pumpAndSettle();

        // Active route, project, selected layer, undo stack, and session mode must all survive.
        expect(find.byKey(const Key('editor-export-button')), findsOneWidget);
        expect(studioController.sessionMode, StudioSessionMode.authenticated);
        expect(studioController.activeProject?.id, projectId);
        expect(studioController.selectedLayerId, targetLayerId);
        expect(studioController.selectedLayer?.opacity, closeTo(0.55, 0.001));
        expect(studioController.canUndo, isTrue);

        // Undo still cleanly reverts the pre-theme-switch edit.
        studioController.undo();
        await tester.pumpAndSettle();
        expect(
          studioController.selectedLayer?.opacity,
          closeTo(originalOpacity, 0.001),
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '9. Responsive dark-mode rendering at 320x640, 375x812, and 1280x800 across all screens + WCAG AA contrast',
      (WidgetTester tester) async {
        // Verify WCAG AA contrast invariants on PeelPalette.dark and PeelTheme.dark().
        final ThemeData darkTheme = PeelTheme.dark();
        expect(darkTheme.brightness, Brightness.dark);
        expect(darkTheme.extension<PeelPalette>(), PeelPalette.dark);
        expect(PeelPalette.dark.isDark, isTrue);
        expect(PeelPalette.dark.onPeelGold, const Color(0xFF0F1117));

        expect(
          _contrastRatio(
            PeelPalette.dark.primaryInk,
            PeelPalette.dark.studioSurface,
          ),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          _contrastRatio(
            PeelPalette.dark.primaryInk,
            PeelPalette.dark.studioBackdrop,
          ),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          _contrastRatio(
            PeelPalette.dark.secondaryInk,
            PeelPalette.dark.studioSurface,
          ),
          greaterThanOrEqualTo(4.5),
        );
        expect(
          _contrastRatio(
            PeelPalette.dark.onPeelGold,
            PeelPalette.dark.peelGold,
          ),
          greaterThanOrEqualTo(10.0),
        );

        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        const List<Size> viewports = <Size>[
          Size(320, 640),
          Size(375, 812),
          Size(1280, 800),
        ];

        for (final Size viewport in viewports) {
          tester.view.devicePixelRatio = 1.0;
          tester.view.physicalSize = viewport;

          final StudioController studioController = StudioController();
          final AuthService offlineAuth = AuthService(apiBaseUrl: '');
          final GenerateService offlineGenerate =
              GenerateService(apiBaseUrl: '');
          final ThemeController themeController = ThemeController(
            store: InMemoryThemeStore(initialValue: 'dark'),
            initialPreference: AppThemePreference.dark,
          );
          studioController.setAuthenticatedSession(_b11GoogleSession());
          studioController.openProject(studioController.projects.first.id);

          final List<Widget> screens = <Widget>[
            SignInScreen(
              controller: studioController,
              authService: offlineAuth,
              onEnterStudio: () {},
              onOpenSettings: () {},
            ),
            ProjectsHomeScreen(
              controller: studioController,
              generateService: offlineGenerate,
              onOpenEditor: () {},
              onOpenIntake: () {},
              onSignOut: () {},
              onOpenSettings: () {},
            ),
            IntakeScreen(
              controller: studioController,
              generateService: offlineGenerate,
              onBackToProjects: () {},
              onOpenEditor: () {},
            ),
            EditorScreen(
              controller: studioController,
              generateService: offlineGenerate,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
              onOpenSettings: () {},
            ),
            Scaffold(
              body: StudioSettingsSheet(
                themeController: themeController,
              ),
            ),
          ];

          for (final Widget screen in screens) {
            await tester.pumpWidget(
              MaterialApp(
                theme: PeelTheme.light(),
                darkTheme: PeelTheme.dark(),
                themeMode: ThemeMode.dark,
                home: screen,
              ),
            );
            await tester.pumpAndSettle();
            expect(
              tester.takeException(),
              isNull,
              reason:
                  'Unexpected error rendering ${screen.runtimeType} at ${viewport.width.toInt()}x${viewport.height.toInt()} in Dark Mode',
            );
          }

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pumpAndSettle();
          themeController.dispose();
          studioController.dispose();
        }
      },
    );

    testWidgets(
      '10. Canvas & Export Invariance: SvgExporter output and project/layer color tokens are 100% identical in Light vs Dark mode',
      (WidgetTester tester) async {
        const SvgExporter exporter = SvgExporter();
        final StudioController studioController = StudioController();
        addTearDown(studioController.dispose);
        final ThemeController themeController = ThemeController(
          store: InMemoryThemeStore(initialValue: 'light'),
          initialPreference: AppThemePreference.light,
        );
        addTearDown(themeController.dispose);

        final List<Color> paletteBefore =
            List<Color>.from(PeelColors.studioPalette);

        await tester.pumpWidget(
          PeelStudioApp(
            controller: studioController,
            authService: _buildB11AuthService(),
            generateService: GenerateService(apiBaseUrl: ''),
            isWebOverride: false,
            googleIdTokenProvider: () async => 'b11-google-id-token',
            themeController: themeController,
          ),
        );
        await tester.pumpAndSettle();

        await _signInToStudio(tester);
        await _tapScrollable(
          tester,
          find.text('Creator Drop — 1:1 Launch'),
        );

        final StudioProject lightProject = studioController.activeProject!;
        final String lightBackgroundHex =
            colorToHex(lightProject.backgroundColor);
        final List<String> lightLayerColorSnapshot = lightProject.layers
            .map(
              (CanvasLayer layer) =>
                  '${layer.id}|${colorToHex(layer.fillColor)}|${colorToHex(layer.strokeColor)}|${layer.text}',
            )
            .toList(growable: false);
        final String lightSvgFromExporter =
            exporter.exportProject(lightProject);
        final String lightSvgFromController =
            studioController.exportActiveProjectSvg();
        expect(lightSvgFromExporter, lightSvgFromController);

        // Switch app to Dark Mode while project is open in EditorScreen.
        await themeController.setPreference(AppThemePreference.dark);
        await tester.pumpAndSettle();
        expect(
          Theme.of(
            tester.element(find.byKey(const Key('editor-export-button'))),
          ).brightness,
          Brightness.dark,
        );

        final StudioProject darkProject = studioController.activeProject!;
        final String darkBackgroundHex =
            colorToHex(darkProject.backgroundColor);
        final List<String> darkLayerColorSnapshot = darkProject.layers
            .map(
              (CanvasLayer layer) =>
                  '${layer.id}|${colorToHex(layer.fillColor)}|${colorToHex(layer.strokeColor)}|${layer.text}',
            )
            .toList(growable: false);
        final String darkSvgFromExporter = exporter.exportProject(darkProject);
        final String darkSvgFromController =
            studioController.exportActiveProjectSvg();

        // Artwork & SVG export bytes MUST be 100% byte-for-byte invariant across themes.
        expect(darkSvgFromExporter, equals(lightSvgFromExporter));
        expect(darkSvgFromController, equals(lightSvgFromController));
        expect(darkBackgroundHex, equals(lightBackgroundHex));
        expect(darkLayerColorSnapshot, equals(lightLayerColorSnapshot));
        expect(PeelColors.studioPalette, equals(paletteBefore));
        expect(tester.takeException(), isNull);
      },
    );
  });
}
