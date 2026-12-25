import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/models/layer_effects.dart';
import 'package:peel_studio/models/layer_model.dart';
import 'package:peel_studio/models/project_model.dart';
import 'package:peel_studio/screens/editor_screen.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/state/studio_controller.dart';
import 'package:peel_studio/theme/peel_theme.dart';
import 'package:peel_studio/widgets/layered_canvas.dart';

/// Valid 1x1 transparent PNG (original image layer).
const String _originalPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

/// Valid 1x1 opaque red PNG (edited preview result, distinct from original).
const String _editedPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC';

class _RecordingB8Transport implements AuthHttpTransport {
  _RecordingB8Transport(this.handler);

  final Future<AuthHttpResponse> Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) handler;

  final List<String> requests = <String>[];
  final List<Map<String, dynamic>> postBodies = <Map<String, dynamic>>[];

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) {
    requests.add('$method ${uri.path}');
    if (method == 'POST' && body != null) {
      try {
        final Object? decoded = jsonDecode(body);
        if (decoded is Map<String, dynamic>) {
          postBodies.add(decoded);
        }
      } catch (_) {
        // Ignore non-JSON bodies in tests.
      }
    }
    return handler(method, uri, headers, body);
  }
}

AuthSession _googleSession() {
  return const AuthSession(
    userId: 'google:creator-b8',
    tenantId: 'tenant:creator-b8',
    role: 'beta_creator',
    isAdmin: false,
    authProvider: 'google',
    displayName: 'B8 Creator',
    email: 'creator-b8@example.com',
    accessToken: 'google-token-b8',
    expiresAt: '2026-12-25T00:00:00Z',
  );
}

AuthHttpResponse _quotaStatusResponse({
  int dailyUsed = 2,
  int dailyRemaining = 13,
  int monthlyUsed = 12,
  int monthlyRemaining = 88,
}) {
  return AuthHttpResponse(
    statusCode: 200,
    body: jsonEncode(<String, Object?>{
      'daily_limit': 15,
      'daily_used': dailyUsed,
      'daily_remaining': dailyRemaining,
      'reset_at': '2026-12-25T00:00:00Z',
      'monthly_global_cap': 100,
      'monthly_global_used': monthlyUsed,
      'monthly_remaining': monthlyRemaining,
      'unit_price_configured': true,
      'generation_enabled': dailyRemaining > 0 && monthlyRemaining > 0,
      'fail_closed_reason': null,
    }),
  );
}

Map<String, Object?> _jobSummaryMap({
  required String jobId,
  required String status,
  required String idempotencyKey,
  required String promptPreview,
  int dailyUsed = 3,
  int dailyRemaining = 12,
  int monthlyUsed = 13,
  int monthlyRemaining = 87,
}) {
  return <String, Object?>{
    'job_id': jobId,
    'idempotency_key': idempotencyKey,
    'status': status,
    'mode': 'layer_edit',
    'aspect_ratio': '1:1',
    'prompt_preview': promptPreview,
    'style_preset': null,
    'has_upload': true,
    'created_at': '2026-12-24T06:00:00Z',
    'updated_at': '2026-12-24T06:00:05Z',
    'started_at': status == 'queued' ? null : '2026-12-24T06:00:01Z',
    'completed_at': (status == 'succeeded' || status == 'failed')
        ? '2026-12-24T06:00:05Z'
        : null,
    'expires_at': '2026-12-25T06:00:00Z',
    'duration_ms': status == 'succeeded' ? 2400 : null,
    'layer_count': status == 'succeeded' ? 1 : null,
    'error_code': null,
    'error_message': null,
    'target_project_id': 'proj-b8-editor',
    'target_layer_id': 'layer-image-1',
    'target_layer_name': 'Hero Subject',
    'quota': <String, Object?>{
      'daily_used': dailyUsed,
      'daily_limit': 15,
      'daily_remaining': dailyRemaining,
      'reset_at': '2026-12-25T00:00:00Z',
      'monthly_used': monthlyUsed,
      'monthly_limit': 100,
      'monthly_remaining': monthlyRemaining,
    },
  };
}

