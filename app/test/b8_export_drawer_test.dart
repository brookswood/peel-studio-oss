import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/screens/export_drawer.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/export_share_service.dart';
import 'package:peel_studio/state/studio_controller.dart';
import 'package:peel_studio/theme/peel_theme.dart';

class _CapturedShareCall {
  const _CapturedShareCall({
    required this.bytes,
    required this.fileName,
    required this.mimeType,
    required this.subject,
    required this.sharePositionOrigin,
  });

  final Uint8List bytes;
  final String fileName;
  final String mimeType;
  final String? subject;
  final Rect? sharePositionOrigin;
}

AuthSession _authenticatedGoogleSession() {
  return const AuthSession(
    userId: 'google:export-creator',
    tenantId: 'tenant:export-creator',
    role: 'beta_creator',
    isAdmin: false,
    authProvider: 'google',
    displayName: 'Export Creator',
    email: 'export@peelstudio.test',
    accessToken: 'export-google-token',
    expiresAt: '2026-12-25T00:00:00Z',
  );
}

AuthSession _reviewerDemoSession() {
  return const AuthSession(
    userId: 'demo-apple-review',
    tenantId: 'demo-apple-review',
    role: 'reviewer_demo',
    isAdmin: false,
    authProvider: 'review_password',
    displayName: 'App Review Demo',
    email: null,
    accessToken: 'review-export-token',
    expiresAt: '2026-12-25T00:00:00Z',
  );
}

Widget _buildExportDrawerHarness({
  required StudioController controller,
  required GlobalKey canvasRepaintKey,
  required ExportShareHandler shareHandler,
}) {
  return MaterialApp(
    theme: PeelTheme.light(),
    home: Scaffold(
      body: Column(
        children: <Widget>[
          RepaintBoundary(
            key: canvasRepaintKey,
            child: const SizedBox(
              width: 120,
              height: 120,
              child: ColoredBox(
                color: PeelColors.peelGold,
                child: Center(
                  child: SizedBox(
                    width: 48,
                    height: 48,
                    child: ColoredBox(color: PeelColors.studioIndigo),
                  ),
                ),
              ),
            ),
          ),
          Expanded(
            child: ExportDrawerSheet(
              controller: controller,
              canvasRepaintKey: canvasRepaintKey,
              onProjectDeleted: () {},
              onReturnToSignIn: () {},
              shareHandler: shareHandler,
            ),
          ),
        ],
      ),
    ),
  );
}

Future<void> _triggerPngButtonAndAwaitShare<T extends ButtonStyleButton>({
  required WidgetTester tester,
  required Finder buttonFinder,
  required Completer<void> shareCalled,
}) async {
  await tester.ensureVisible(buttonFinder);
  await tester.pumpAndSettle();
  await tester.runAsync(() async {
    tester.widget<T>(buttonFinder).onPressed!();
    final DateTime deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!shareCalled.isCompleted && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    // Allow _exportPng to finish setState after shareHandler resolves.
    await Future<void>.delayed(const Duration(milliseconds: 20));
  });
  await tester.pumpAndSettle();
}

