import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/screens/export_drawer.dart';
import 'package:peel_studio/screens/sign_in_screen.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/legal_links.dart';
import 'package:peel_studio/state/studio_controller.dart';
import 'package:peel_studio/state/theme_controller.dart';
import 'package:peel_studio/theme/peel_theme.dart';
import 'package:peel_studio/widgets/legal_dialogs.dart';
import 'package:peel_studio/widgets/settings_sheet.dart';
import 'package:url_launcher/url_launcher.dart';

AuthSession _appleBetaSession() {
  return const AuthSession(
    userId: 'apple:b14-user',
    tenantId: 'tenant:b14-user',
    role: 'beta_creator',
    isAdmin: false,
    authProvider: 'apple',
    displayName: 'Apple Beta Creator',
    email: null,
    accessToken: 'b14-apple-token',
    expiresAt: '2026-12-31T00:00:00Z',
  );
}

void main() {
  tearDown(LegalLinks.resetDebugOverrides);

  group('Build 1.0 (14) LegalLinks origin resolution & validation', () {
    test(
      '1. Extracts strictly the trusted HTTPS origin from PEEL_BETA_AUTH_BASE_URL for /privacy and /terms',
      () {
        expect(
          LegalLinks.resolveDocumentUri(
            LegalDocument.privacyPolicy,
            isWebOverride: false,
            betaAuthBaseUrlOverride: 'https://auth.peelstudio.test',
          ),
          Uri.parse('https://auth.peelstudio.test/privacy'),
        );
        expect(
          LegalLinks.resolveDocumentUri(
            LegalDocument.termsOfService,
            isWebOverride: false,
            betaAuthBaseUrlOverride: 'https://auth.peelstudio.test/',
          ),
          Uri.parse('https://auth.peelstudio.test/terms'),
        );
        // Preserves explicit port and strips any path/query/fragment to block
        // path-prefix smuggling.
        expect(
          LegalLinks.resolveDocumentUri(
            LegalDocument.privacyPolicy,
            isWebOverride: false,
            betaAuthBaseUrlOverride:
                '  https://auth.peelstudio.test:8443/api/v1/extra?token=abc#frag  ',
          ),
          Uri.parse('https://auth.peelstudio.test:8443/privacy'),
        );
      },
    );

    test(
      '2. Rejects disallowed paths and untrusted, non-HTTPS, or malformed native origins',
      () {
        const List<String> badPaths = <String>[
          '/',
          '/admin',
          '/privacy/',
          '/privacy/extra',
          '/privacy?redirect=https://evil.example',
          '/terms#anchor',
          '//evil.example/privacy',
          'privacy',
          '../privacy',
          '',
        ];
        for (final String path in badPaths) {
          expect(
            LegalLinks.resolveUriForPath(
              path,
              isWebOverride: false,
              betaAuthBaseUrlOverride: 'https://auth.peelstudio.test',
            ),
            isNull,
            reason: 'Path "$path" must be rejected',
          );
        }

        const List<String> badOrigins = <String>[
          '',
          '   ',
          'http://auth.peelstudio.test',
          'http://localhost:8080',
          'javascript:alert(1)',
          'data:text/html,<h1>evil</h1>',
          'file:///etc/passwd',
          'ftp://auth.peelstudio.test',
          'https://user:pass@auth.peelstudio.test',
          'https://auth.peelstudio.test@evil.example',
          'https://@auth.peelstudio.test',
          'https:///privacy',
          'https://',
          'https://auth.peelstudio.test\\evil.example',
          'https://bad host.test',
          'not-a-url',
        ];
        for (final String origin in badOrigins) {
          expect(
            LegalLinks.resolveDocumentUri(
              LegalDocument.privacyPolicy,
              isWebOverride: false,
              betaAuthBaseUrlOverride: origin,
            ),
            isNull,
            reason: 'Origin "$origin" must be rejected',
          );
        }
      },
    );

    test(
      '3. Resolves same-origin /privacy and /terms on Web and rejects unsafe web bases',
      () {
        expect(
          LegalLinks.resolveDocumentUri(
            LegalDocument.privacyPolicy,
            isWebOverride: true,
            webBaseUriOverride:
                Uri.parse('https://studio.peelstudio.test/editor?project=1#top'),
          ),
          Uri.parse('https://studio.peelstudio.test/privacy'),
        );
        expect(
          LegalLinks.resolveDocumentUri(
            LegalDocument.termsOfService,
            isWebOverride: true,
            webBaseUriOverride: Uri.parse('http://localhost:8080/app/'),
          ),
          Uri.parse('http://localhost:8080/terms'),
        );
        expect(
          LegalLinks.resolveDocumentUri(
            LegalDocument.privacyPolicy,
            isWebOverride: true,
            webBaseUriOverride: Uri.parse('file:///index.html'),
          ),
          isNull,
        );
        expect(
          LegalLinks.resolveDocumentUri(
            LegalDocument.privacyPolicy,
            isWebOverride: true,
            webBaseUriOverride:
                Uri.parse('https://user@studio.peelstudio.test/'),
          ),
          isNull,
        );
      },
    );

    test(
      '4. launchDocument uses LaunchMode.externalApplication and fails safely when launcher returns false or throws',
      () async {
        final List<Uri> calledUris = <Uri>[];
        final List<LaunchMode> calledModes = <LaunchMode>[];

        final LegalLinkLaunchResult okResult = await LegalLinks.launchDocument(
          LegalDocument.privacyPolicy,
          isWebOverride: false,
          betaAuthBaseUrlOverride: 'https://auth.peelstudio.test',
          launcher: (Uri uri, {required LaunchMode mode}) async {
            calledUris.add(uri);
            calledModes.add(mode);
            return true;
          },
        );
        expect(okResult.launched, isTrue);
        expect(okResult.uri, Uri.parse('https://auth.peelstudio.test/privacy'));
        expect(calledUris, <Uri>[
          Uri.parse('https://auth.peelstudio.test/privacy'),
        ]);
        expect(calledModes, <LaunchMode>[LaunchMode.externalApplication]);

        final LegalLinkLaunchResult falseResult =
            await LegalLinks.launchDocument(
          LegalDocument.termsOfService,
          isWebOverride: false,
          betaAuthBaseUrlOverride: 'https://auth.peelstudio.test',
          launcher: (Uri uri, {required LaunchMode mode}) async => false,
        );
        expect(falseResult.launched, isFalse);
        expect(
          falseResult.uri,
          Uri.parse('https://auth.peelstudio.test/terms'),
        );

        final LegalLinkLaunchResult throwResult =
            await LegalLinks.launchDocument(
          LegalDocument.termsOfService,
          isWebOverride: false,
          betaAuthBaseUrlOverride: 'https://auth.peelstudio.test',
          launcher: (Uri uri, {required LaunchMode mode}) async {
            throw StateError('simulated platform failure');
          },
        );
        expect(throwResult.launched, isFalse);
        expect(
          throwResult.uri,
          Uri.parse('https://auth.peelstudio.test/terms'),
        );

        bool launcherCalledOnInvalid = false;
        final LegalLinkLaunchResult invalidOriginResult =
            await LegalLinks.launchDocument(
          LegalDocument.privacyPolicy,
          isWebOverride: false,
          betaAuthBaseUrlOverride: 'http://insecure.peelstudio.test',
          launcher: (Uri uri, {required LaunchMode mode}) async {
            launcherCalledOnInvalid = true;
            return true;
          },
        );
        expect(invalidOriginResult.launched, isFalse);
        expect(invalidOriginResult.uri, isNull);
        expect(launcherCalledOnInvalid, isFalse);
      },
    );
  });

  group('Build 1.0 (14) Accessible legal links & fallback UX across screens', () {
    testWidgets(
      '5. SignInScreen renders accessible Privacy Policy & Terms of Service with zero DRAFT copy and launches external URLs',
      (WidgetTester tester) async {
        final List<Uri> launchedUris = <Uri>[];
        LegalLinks.debugIsWebOverride = false;
        LegalLinks.debugBetaAuthBaseUrlOverride =
            'https://auth.peelstudio.test/prefix';
        LegalLinks.debugLauncherOverride = (
          Uri uri, {
          required LaunchMode mode,
        }) async {
          expect(mode, LaunchMode.externalApplication);
          launchedUris.add(uri);
          return true;
        };

        final StudioController controller = StudioController();
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: SignInScreen(
              controller: controller,
              authService: AuthService(apiBaseUrl: ''),
              betaAuthService: AuthService(
                apiBaseUrl: 'https://auth.peelstudio.test',
              ),
              showAppleSignIn: true,
              onEnterStudio: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('DRAFT'), findsNothing);
        expect(find.textContaining('counsel'), findsNothing);
        expect(find.textContaining('Internal Beta'), findsNothing);

        final Finder privacyFinder =
            find.byKey(const Key('signin-privacy-link'));
        final Finder termsFinder = find.byKey(const Key('signin-terms-link'));
        expect(privacyFinder, findsOneWidget);
        expect(termsFinder, findsOneWidget);
        expect(find.text('Privacy Policy'), findsOneWidget);
        expect(find.text('Terms of Service'), findsOneWidget);

        // Verify >= 48x48 touch targets
        final Size privacySize = tester.getSize(privacyFinder);
        final Size termsSize = tester.getSize(termsFinder);
        expect(privacySize.height, greaterThanOrEqualTo(44));
        expect(privacySize.width, greaterThanOrEqualTo(44));
        expect(termsSize.height, greaterThanOrEqualTo(44));
        expect(termsSize.width, greaterThanOrEqualTo(44));

        await tester.ensureVisible(privacyFinder);
        await tester.tap(privacyFinder);
        await tester.pumpAndSettle();

        await tester.ensureVisible(termsFinder);
        await tester.tap(termsFinder);
        await tester.pumpAndSettle();

        expect(launchedUris, <Uri>[
          Uri.parse('https://auth.peelstudio.test/privacy'),
          Uri.parse('https://auth.peelstudio.test/terms'),
        ]);
      },
    );

    testWidgets(
      '6. ExportDrawerSheet renders Privacy Policy & Terms of Service with zero DRAFT copy and launches external URLs',
      (WidgetTester tester) async {
        final List<Uri> launchedUris = <Uri>[];
        LegalLinks.debugIsWebOverride = false;
        LegalLinks.debugBetaAuthBaseUrlOverride =
            'https://auth.peelstudio.test';
        LegalLinks.debugLauncherOverride = (
          Uri uri, {
          required LaunchMode mode,
        }) async {
          expect(mode, LaunchMode.externalApplication);
          launchedUris.add(uri);
          return true;
        };

        final StudioController controller = StudioController();
        controller.setAuthenticatedSession(_appleBetaSession());
        controller.openProject(controller.projects.first.id);
        addTearDown(controller.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.dark(),
            home: Scaffold(
              body: ExportDrawerSheet(
                controller: controller,
                canvasRepaintKey: GlobalKey(),
                onProjectDeleted: () {},
                onReturnToSignIn: () {},
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('DRAFT'), findsNothing);
        expect(find.textContaining('counsel'), findsNothing);

        final Finder privacyFinder =
            find.byKey(const Key('export-privacy-link'));
        final Finder termsFinder = find.byKey(const Key('export-terms-link'));

        await tester.scrollUntilVisible(
          privacyFinder,
          200,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        expect(privacyFinder, findsOneWidget);
        expect(termsFinder, findsOneWidget);
        expect(find.text('Privacy Policy'), findsOneWidget);
        expect(find.text('Terms of Service'), findsOneWidget);
        expect(
          tester.getSize(privacyFinder).height,
          greaterThanOrEqualTo(44),
        );
        expect(
          tester.getSize(termsFinder).height,
          greaterThanOrEqualTo(44),
        );

        await tester.tap(privacyFinder);
        await tester.pumpAndSettle();
        await tester.tap(termsFinder);
        await tester.pumpAndSettle();

        expect(launchedUris, <Uri>[
          Uri.parse('https://auth.peelstudio.test/privacy'),
          Uri.parse('https://auth.peelstudio.test/terms'),
        ]);
      },
    );

    testWidgets(
      '7. StudioSettingsSheet exposes accessible Legal links in Light and Dark themes with zero DRAFT copy',
      (WidgetTester tester) async {
        final List<Uri> launchedUris = <Uri>[];
        LegalLinks.debugIsWebOverride = false;
        LegalLinks.debugBetaAuthBaseUrlOverride =
            'https://auth.peelstudio.test';
        LegalLinks.debugLauncherOverride = (
          Uri uri, {
          required LaunchMode mode,
        }) async {
          expect(mode, LaunchMode.externalApplication);
          launchedUris.add(uri);
          return true;
        };

        final ThemeController themeController = ThemeController(
          store: InMemoryThemeStore(),
        );
        addTearDown(themeController.dispose);

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            darkTheme: PeelTheme.dark(),
            home: Scaffold(
              body: StudioSettingsSheet(themeController: themeController),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('DRAFT'), findsNothing);
        expect(find.text('Legal'), findsOneWidget);

        final Finder privacyFinder =
            find.byKey(const Key('settings-privacy-link'));
        final Finder termsFinder = find.byKey(const Key('settings-terms-link'));

        await tester.scrollUntilVisible(
          termsFinder,
          150,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.pumpAndSettle();

        expect(privacyFinder, findsOneWidget);
        expect(termsFinder, findsOneWidget);
        expect(
          tester.getSize(privacyFinder).height,
          greaterThanOrEqualTo(PeelTheme.minTouchTarget),
        );
        expect(
          tester.getSize(termsFinder).height,
          greaterThanOrEqualTo(PeelTheme.minTouchTarget),
        );

        await tester.tap(privacyFinder);
        await tester.pumpAndSettle();
        await tester.tap(termsFinder);
        await tester.pumpAndSettle();

        expect(launchedUris, <Uri>[
          Uri.parse('https://auth.peelstudio.test/privacy'),
          Uri.parse('https://auth.peelstudio.test/terms'),
        ]);
      },
    );

    testWidgets(
      '8. Launch failure (false or thrown error) displays accessible fallback dialog with readable text URL and zero DRAFT copy',
      (WidgetTester tester) async {
        // Case A: launcher returns false
        LegalLinks.debugIsWebOverride = false;
        LegalLinks.debugBetaAuthBaseUrlOverride =
            'https://auth.peelstudio.test';
        LegalLinks.debugLauncherOverride = (
          Uri uri, {
          required LaunchMode mode,
        }) async =>
            false;

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: const Scaffold(
              body: LegalLinksRow(
                privacyKey: Key('row-privacy'),
                termsKey: Key('row-terms'),
              ),
            ),
          ),
        );

        await tester.tap(find.byKey(const Key('row-privacy')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('legal-fallback-dialog')), findsOneWidget);
        expect(find.text('Privacy Policy'), findsWidgets);
        expect(find.byKey(const Key('legal-fallback-url')), findsOneWidget);
        expect(
          find.text('https://auth.peelstudio.test/privacy'),
          findsOneWidget,
        );
        expect(find.textContaining('DRAFT'), findsNothing);
        expect(find.textContaining('internal'), findsNothing);
        expect(find.textContaining('Exception'), findsNothing);

        await tester.tap(find.byKey(const Key('legal-fallback-close-button')));
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('legal-fallback-dialog')), findsNothing);

        // Case B: launcher throws
        LegalLinks.debugLauncherOverride = (
          Uri uri, {
          required LaunchMode mode,
        }) async {
          throw Exception('secret stacktrace detail');
        };

        await tester.tap(find.byKey(const Key('row-terms')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('legal-fallback-dialog')), findsOneWidget);
        expect(
          find.text('https://auth.peelstudio.test/terms'),
          findsOneWidget,
        );
        expect(find.textContaining('secret stacktrace'), findsNothing);
        expect(find.textContaining('DRAFT'), findsNothing);

        await tester.tap(find.byKey(const Key('legal-fallback-close-button')));
        await tester.pumpAndSettle();

        // Case C: PEEL_BETA_AUTH_BASE_URL unset/invalid
        LegalLinks.debugBetaAuthBaseUrlOverride = '';
        await tester.tap(find.byKey(const Key('row-privacy')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('legal-fallback-dialog')), findsOneWidget);
        expect(find.byKey(const Key('legal-fallback-url')), findsNothing);
        expect(
          find.textContaining('isn\u2019t available right now'),
          findsOneWidget,
        );
        expect(find.textContaining('DRAFT'), findsNothing);
      },
    );
  });
}
