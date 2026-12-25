import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:peel_studio/main.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/services/session_storage.dart';
import 'package:peel_studio/state/studio_controller.dart';

const String _syntheticEditorApiBaseUrl =
    'https://synthetic-editor-smoke.peelstudio.test';
const String _syntheticEditorEmail = 'creator@example.com';

class _FakeEditorAuthTransport implements AuthHttpTransport {
  int googleSignInCount = 0;

  Map<String, Object?> _sessionPayload(String expiresAtIso) {
    return <String, Object?>{
      'user_id': 'google:synthetic-editor-smoke-user',
      'tenant_id': 'tenant:synthetic-editor-smoke-user',
      'role': 'beta_creator',
      'is_admin': false,
      'auth_provider': 'google',
      'display_name': 'Synthetic Editor Creator',
      'email': _syntheticEditorEmail,
      'expires_at': expiresAtIso,
    };
  }

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    final String expiresAtIso = DateTime.now()
        .toUtc()
        .add(const Duration(hours: 12))
        .toIso8601String();
    if ((uri.path.endsWith('/api/v1/auth/google') ||
            uri.path.endsWith('/api/v1/auth/verify')) &&
        method == 'POST') {
      googleSignInCount += 1;
      return AuthHttpResponse(
        statusCode: 200,
        body: jsonEncode(<String, Object?>{
          'access_token': 'synthetic-editor-smoke-session-token',
          'token_type': 'bearer',
          'expires_at': expiresAtIso,
          'session': _sessionPayload(expiresAtIso),
        }),
      );
    }
    if (uri.path.endsWith('/api/v1/auth/session') && method == 'GET') {
      return AuthHttpResponse(
        statusCode: 200,
        body: jsonEncode(<String, Object?>{
          'expires_at': expiresAtIso,
          'session': _sessionPayload(expiresAtIso),
        }),
      );
    }
    if (uri.path.endsWith('/api/v1/auth/logout') && method == 'POST') {
      return const AuthHttpResponse(statusCode: 200, body: '{"ok":true}');
    }
    return const AuthHttpResponse(
      statusCode: 404,
      body: '{"detail":"not_found"}',
    );
  }
}