Map<String, Object?> _jobResultMap({
  int dailyUsed = 3,
  int dailyRemaining = 12,
  int monthlyUsed = 13,
  int monthlyRemaining = 87,
}) {
  return <String, Object?>{
    'mode': 'layer_edit',
    'aspect_ratio': '1:1',
    'canvas_width': 1024,
    'canvas_height': 1024,
    'svg_markup': null,
    'preview_png_base64': _editedPngBase64,
    'layers': <Map<String, Object?>>[
      <String, Object?>{
        'id': 'layer-edit-out',
        'name': 'Hero Subject',
        'type': 'image',
        'x': 0.0,
        'y': 0.0,
        'width': 1024.0,
        'height': 1024.0,
        'rotation': 0.0,
        'visible': true,
        'locked': false,
        'z_index': 0,
        'image_png_base64': _editedPngBase64,
      },
    ],
    'quota': <String, Object?>{
      'daily_used': dailyUsed,
      'daily_limit': 15,
      'daily_remaining': dailyRemaining,
      'reset_at': '2026-12-25T00:00:00Z',
      'monthly_used': monthlyUsed,
      'monthly_limit': 100,
      'monthly_remaining': monthlyRemaining,
    },
  };
}

StudioProject _buildB8TestProject({bool imageLocked = false}) {
  final Uint8List originalBytes = base64Decode(_originalPngBase64);
  return StudioProject(
    id: 'proj-b8-editor',
    title: 'B8 Effects Studio Project',
    preset: AspectPreset.square1x1,
    backgroundColor: const Color(0xFFFFFFFF),
    updatedAt: DateTime.utc(2026, 12, 24, 12, 0),
    layers: <CanvasLayer>[
      const CanvasLayer(
        id: 'layer-shape-1',
        name: 'Backdrop Card',
        type: LayerType.shape,
        shapeKind: ShapeKind.roundedCard,
        x: 60,
        y: 60,
        width: 320,
        height: 240,
        fillColor: Color(0xFFF5B800),
      ),
      CanvasLayer(
        id: 'layer-image-1',
        name: 'Hero Subject',
        type: LayerType.image,
        x: 200,
        y: 220,
        width: 420,
        height: 320,
        locked: imageLocked,
        imagePngBase64: _originalPngBase64,
        imageBytes: originalBytes,
      ),
      const CanvasLayer(
        id: 'layer-text-1',
        name: 'Promo Headline',
        type: LayerType.text,
        x: 100,
        y: 100,
        width: 600,
        height: 140,
        text: 'PEEL STUDIO',
        fontSize: 64,
        fillColor: Color(0xFF111827),
      ),
    ],
  );
}

