import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/models/layer_model.dart';
import 'package:peel_studio/models/project_model.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/services/svg_exporter.dart';

/// Valid 1x1 transparent PNG encoded as base64.
const String _validPngBase64 =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

class _RecordingTransport implements AuthHttpTransport {
  _RecordingTransport(this.responder);

  final Future<AuthHttpResponse> Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) responder;

  String? lastMethod;
  Uri? lastUri;
  Map<String, String>? lastHeaders;
  String? lastBody;
  int callCount = 0;

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    callCount += 1;
    lastMethod = method;
    lastUri = uri;
    lastHeaders = headers;
    lastBody = body;
    return responder(method, uri, headers, body);
  }
}

void main() {
  group('GenerateService contract & security invariants', () {
    test('default timeout is 330 seconds (>= 300s) and enforces HTTPS', () {
      expect(
        GenerateService.defaultTimeout,
        const Duration(seconds: 330),
      );
      expect(
        GenerateService.defaultTimeout.inSeconds,
        greaterThanOrEqualTo(300),
      );
      expect(
        GenerateService(apiBaseUrl: 'https://api.peelstudio.example')
            .isConfigured,
        isTrue,
      );
      expect(
        GenerateService(apiBaseUrl: 'http://localhost:8000').isConfigured,
        isTrue,
      );
      expect(
        GenerateService(apiBaseUrl: 'http://api.peelstudio.example')
            .isConfigured,
        isFalse,
      );
      expect(GenerateService(apiBaseUrl: '').isConfigured, isFalse);
    });

    test('validates PNG and JPEG magic bytes and 5 MB upload ceiling', () {
      final Uint8List pngBytes = base64Decode(_validPngBase64);
      final ImageUploadValidation pngResult =
          GenerateService.validateUploadBytes(pngBytes);
      expect(pngResult.isValid, isTrue);
      expect(pngResult.mimeType, 'image/png');

      final Uint8List jpegBytes =
          Uint8List.fromList(<int>[0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]);
      final ImageUploadValidation jpegResult =
          GenerateService.validateUploadBytes(jpegBytes);
      expect(jpegResult.isValid, isTrue);
      expect(jpegResult.mimeType, 'image/jpeg');

      final Uint8List invalidBytes =
          Uint8List.fromList(<int>[0x47, 0x49, 0x46, 0x38, 0x39, 0x61]); // GIF
      final ImageUploadValidation invalidResult =
          GenerateService.validateUploadBytes(invalidBytes);
      expect(invalidResult.isValid, isFalse);

      final Uint8List oversized =
          Uint8List(GenerateService.maxImageBytes + 1);
      oversized[0] = 0x89;
      oversized[1] = 0x50;
      oversized[2] = 0x4E;
      oversized[3] = 0x47;
      oversized[4] = 0x0D;
      oversized[5] = 0x0A;
      oversized[6] = 0x1A;
      oversized[7] = 0x0A;
      final ImageUploadValidation oversizeResult =
          GenerateService.validateUploadBytes(oversized);
      expect(oversizeResult.isValid, isFalse);
      expect(oversizeResult.errorMessage, contains('5 MB'));
    });

    test('sends exact svg_layering payload, Bearer header, and parses layers + quota',
        () async {
      final _RecordingTransport transport = _RecordingTransport(
        (String method, Uri uri, Map<String, String> headers,
            String? body) async {
          return AuthHttpResponse(
            statusCode: 200,
            body: jsonEncode(<String, Object?>{
              'mode': 'svg_layering',
              'aspect_ratio': '1:1',
              'canvas_width': 1080,
              'canvas_height': 1080,
              'svg_markup':
                  '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1080 1080"></svg>',
              'preview_png_base64': _validPngBase64,
              'layers': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'layer-headline',
                  'name': 'Headline',
                  'type': 'text',
                  'x': 120.0,
                  'y': 200.0,
                  'width': 840.0,
                  'height': 160.0,
                  'rotation': 0.0,
                  'visible': true,
                  'locked': false,
                  'z_index': 2,
                  'text': 'Warm Coffee Drop',
                  'font_size': 72.0,
                  'text_color_hex': '#111827',
                  'text_align': 'center',
                },
                <String, Object?>{
                  'id': 'layer-bg',
                  'name': 'Background',
                  'type': 'image',
                  'x': 0.0,
                  'y': 0.0,
                  'width': 1080.0,
                  'height': 1080.0,
                  'rotation': 0.0,
                  'visible': true,
                  'locked': false,
                  'z_index': 0,
                  'image_png_base64': _validPngBase64,
                },
                <String, Object?>{
                  'id': 'layer-pill',
                  'name': 'Promo Pill',
                  'type': 'shape',
                  'x': 120.0,
                  'y': 90.0,
                  'width': 280.0,
                  'height': 64.0,
                  'rotation': 0.0,
                  'visible': true,
                  'locked': false,
                  'z_index': 1,
                  'fill_hex': '#F5B800',
                  'stroke_hex': '#111827',
                  'stroke_width': 2.0,
                  'shape_kind': 'pill',
                },
              ],
              'quota': <String, Object?>{
                'daily_used': 3,
                'daily_limit': 15,
                'daily_remaining': 12,
                'reset_at': '2026-12-25T00:00:00Z',
                'monthly_used': 10,
                'monthly_limit': 100,
              },
            }),
          );
        },
      );

      final GenerateService service = GenerateService(
        apiBaseUrl: 'https://api.peelstudio.example/',
        transport: transport,
      );

      final GenerateResult result = await service.generate(
        accessToken: 'google-bearer-token-123',
        mode: GenerateMode.svgLayering,
        prompt: 'Minimal warm geometric coffee shop promo card',
        aspectPreset: AspectPreset.square1x1,
        stylePreset: 'studio_clean',
      );

      expect(result.isSuccess, isTrue);
      expect(result.project, isNotNull);
      expect(result.quota, isNotNull);
      expect(result.quota!.dailyUsed, 3);
      expect(result.quota!.dailyRemaining, 12);
      expect(result.quota!.monthlyUsed, 10);

      // Verify request contract
      expect(transport.callCount, 1);
      expect(transport.lastMethod, 'POST');
      expect(
        transport.lastUri.toString(),
        'https://api.peelstudio.example/api/v1/generate',
      );
      expect(
        transport.lastHeaders?['Authorization'],
        'Bearer google-bearer-token-123',
      );
      final Map<String, dynamic> sentJson =
          jsonDecode(transport.lastBody!) as Map<String, dynamic>;
      expect(sentJson['mode'], 'svg_layering');
      expect(sentJson['aspect_ratio'], '1:1');
      expect(sentJson['style_preset'], 'studio_clean');
      expect(sentJson['image_base64'], isNull);
      expect(sentJson['image_mime_type'], isNull);

      // Verify layers sorted by z_index ascending (0 -> 1 -> 2)
      final List<CanvasLayer> layers = result.project!.layers;
      expect(layers.length, 3);
      expect(layers[0].id, 'layer-bg');
      expect(layers[0].type, LayerType.image);
      expect(layers[0].imageBytes, isNotNull);
      expect(layers[1].id, 'layer-pill');
      expect(layers[1].type, LayerType.shape);
      expect(layers[1].shapeKind, ShapeKind.pillBadge);
      expect(layers[2].id, 'layer-headline');
      expect(layers[2].type, LayerType.text);
      expect(layers[2].text, 'Warm Coffee Drop');
      expect(layers[2].textAlign, LayerTextAlign.center);
    });

    test('sends raster_decompose with image_base64 + image_mime_type and parses PNG layers',
        () async {
      final Uint8List sourcePng = base64Decode(_validPngBase64);
      final _RecordingTransport transport = _RecordingTransport(
        (String method, Uri uri, Map<String, String> headers,
            String? body) async {
          return AuthHttpResponse(
            statusCode: 200,
            body: jsonEncode(<String, Object?>{
              'mode': 'raster_decompose',
              'aspect_ratio': '4:5',
              'canvas_width': 1080,
              'canvas_height': 1350,
              'svg_markup': null,
              'preview_png_base64': null,
              'layers': <Map<String, Object?>>[
                <String, Object?>{
                  'id': 'bg-0',
                  'name': 'Background',
                  'type': 'image',
                  'x': 0.0,
                  'y': 0.0,
                  'width': 1080.0,
                  'height': 1350.0,
                  'z_index': 0,
                  'image_png_base64': _validPngBase64,
                },
                <String, Object?>{
                  'id': 'fg-1',
                  'name': 'Subject',
                  'type': 'image',
                  'x': 140.0,
                  'y': 220.0,
                  'width': 800.0,
                  'height': 900.0,
                  'z_index': 1,
                  'image_png_base64': _validPngBase64,
                },
                <String, Object?>{
                  'id': 'fg-2',
                  'name': 'Foreground Badge',
                  'type': 'image',
                  'x': 80.0,
                  'y': 80.0,
                  'width': 320.0,
                  'height': 120.0,
                  'z_index': 2,
                  'image_png_base64': _validPngBase64,
                },
              ],
              'quota': <String, Object?>{
                'daily_used': 1,
                'daily_limit': 15,
                'daily_remaining': 14,
                'reset_at': '2026-12-25T00:00:00Z',
                'monthly_used': 1,
                'monthly_limit': 100,
              },
            }),
          );
        },
      );

      final GenerateService service = GenerateService(
        apiBaseUrl: 'https://api.peelstudio.example',
        transport: transport,
      );

      final GenerateResult result = await service.generate(
        accessToken: 'google-tok-2',
        mode: GenerateMode.rasterDecompose,
        prompt: 'Peel subject and badge',
        aspectPreset: AspectPreset.portrait4x5,
        imageBytes: sourcePng,
        imageMimeType: 'image/png',
      );

      expect(result.isSuccess, isTrue);
      expect(result.mode, GenerateMode.rasterDecompose);
      expect(result.project!.preset, AspectPreset.portrait4x5);
      expect(result.project!.layers.length, 3);
      for (final CanvasLayer layer in result.project!.layers) {
        expect(layer.type, LayerType.image);
        expect(layer.imageBytes, isNotNull);
      }

      final Map<String, dynamic> sentJson =
          jsonDecode(transport.lastBody!) as Map<String, dynamic>;
      expect(sentJson['mode'], 'raster_decompose');
      expect(sentJson['image_mime_type'], 'image/png');
      expect(sentJson['image_base64'], _validPngBase64);
    });

    test('fails closed on 401, 403, 429, 502, 503 with safe creator-first copy',
        () async {
      final List<(int, String)> cases = <(int, String)>[
        (401, '{"detail":"Unauthorized"}'),
        (403, '{"detail":"Reviewer forbidden"}'),
        (
          429,
          '{"detail":"Daily limit reached","reset_at":"2026-12-25T00:00:00Z"}',
        ),
        (502, '{"detail":"Upstream bad gateway"}'),
        (503, '{"detail":"Monthly budget reached"}'),
      ];

      for (final (int code, String responseBody) in cases) {
        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: _RecordingTransport(
            (String method, Uri uri, Map<String, String> headers,
                    String? requestBody) async =>
                AuthHttpResponse(statusCode: code, body: responseBody),
          ),
        );

        final GenerateResult result = await service.generate(
          accessToken: 'google-tok',
          mode: GenerateMode.svgLayering,
          prompt: 'Bold promo card',
          aspectPreset: AspectPreset.square1x1,
        );

        expect(result.isSuccess, isFalse);
        expect(result.project, isNull);
        expect(result.statusCode, code);
        expect(result.message, isNot(contains('PEEL_API_BASE_URL')));
        expect(result.message, isNot(contains('/api/v1/')));
        expect(result.message, isNot(contains('peel-ai-backend')));

        if (code == 429) {
          expect(result.resetAt, '2026-12-25T00:00:00Z');
          expect(result.message, contains('2026-12-25T00:00:00Z'));
        }
      }
    });

    test('fails closed on timeout with zero retries or silent simulation',
        () async {
      final _RecordingTransport transport = _RecordingTransport(
        (String method, Uri uri, Map<String, String> headers,
            String? body) async {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          return const AuthHttpResponse(statusCode: 200, body: '{}');
        },
      );

      final GenerateService service = GenerateService(
        apiBaseUrl: 'https://api.peelstudio.example',
        transport: transport,
        timeout: const Duration(milliseconds: 20),
      );

      final GenerateResult result = await service.generate(
        accessToken: 'google-tok',
        mode: GenerateMode.svgLayering,
        prompt: 'Slow generation',
        aspectPreset: AspectPreset.square1x1,
      );

      expect(result.isSuccess, isFalse);
      expect(result.isTimeout, isTrue);
      expect(result.project, isNull);
      expect(transport.callCount, 1);
    });
  });

  group('SvgExporter — LayerType.image support & XSS safety', () {
    const SvgExporter exporter = SvgExporter();

    test('exports valid LayerType.image as safe data URI alongside live <text>',
        () {
      final StudioProject project = StudioProject(
        id: 'img-svg-1',
        title: 'Layered Image + Text',
        preset: AspectPreset.square1x1,
        backgroundColor: const Color(0xFFFFFFFF),
        updatedAt: DateTime.utc(2026, 12, 24),
        layers: <CanvasLayer>[
          CanvasLayer(
            id: 'bg-img',
            name: 'Background Art',
            type: LayerType.image,
            x: 0,
            y: 0,
            width: 1080,
            height: 1080,
            imagePngBase64: _validPngBase64,
            imageBytes: base64Decode(_validPngBase64),
          ),
          const CanvasLayer(
            id: 'live-headline',
            name: 'Headline',
            type: LayerType.text,
            x: 100,
            y: 120,
            width: 880,
            height: 140,
            text: 'Fresh Roast',
            fontSize: 80,
          ),
        ],
      );

      final String svg = exporter.exportProject(project);

      expect(
        svg,
        contains(
          '<image x="0" y="0" width="1080" height="1080" '
          'href="data:image/png;base64,$_validPngBase64" '
          'preserveAspectRatio="none" />',
        ),
      );
      expect(svg, contains('<text '));
      expect(svg, contains('Fresh Roast'));
    });

    test('rejects unsafe/malicious imagePngBase64 to prevent XSS injection',
        () {
      final StudioProject project = StudioProject(
        id: 'img-xss',
        title: 'XSS Guard',
        preset: AspectPreset.square1x1,
        backgroundColor: const Color(0xFFFFFFFF),
        updatedAt: DateTime.utc(2026, 12, 24),
        layers: const <CanvasLayer>[
          CanvasLayer(
            id: 'bad-img',
            name: 'Untrusted',
            type: LayerType.image,
            x: 0,
            y: 0,
            width: 100,
            height: 100,
            imagePngBase64: '" onload="alert(1)',
          ),
        ],
      );

      final String svg = exporter.exportProject(project);

      expect(svg, isNot(contains('<image')));
      expect(svg, isNot(contains('onload=')));
      expect(svg, isNot(contains('alert(1)')));
    });
  });
}