Future<void> _tapScrollable(WidgetTester tester, Finder target) async {
  if (find.byType(Scrollable).evaluate().isNotEmpty) {
    await tester.scrollUntilVisible(
      target,
      150.0,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.pumpAndSettle();
  }
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

Future<void> _ensureVisibleAndTap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
  await tester.tap(target);
  await tester.pumpAndSettle();
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'Authenticated Editor simulator smoke: mobile reactive Layers & Inspector sheets, edit, duplicate, reorder, undo, zero overflows',
    (WidgetTester tester) async {
      // Zero real network calls and zero real credentials: uses an in-memory
      // fake AuthHttpTransport and an unconfigured GenerateService.
      final StudioController controller = StudioController();
      addTearDown(controller.dispose);
      final _FakeEditorAuthTransport transport = _FakeEditorAuthTransport();
      final AuthService fakeAuthService = AuthService(
        apiBaseUrl: _syntheticEditorApiBaseUrl,
        transport: transport,
      );
      final GenerateService offlineGenerateService =
          GenerateService(apiBaseUrl: '');

      await tester.pumpWidget(
        PeelStudioApp(
          controller: controller,
          authService: fakeAuthService,
          generateService: offlineGenerateService,
          googleIdTokenProvider: () async => 'test-google-id-token',
          isWebOverride: false,
          sessionKeyValueStore: InMemorySessionKeyValueStore(),
          enableAutoRestore: false,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      // 1. Verify no offline studio bypass and sign in via injected fake AuthService.
      expect(find.byKey(const Key('signin-local-mode-button')), findsNothing);
      expect(find.textContaining('OFFLINE STUDIO'), findsNothing);
      await tester.enterText(
        find.byKey(const Key('signin-username-field')),
        _syntheticEditorEmail,
      );
      await tester.pumpAndSettle();
      await _tapScrollable(
        tester,
        find.byKey(const Key('signin-continue-button')),
      );
      expect(controller.sessionMode, StudioSessionMode.authenticated);
      expect(controller.authSession, isNotNull);
      expect(transport.googleSignInCount, 1);
      expect(find.text('Your Projects'), findsOneWidget);
      expect(tester.takeException(), isNull);

      // 2. Open starter project in EditorScreen.
      await _tapScrollable(
        tester,
        find.text('Creator Drop — 1:1 Launch'),
      );
      expect(find.byKey(const Key('editor-export-button')), findsOneWidget);
      expect(controller.activeProject, isNotNull);
      expect(tester.takeException(), isNull);

      final int initialLayerCount = controller.activeProject!.layers.length;
      final String targetLayerId = controller.activeProject!.layers.last.id;
      final String originalTopName = controller.activeProject!.layers.last.name;

      // 3. Open reactive mobile Layers sheet (or desktop Layers tab if wide).
      final Finder mobileLayersNav = find.byKey(const Key('mobile-nav-layers'));
      final bool isMobileLayout = mobileLayersNav.evaluate().isNotEmpty;

      if (isMobileLayout) {
        await _ensureVisibleAndTap(tester, mobileLayersNav);
        expect(find.byKey(const Key('mobile-layers-sheet')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const Key('mobile-layers-sheet')),
            matching: find.text('Layers ($initialLayerCount)'),
          ),
          findsOneWidget,
        );
      } else {
        await _ensureVisibleAndTap(
          tester,
          find.byKey(const Key('right-tab-layers')),
        );
      }
      expect(tester.takeException(), isNull);

      // Tap explicitly on the layer's name Text (left content) rather than the
      // row center so we select the layer without hitting the Rename icon button.
      final Finder targetLayerNameText = find.descendant(
        of: find.byKey(Key('layer-row-$targetLayerId')),
        matching: find.text(originalTopName),
      );
      await _ensureVisibleAndTap(tester, targetLayerNameText);
      expect(find.byType(AlertDialog), findsNothing);
      expect(controller.selectedLayerId, targetLayerId);

      // Duplicate selected layer and verify reactive UI count updates live.
      await _ensureVisibleAndTap(
        tester,
        find.byKey(const Key('layers-duplicate-button')),
      );
      expect(controller.activeProject!.layers.length, initialLayerCount + 1);
      if (isMobileLayout) {
        expect(
          find.descendant(
            of: find.byKey(const Key('mobile-layers-sheet')),
            matching: find.text('Layers (${initialLayerCount + 1})'),
          ),
          findsOneWidget,
        );
      }
      expect(tester.takeException(), isNull);

      // Reorder: send newly selected duplicated layer backward one slot.
      final String duplicatedId = controller.selectedLayerId!;
      final int indexBeforeReorder = controller.activeProject!.layers
          .indexWhere((l) => l.id == duplicatedId);
      await _ensureVisibleAndTap(
        tester,
        find.byKey(const Key('layer-order-backward')),
      );
      final int indexAfterReorder = controller.activeProject!.layers
          .indexWhere((l) => l.id == duplicatedId);
      expect(indexAfterReorder, lessThan(indexBeforeReorder));
      expect(tester.takeException(), isNull);

      // Edit layer: rename the duplicated layer via the Rename dialog.
      await _ensureVisibleAndTap(
        tester,
        find.byKey(Key('layer-rename-$duplicatedId')),
      );
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('editor-rename-layer-field')),
        'Renamed CTA Copy',
      );
      await _ensureVisibleAndTap(
        tester,
        find.byKey(const Key('editor-rename-layer-save')),
      );
      expect(find.byType(AlertDialog), findsNothing);
      expect(controller.selectedLayer?.name, 'Renamed CTA Copy');
      expect(
        find.descendant(
          of: find.byKey(Key('layer-row-$duplicatedId')),
          matching: find.text('Renamed CTA Copy'),
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);

      // Undo rename -> reorder -> duplicate and verify reactive UI returns cleanly.
      controller.undo();
      await tester.pumpAndSettle();
      expect(find.text('Renamed CTA Copy'), findsNothing);

      controller.undo();
      controller.undo();
      await tester.pumpAndSettle();
      expect(controller.activeProject!.layers.length, initialLayerCount);
      expect(controller.activeProject!.layers.last.name, originalTopName);
      if (isMobileLayout) {
        expect(
          find.descendant(
            of: find.byKey(const Key('mobile-layers-sheet')),
            matching: find.text('Layers ($initialLayerCount)'),
          ),
          findsOneWidget,
        );
        Navigator.of(
          tester.element(find.byKey(const Key('mobile-layers-sheet'))),
        ).pop();
        await tester.pumpAndSettle();

        // 4. Open reactive mobile Style/Inspector sheet and verify live opacity edit.
        await _ensureVisibleAndTap(
          tester,
          find.byKey(const Key('mobile-nav-style')),
        );
        expect(find.byKey(const Key('mobile-inspector-sheet')), findsOneWidget);
        controller.selectLayer(targetLayerId);
        await tester.pumpAndSettle();
        controller.setLayerOpacity(targetLayerId, 0.5);
        await tester.pumpAndSettle();
        expect(controller.selectedLayer?.opacity, closeTo(0.5, 0.001));
        expect(
          find.descendant(
            of: find.byKey(const Key('mobile-inspector-sheet')),
            matching: find.text('Opacity: 50%'),
          ),
          findsOneWidget,
        );
        controller.undo();
        await tester.pumpAndSettle();
        expect(controller.selectedLayer?.opacity, closeTo(1.0, 0.001));
        expect(
          find.descendant(
            of: find.byKey(const Key('mobile-inspector-sheet')),
            matching: find.text('Opacity: 100%'),
          ),
          findsOneWidget,
        );
      }

      // 5. Assert zero layout overflows or Flutter framework exceptions.
      expect(tester.takeException(), isNull);
    },
  );
}