void main() {
  group('sanitizeExportFileName', () {
    test('sanitizes titles and strips path separators', () {
      expect(
        sanitizeExportFileName('Creator Drop — 1:1 Launch', 'png'),
        'creator-drop-1-1-launch.png',
      );
      expect(
        sanitizeExportFileName('../../etc/passwd', '.SVG'),
        'etc-passwd.svg',
      );
      expect(
        sanitizeExportFileName(r'folder\sub/name?*', 'png'),
        'folder-sub-name.png',
      );
    });

    test('falls back to peel-design when title has no usable characters', () {
      expect(sanitizeExportFileName('', 'png'), 'peel-design.png');
      expect(sanitizeExportFileName('/// *** ...', 'svg'), 'peel-design.svg');
    });
  });

  group('ExportDrawerSheet Build 1.0 (8) save/share', () {
    testWidgets(
      'PNG 1x and 2x export pass valid PNG bytes and popover origin and report success',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1024, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final StudioController controller = StudioController();
        controller.setAuthenticatedSession(_authenticatedGoogleSession());
        controller.openProject(controller.projects.first.id);

        final GlobalKey canvasRepaintKey = GlobalKey();
        final List<_CapturedShareCall> calls = <_CapturedShareCall>[];
        Completer<void> shareCalled = Completer<void>();

        Future<ExportShareResult> mockShare({
          required Uint8List bytes,
          required String fileName,
          required String mimeType,
          String? subject,
          Rect? sharePositionOrigin,
        }) async {
          calls.add(
            _CapturedShareCall(
              bytes: bytes,
              fileName: fileName,
              mimeType: mimeType,
              subject: subject,
              sharePositionOrigin: sharePositionOrigin,
            ),
          );
          if (!shareCalled.isCompleted) {
            shareCalled.complete();
          }
          return ExportShareResult(
            outcome: ExportShareOutcome.shared,
            message: 'Shared $fileName',
            byteLength: bytes.length,
          );
        }

        await tester.pumpWidget(
          _buildExportDrawerHarness(
            controller: controller,
            canvasRepaintKey: canvasRepaintKey,
            shareHandler: mockShare,
          ),
        );
        await tester.pumpAndSettle();

        // 1x PNG export
        final Finder png1xButton = find.byKey(const Key('export-png-1x-button'));
        await _triggerPngButtonAndAwaitShare<OutlinedButton>(
          tester: tester,
          buttonFinder: png1xButton,
          shareCalled: shareCalled,
        );
        expect(shareCalled.isCompleted, isTrue);

        expect(calls.length, 1);
        expect(calls[0].mimeType, 'image/png');
        expect(calls[0].fileName, endsWith('.png'));
        expect(calls[0].bytes.length, greaterThan(8));
        // Valid PNG magic header: 89 50 4E 47
        expect(
          calls[0].bytes.sublist(0, 4),
          equals(<int>[0x89, 0x50, 0x4E, 0x47]),
        );
        expect(calls[0].sharePositionOrigin, isNotNull);
        expect(calls[0].sharePositionOrigin!.width, greaterThan(0));
        expect(calls[0].sharePositionOrigin!.height, greaterThan(0));

        expect(find.byKey(const Key('export-feedback-banner')), findsOneWidget);
        expect(find.textContaining('Shared/saved PNG'), findsOneWidget);
        expect(find.textContaining('120x120'), findsOneWidget);

        // 2x PNG export
        shareCalled = Completer<void>();
        final Finder png2xButton = find.byKey(const Key('export-png-2x-button'));
        await _triggerPngButtonAndAwaitShare<FilledButton>(
          tester: tester,
          buttonFinder: png2xButton,
          shareCalled: shareCalled,
        );
        expect(shareCalled.isCompleted, isTrue);

        expect(calls.length, 2);
        expect(calls[1].mimeType, 'image/png');
        expect(calls[1].fileName, endsWith('.png'));
        expect(
          calls[1].bytes.sublist(0, 4),
          equals(<int>[0x89, 0x50, 0x4E, 0x47]),
        );
        expect(calls[1].sharePositionOrigin, isNotNull);
        expect(find.textContaining('Shared/saved PNG'), findsOneWidget);
        expect(find.textContaining('240x240'), findsOneWidget);
      },
    );

    testWidgets(
      'PNG dismissal reports cancelled and never shows false Shared/Saved success',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1024, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final StudioController controller = StudioController();
        controller.setAuthenticatedSession(_authenticatedGoogleSession());
        controller.openProject(controller.projects.first.id);

        final GlobalKey canvasRepaintKey = GlobalKey();
        final Completer<void> shareCalled = Completer<void>();

        Future<ExportShareResult> mockDismissedShare({
          required Uint8List bytes,
          required String fileName,
          required String mimeType,
          String? subject,
          Rect? sharePositionOrigin,
        }) async {
          if (!shareCalled.isCompleted) {
            shareCalled.complete();
          }
          return ExportShareResult(
            outcome: ExportShareOutcome.dismissed,
            message: 'Export cancelled.',
            byteLength: bytes.length,
          );
        }

        await tester.pumpWidget(
          _buildExportDrawerHarness(
            controller: controller,
            canvasRepaintKey: canvasRepaintKey,
            shareHandler: mockDismissedShare,
          ),
        );
        await tester.pumpAndSettle();

        final Finder png1xButton = find.byKey(const Key('export-png-1x-button'));
        await _triggerPngButtonAndAwaitShare<OutlinedButton>(
          tester: tester,
          buttonFinder: png1xButton,
          shareCalled: shareCalled,
        );
        expect(shareCalled.isCompleted, isTrue);

        expect(find.byKey(const Key('export-feedback-banner')), findsOneWidget);
        expect(find.textContaining('cancelled'), findsOneWidget);
        expect(find.textContaining('Shared/saved'), findsNothing);
        expect(find.textContaining('Saved'), findsNothing);
      },
    );

    testWidgets(
      'SVG Save/Share passes UTF-8 <svg bytes and handles dismissal cleanly',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1024, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final StudioController controller = StudioController();
        controller.setAuthenticatedSession(_authenticatedGoogleSession());
        controller.openProject(controller.projects.first.id);

        final GlobalKey canvasRepaintKey = GlobalKey();
        final List<_CapturedShareCall> calls = <_CapturedShareCall>[];
        ExportShareOutcome nextOutcome = ExportShareOutcome.shared;

        Future<ExportShareResult> mockSvgShare({
          required Uint8List bytes,
          required String fileName,
          required String mimeType,
          String? subject,
          Rect? sharePositionOrigin,
        }) async {
          calls.add(
            _CapturedShareCall(
              bytes: bytes,
              fileName: fileName,
              mimeType: mimeType,
              subject: subject,
              sharePositionOrigin: sharePositionOrigin,
            ),
          );
          return ExportShareResult(
            outcome: nextOutcome,
            message: nextOutcome == ExportShareOutcome.dismissed
                ? 'Export cancelled.'
                : 'Shared $fileName',
            byteLength: bytes.length,
          );
        }

        await tester.pumpWidget(
          _buildExportDrawerHarness(
            controller: controller,
            canvasRepaintKey: canvasRepaintKey,
            shareHandler: mockSvgShare,
          ),
        );
        await tester.pumpAndSettle();

        final Finder svgShareButton =
            find.byKey(const Key('export-share-svg-button'));
        await tester.ensureVisible(svgShareButton);
        await tester.pumpAndSettle();
        await tester.tap(svgShareButton);
        await tester.pumpAndSettle();

        expect(calls.length, 1);
        expect(calls[0].mimeType, 'image/svg+xml');
        expect(calls[0].fileName, endsWith('.svg'));
        expect(calls[0].sharePositionOrigin, isNotNull);
        final String decodedSvg = utf8.decode(calls[0].bytes);
        expect(decodedSvg, contains('<svg'));
        expect(decodedSvg, contains('</svg>'));
        expect(find.textContaining('Shared/saved SVG'), findsOneWidget);

        // Dismissed SVG share
        nextOutcome = ExportShareOutcome.dismissed;
        await tester.tap(svgShareButton);
        await tester.pumpAndSettle();

        expect(calls.length, 2);
        expect(find.textContaining('SVG export cancelled.'), findsOneWidget);
        expect(find.textContaining('Shared/saved SVG'), findsNothing);
      },
    );

    testWidgets(
      'quota panel clearly displays 1 credit copy alongside generation limits',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1024, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final StudioController controller = StudioController();
        controller.setAuthenticatedSession(_reviewerDemoSession());
        controller.openProject(controller.projects.first.id);

        final GlobalKey canvasRepaintKey = GlobalKey();

        await tester.pumpWidget(
          _buildExportDrawerHarness(
            controller: controller,
            canvasRepaintKey: canvasRepaintKey,
            shareHandler: ({
              required Uint8List bytes,
              required String fileName,
              required String mimeType,
              String? subject,
              Rect? sharePositionOrigin,
            }) async {
              return const ExportShareResult(
                outcome: ExportShareOutcome.shared,
                message: 'ok',
              );
            },
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('AI Quota & Studio Limits'), findsOneWidget);
        expect(find.text('Reviewer Demo (AI Disabled)'), findsOneWidget);
        expect(find.textContaining('Local Studio'), findsNothing);
        expect(find.textContaining('1 credit'), findsWidgets);
        expect(find.textContaining('0 credits'), findsWidgets);
        expect(find.text('Allowed Resolution'), findsOneWidget);
      },
    );
  });
}