void main() {
  group('Build 1.0 (8) Effects Panel, Editor Controls & Layer Regen UX', () {
    testWidgets(
      'renders with zero overflow on desktop (1280x800), phone (375x812), and narrow phone (320x640)',
      (WidgetTester tester) async {
        final List<FlutterErrorDetails> flutterErrors = <FlutterErrorDetails>[];
        final void Function(FlutterErrorDetails)? originalOnError =
            FlutterError.onError;
        FlutterError.onError = (FlutterErrorDetails details) {
          flutterErrors.add(details);
        };
        addTearDown(() {
          FlutterError.onError = originalOnError;
        });

        final StudioProject project = _buildB8TestProject();
        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
        );
        addTearDown(controller.dispose);
        controller.openProject(project.id);
        controller.selectLayer('layer-image-1');

        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        // 1. Desktop (1280x800)
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('editor-rail-effects')), findsOneWidget);
        expect(find.byKey(const Key('right-tab-effects')), findsOneWidget);
        await tester.tap(find.byKey(const Key('right-tab-effects')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('effects-panel-root')), findsOneWidget);
        expect(flutterErrors, isEmpty);

        // 2. Standard Phone (375x812)
        tester.view.physicalSize = const Size(375, 812);
        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('mobile-nav-effects')), findsOneWidget);
        await tester.tap(find.byKey(const Key('mobile-nav-effects')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('mobile-effects-sheet')), findsOneWidget);
        expect(find.byKey(const Key('effects-panel-root')), findsOneWidget);
        expect(flutterErrors, isEmpty);

        Navigator.of(
          tester.element(find.byKey(const Key('mobile-effects-sheet'))),
        ).pop();
        await tester.pumpAndSettle();

        // 3. Narrow Phone (320x640)
        tester.view.physicalSize = const Size(320, 640);
        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('mobile-nav-effects')));
        await tester.pumpAndSettle();

        expect(find.byKey(const Key('mobile-effects-sheet')), findsOneWidget);
        expect(find.byKey(const Key('effects-panel-root')), findsOneWidget);
        expect(flutterErrors, isEmpty);
      },
    );

    testWidgets(
      'supports presets, duotone, adjustments, shadow, glow, blend mode, text effects, shape gradient, and single-step slider undo',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final StudioProject project = _buildB8TestProject();
        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
        );
        addTearDown(controller.dispose);
        controller.openProject(project.id);
        controller.selectLayer('layer-image-1');

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('right-tab-effects')));
        await tester.pumpAndSettle();

        // Preset Vivid + Strength
        await tester.tap(find.byKey(const Key('effects-preset-vivid')));
        await tester.pumpAndSettle();
        expect(
          controller.selectedLayer!.effects.preset,
          LayerFilterPreset.vivid,
        );

        final Slider strengthSlider = tester.widget<Slider>(
          find.byKey(const Key('effects-preset-strength-slider')),
        );
        strengthSlider.onChangeStart?.call(1.0);
        strengthSlider.onChanged?.call(0.5);
        strengthSlider.onChangeEnd?.call(0.5);
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.effects.presetStrength, 0.5);

        // Duotone preset + Dark/Light swatches
        await tester.ensureVisible(
          find.byKey(const Key('effects-preset-duotone')),
        );
        await tester.tap(find.byKey(const Key('effects-preset-duotone')));
        await tester.pumpAndSettle();
        expect(
          controller.selectedLayer!.effects.preset,
          LayerFilterPreset.duotone,
        );

        final Finder duotoneDarkSwatch =
            find.byKey(const Key('effects-duotone-dark-#4F46E5'));
        await tester.ensureVisible(duotoneDarkSwatch);
        await tester.tap(duotoneDarkSwatch);
        await tester.pumpAndSettle();
        expect(
          controller.selectedLayer!.effects.duotoneDark,
          const Color(0xFF4F46E5),
        );

        final Finder duotoneLightSwatch =
            find.byKey(const Key('effects-duotone-light-#10B981'));
        await tester.ensureVisible(duotoneLightSwatch);
        await tester.tap(duotoneLightSwatch);
        await tester.pumpAndSettle();
        expect(
          controller.selectedLayer!.effects.duotoneLight,
          const Color(0xFF10B981),
        );

        // Single-step slider undo for Brightness adjustment
        final Finder brightnessFinder =
            find.byKey(const Key('effects-adj-brightness-slider'));
        await tester.ensureVisible(brightnessFinder);
        final Slider brightnessSlider = tester.widget<Slider>(brightnessFinder);
        brightnessSlider.onChangeStart?.call(0.0);
        brightnessSlider.onChanged?.call(0.2);
        brightnessSlider.onChanged?.call(0.45);
        brightnessSlider.onChanged?.call(0.6);
        brightnessSlider.onChangeEnd?.call(0.6);
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.effects.adjustments.brightness, 0.6);

        // One single Undo reverts the entire drag back to 0.0!
        controller.undo();
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.effects.adjustments.brightness, 0.0);

        // Individual adjustment reset button
        brightnessSlider.onChanged?.call(0.35);
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.effects.adjustments.brightness, 0.35);
        await tester.ensureVisible(
          find.byKey(const Key('effects-adj-brightness-reset')),
        );
        await tester.tap(find.byKey(const Key('effects-adj-brightness-reset')));
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.effects.adjustments.brightness, 0.0);

        // Drop Shadow toggle
        final Finder shadowToggle =
            find.byKey(const Key('effects-shadow-toggle'));
        await tester.ensureVisible(shadowToggle);
        await tester.tap(shadowToggle);
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.effects.shadow.enabled, isTrue);

        // Glow toggle
        final Finder glowToggle = find.byKey(const Key('effects-glow-toggle'));
        await tester.ensureVisible(glowToggle);
        await tester.tap(glowToggle);
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.effects.glow.enabled, isTrue);

        // Blend Mode Multiply
        final Finder multiplyChip =
            find.byKey(const Key('effects-blend-multiply'));
        await tester.ensureVisible(multiplyChip);
        await tester.tap(multiplyChip);
        await tester.pumpAndSettle();
        expect(
          controller.selectedLayer!.effects.blendMode,
          LayerBlendMode.multiply,
        );

        // Text Effects on LayerType.text
        controller.selectLayer('layer-text-1');
        await tester.pumpAndSettle();
        final Finder neonChip = find.byKey(const Key('effects-text-neon'));
        await tester.ensureVisible(neonChip);
        await tester.tap(neonChip);
        await tester.pumpAndSettle();
        expect(
          controller.selectedLayer!.effects.textEffect.style,
          TextEffectStyle.neon,
        );

        // Shape Gradient Fill on LayerType.shape
        controller.selectLayer('layer-shape-1');
        await tester.pumpAndSettle();
        final Finder gradToggle =
            find.byKey(const Key('effects-shape-gradient-toggle'));
        await tester.ensureVisible(gradToggle);
        await tester.tap(gradToggle);
        await tester.pumpAndSettle();
        expect(
          controller.selectedLayer!.effects.shapeGradient.enabled,
          isTrue,
        );
      },
    );

    testWidgets(
      'supports Compare Original (resets on selection change), Copy/Paste Style, Reset All, lock guards, and Page Background',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final StudioProject project = _buildB8TestProject();
        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
        );
        addTearDown(controller.dispose);
        controller.openProject(project.id);
        controller.selectLayer('layer-image-1');

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const Key('right-tab-effects')));
        await tester.pumpAndSettle();

        // Apply preset & toggle Compare Original
        await tester.tap(find.byKey(const Key('effects-preset-cinema')));
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const Key('effects-compare-original-toggle')),
        );
        await tester.pumpAndSettle();
        expect(
          tester.widget<LayeredCanvas>(find.byType(LayeredCanvas)).compareOriginal,
          isTrue,
        );

        // Copy Style on image layer, switch to shape layer -> compareOriginal resets to false
        await tester.tap(find.byKey(const Key('effects-copy-style')));
        await tester.pumpAndSettle();
        expect(controller.hasStyleClipboard, isTrue);

        controller.selectLayer('layer-shape-1');
        await tester.pumpAndSettle();
        expect(
          tester.widget<LayeredCanvas>(find.byType(LayeredCanvas)).compareOriginal,
          isFalse,
        );

        // Paste Style onto shape layer
        await tester.tap(find.byKey(const Key('effects-paste-style')));
        await tester.pumpAndSettle();
        expect(
          controller.selectedLayer!.effects.preset,
          LayerFilterPreset.cinema,
        );

        // Reset All clears effects
        await tester.tap(find.byKey(const Key('effects-reset-all')));
        await tester.pumpAndSettle();
        expect(controller.selectedLayer!.effects, LayerEffects.none);

        // Lock guard disables controls and shows lock banner
        controller.toggleLayerLock('layer-shape-1');
        await tester.pumpAndSettle();
        expect(find.byKey(const Key('effects-locked-banner')), findsOneWidget);
        expect(
          tester
              .widget<ChoiceChip>(find.byKey(const Key('effects-preset-vivid')))
              .onSelected,
          isNull,
        );
        expect(
          tester
              .widget<Slider>(
                find.byKey(const Key('effects-adj-brightness-slider')),
              )
              .onChanged,
          isNull,
        );
        expect(
          tester
              .widget<Switch>(find.byKey(const Key('effects-shadow-toggle')))
              .onChanged,
          isNull,
        );
        expect(
          tester
              .widget<OutlinedButton>(
                find.byKey(const Key('effects-paste-style')),
              )
              .onPressed,
          isNull,
        );

        // Page Background in Arrange tab
        await tester.tap(find.byKey(const Key('right-tab-arrange')));
        await tester.pumpAndSettle();
        final Finder arrangeScrollable = find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first;
        final ScrollPosition arrangePos =
            tester.state<ScrollableState>(arrangeScrollable).position;
        arrangePos.jumpTo(arrangePos.maxScrollExtent);
        await tester.pumpAndSettle();

        final Finder bgSwatch =
            find.byKey(const Key('arrange-page-bg-swatch-#111827'));
        await tester.scrollUntilVisible(
          bgSwatch,
          200,
          scrollable: arrangeScrollable,
        );
        await tester.ensureVisible(bgSwatch);
        await tester.pumpAndSettle();
        await tester.tap(bgSwatch);
        await tester.pumpAndSettle();
        expect(
          controller.activeProject!.backgroundColor,
          const Color(0xFF111827),
        );

        final Finder bgHex = find.byKey(const Key('arrange-page-bg-hex'));
        await tester.scrollUntilVisible(
          bgHex,
          200,
          scrollable: arrangeScrollable,
        );
        await tester.ensureVisible(bgHex);
        await tester.pumpAndSettle();
        await tester.enterText(bgHex, '#F5B800');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await tester.pumpAndSettle();
        expect(
          controller.activeProject!.backgroundColor,
          const Color(0xFFF5B800),
        );
      },
    );

    testWidgets(
      'AI Re-Prompt shows 1-credit transparency, direct Regenerate (1 credit) sends fresh idempotency_key, and guards double-submit & exhaustion',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        int postSeq = 0;
        Completer<AuthHttpResponse>? secondPostCompleter;
        int currentDailyUsed = 2;
        int currentDailyRemaining = 13;
        int currentMonthlyUsed = 12;
        int currentMonthlyRemaining = 88;

        final _RecordingB8Transport transport = _RecordingB8Transport(
          (
            String method,
            Uri uri,
            Map<String, String> headers,
            String? body,
          ) async {
            if (method == 'GET' && uri.path == '/api/v1/quota/status') {
              return _quotaStatusResponse(
                dailyUsed: currentDailyUsed,
                dailyRemaining: currentDailyRemaining,
                monthlyUsed: currentMonthlyUsed,
                monthlyRemaining: currentMonthlyRemaining,
              );
            }
            if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
              postSeq += 1;
              final Map<String, dynamic> decoded =
                  jsonDecode(body ?? '{}') as Map<String, dynamic>;
              final String idemKey =
                  (decoded['idempotency_key'] as String?) ?? 'missing';
              final String prompt =
                  (decoded['prompt'] as String?) ?? 'Recolor car';
              if (postSeq == 2 && secondPostCompleter != null) {
                return secondPostCompleter.future;
              }
              currentDailyUsed += 1;
              currentDailyRemaining -= 1;
              currentMonthlyUsed += 1;
              currentMonthlyRemaining -= 1;
              return AuthHttpResponse(
                statusCode: 202,
                body: jsonEncode(
                  _jobSummaryMap(
                    jobId: 'job_b8_regen_$postSeq',
                    status: 'succeeded',
                    idempotencyKey: idemKey,
                    promptPreview: prompt,
                    dailyUsed: currentDailyUsed,
                    dailyRemaining: currentDailyRemaining,
                    monthlyUsed: currentMonthlyUsed,
                    monthlyRemaining: currentMonthlyRemaining,
                  ),
                ),
              );
            }
            if (method == 'GET' &&
                uri.path.startsWith('/api/v1/generate/jobs/job_b8_regen_')) {
              final String jobId = uri.path.split('/').last;
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  ..._jobSummaryMap(
                    jobId: jobId,
                    status: 'succeeded',
                    idempotencyKey: 'idem-$jobId',
                    promptPreview: 'Make it metallic gold',
                    dailyUsed: currentDailyUsed,
                    dailyRemaining: currentDailyRemaining,
                    monthlyUsed: currentMonthlyUsed,
                    monthlyRemaining: currentMonthlyRemaining,
                  ),
                  'result': _jobResultMap(
                    dailyUsed: currentDailyUsed,
                    dailyRemaining: currentDailyRemaining,
                    monthlyUsed: currentMonthlyUsed,
                    monthlyRemaining: currentMonthlyRemaining,
                  ),
                }),
              );
            }
            return const AuthHttpResponse(statusCode: 404, body: '{}');
          },
        );

        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.test',
          transport: transport,
        );
        final StudioProject project = _buildB8TestProject();
        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
        );
        addTearDown(controller.dispose);
        controller.setAuthenticatedSession(_googleSession());
        await controller.syncQuotaStatus(service);
        controller.openProject(project.id);
        controller.selectLayer('layer-image-1');

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              generateService: service,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Open AI Re-Prompt sheet
        await tester.tap(
          find.byKey(const Key('editor-open-layer-reprompt-button')),
        );
        await tester.pumpAndSettle();

        // Credit transparency visible before spending
        expect(find.textContaining('1 credit'), findsWidgets);
        expect(find.textContaining('0 credits'), findsWidgets);

        // Submit initial prompt
        await tester.enterText(
          find.byKey(const Key('editor-layer-reprompt-field')),
          'Make it metallic gold',
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('editor-layer-reprompt-submit')));
        await tester.pumpAndSettle();

        // Completed preview shows Regenerate (1 credit) button
        final Finder regenButton =
            find.byKey(const Key('layer-reprompt-regenerate-button'));
        expect(regenButton, findsOneWidget);
        expect(find.text('Regenerate (1 credit)'), findsOneWidget);

        // Test double-submit in-flight guard on Regenerate (1 credit)
        secondPostCompleter = Completer<AuthHttpResponse>();
        await tester.ensureVisible(regenButton);
        await tester.tap(regenButton);
        await tester.pump();

        // Second tap while in flight is ignored (button disabled & guard active)
        await tester.tap(regenButton, warnIfMissed: false);
        await tester.pump();
        expect(transport.postBodies.length, 2);

        // Complete the second POST with 0 daily credits left (exhausted!)
        currentDailyUsed = 15;
        currentDailyRemaining = 0;
        currentMonthlyUsed += 1;
        currentMonthlyRemaining -= 1;
        secondPostCompleter.complete(
          AuthHttpResponse(
            statusCode: 202,
            body: jsonEncode(
              _jobSummaryMap(
                jobId: 'job_b8_regen_2',
                status: 'succeeded',
                idempotencyKey:
                    transport.postBodies[1]['idempotency_key'] as String,
                promptPreview: 'Make it metallic gold',
                dailyUsed: currentDailyUsed,
                dailyRemaining: currentDailyRemaining,
                monthlyUsed: currentMonthlyUsed,
                monthlyRemaining: currentMonthlyRemaining,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Verify fresh idempotency_key, same prompt, same original PNG
        expect(transport.postBodies.length, 2);
        final String key1 =
            transport.postBodies[0]['idempotency_key'] as String;
        final String key2 =
            transport.postBodies[1]['idempotency_key'] as String;
        expect(key1, isNotEmpty);
        expect(key2, isNotEmpty);
        expect(key2, isNot(equals(key1)));
        expect(transport.postBodies[1]['prompt'], 'Make it metallic gold');
        expect(
          transport.postBodies[1]['image_base64'],
          transport.postBodies[0]['image_base64'],
        );

        // Exhaustion guard: dailyRemaining == 0 disables Regenerate (1 credit)
        final OutlinedButton exhaustedBtn =
            tester.widget<OutlinedButton>(regenButton);
        expect(exhaustedBtn.onPressed, isNull);
        expect(transport.postBodies.length, 2);
      },
    );

    testWidgets(
      'blocks Regenerate (1 credit) for restored jobs with truncated promptPreview and preserves full in-memory prompt for active-session long prompts',
      (WidgetTester tester) async {
        tester.view.physicalSize = const Size(1280, 800);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        const String longFullPrompt =
            'Recolor this hero product layer to brushed champagne gold with soft studio rim highlights, subtle matte texture, and balanced neutral shadows for a clean social campaign';
        const String truncatedPreview =
            'Recolor this hero product layer to brushed champagne gold with soft studio rim highlights, subtle matte texture, and...';

        int postSeq = 0;
        final _RecordingB8Transport transport = _RecordingB8Transport(
          (
            String method,
            Uri uri,
            Map<String, String> headers,
            String? body,
          ) async {
            if (method == 'GET' && uri.path == '/api/v1/quota/status') {
              return _quotaStatusResponse();
            }
            if (method == 'GET' && uri.path == '/api/v1/generate/jobs') {
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  'jobs': <Map<String, Object?>>[
                    _jobSummaryMap(
                      jobId: 'job_b8_restored_trunc',
                      status: 'succeeded',
                      idempotencyKey: 'idem-restored-1',
                      promptPreview: truncatedPreview,
                    ),
                  ],
                }),
              );
            }
            if (method == 'GET' &&
                uri.path == '/api/v1/generate/jobs/job_b8_restored_trunc') {
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  ..._jobSummaryMap(
                    jobId: 'job_b8_restored_trunc',
                    status: 'succeeded',
                    idempotencyKey: 'idem-restored-1',
                    promptPreview: truncatedPreview,
                  ),
                  'result': _jobResultMap(),
                }),
              );
            }
            if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
              postSeq += 1;
              final Map<String, dynamic> decoded =
                  jsonDecode(body ?? '{}') as Map<String, dynamic>;
              final String idemKey =
                  (decoded['idempotency_key'] as String?) ?? 'missing';
              return AuthHttpResponse(
                statusCode: 202,
                body: jsonEncode(
                  _jobSummaryMap(
                    jobId: 'job_b8_long_$postSeq',
                    status: 'succeeded',
                    idempotencyKey: idemKey,
                    promptPreview: truncatedPreview,
                  ),
                ),
              );
            }
            if (method == 'GET' &&
                uri.path.startsWith('/api/v1/generate/jobs/job_b8_long_')) {
              final String jobId = uri.path.split('/').last;
              return AuthHttpResponse(
                statusCode: 200,
                body: jsonEncode(<String, Object?>{
                  ..._jobSummaryMap(
                    jobId: jobId,
                    status: 'succeeded',
                    idempotencyKey: 'idem-$jobId',
                    promptPreview: truncatedPreview,
                  ),
                  'result': _jobResultMap(),
                }),
              );
            }
            return const AuthHttpResponse(statusCode: 404, body: '{}');
          },
        );

        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.test',
          transport: transport,
        );
        final StudioProject project = _buildB8TestProject();
        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
        );
        addTearDown(controller.dispose);
        controller.setAuthenticatedSession(_googleSession());
        await controller.syncQuotaStatus(service);
        await controller.syncBackgroundJobs(service);
        controller.openProject(project.id);
        controller.selectLayer('layer-image-1');

        await tester.pumpWidget(
          MaterialApp(
            theme: PeelTheme.light(),
            home: EditorScreen(
              controller: controller,
              generateService: service,
              onBackToProjects: () {},
              onReturnToSignIn: () {},
            ),
          ),
        );
        await tester.pumpAndSettle();

        // 1. Reopen restored job with truncated promptPreview -> Regenerate disabled + inline notice!
        await tester.tap(
          find.byKey(const Key('editor-open-layer-reprompt-button')),
        );
        await tester.pumpAndSettle();

        final Finder regenBtn =
            find.byKey(const Key('layer-reprompt-regenerate-button'));
        expect(regenBtn, findsOneWidget);
        expect(tester.widget<OutlinedButton>(regenBtn).onPressed, isNull);
        expect(
          find.byKey(const Key('layer-reprompt-truncated-prompt-notice')),
          findsOneWidget,
        );
        expect(transport.postBodies, isEmpty);

        // 2. Tap "Edit Again with New Prompt", submit a >120 char prompt whose server preview is truncated.
        await tester.ensureVisible(
          find.byKey(const Key('editor-layer-reprompt-edit-again')),
        );
        await tester.tap(
          find.byKey(const Key('editor-layer-reprompt-edit-again')),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const Key('editor-layer-reprompt-field')),
          longFullPrompt,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const Key('editor-layer-reprompt-submit')));
        await tester.pumpAndSettle();

        // Even though prompt_preview ends in '...', the active session holds the full prompt in-memory!
        expect(
          find.byKey(const Key('layer-reprompt-truncated-prompt-notice')),
          findsNothing,
        );
        expect(tester.widget<OutlinedButton>(regenBtn).onPressed, isNotNull);

        await tester.ensureVisible(regenBtn);
        await tester.tap(regenBtn);
        await tester.pumpAndSettle();

        expect(transport.postBodies.length, 2);
        expect(transport.postBodies[1]['prompt'], longFullPrompt);
        expect(
          transport.postBodies[1]['idempotency_key'],
          isNot(equals(transport.postBodies[0]['idempotency_key'])),
        );
      },
    );
  });
}
