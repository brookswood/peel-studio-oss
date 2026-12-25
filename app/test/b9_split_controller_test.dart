import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/models/layer_effects.dart';
import 'package:peel_studio/models/layer_model.dart';
import 'package:peel_studio/models/project_model.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/services/raster_layer_splitter.dart';
import 'package:peel_studio/state/studio_controller.dart';

/// Pure-Dart uncompressed RGBA PNG encoder (RFC 1950/1951 store block).
/// Produces standard PNGs in pure Dart so tests run on Web + iOS + VM.
Uint8List _encodeRgbaPng(int width, int height, Uint8List rgba) {
  assert(rgba.length == width * height * 4);
  final int rowBytes = 1 + width * 4;
  final Uint8List raw = Uint8List(height * rowBytes);
  for (int y = 0; y < height; y++) {
    final int dstRow = y * rowBytes;
    raw[dstRow] = 0; // Filter type 0 (None)
    final int srcRow = y * width * 4;
    raw.setRange(dstRow + 1, dstRow + rowBytes, rgba, srcRow);
  }

  // Zlib stream with uncompressed DEFLATE store blocks (max 65535 bytes/block)
  final BytesBuilder zlib = BytesBuilder();
  zlib.add(<int>[0x78, 0x01]);
  int offset = 0;
  while (offset < raw.length) {
    final int chunkLen = (raw.length - offset) > 65535
        ? 65535
        : (raw.length - offset);
    final bool isFinal = offset + chunkLen >= raw.length;
    zlib.addByte(isFinal ? 0x01 : 0x00);
    zlib.addByte(chunkLen & 0xFF);
    zlib.addByte((chunkLen >> 8) & 0xFF);
    final int nlen = (~chunkLen) & 0xFFFF;
    zlib.addByte(nlen & 0xFF);
    zlib.addByte((nlen >> 8) & 0xFF);
    zlib.add(Uint8List.sublistView(raw, offset, offset + chunkLen));
    offset += chunkLen;
  }

  // Adler-32 checksum (big-endian)
  int s1 = 1;
  int s2 = 0;
  for (int i = 0; i < raw.length; i++) {
    s1 = (s1 + raw[i]) % 65521;
    s2 = (s2 + s1) % 65521;
  }
  final int adler = (s2 << 16) | s1;
  zlib.add(<int>[
    (adler >> 24) & 0xFF,
    (adler >> 16) & 0xFF,
    (adler >> 8) & 0xFF,
    adler & 0xFF,
  ]);
  final Uint8List idatPayload = zlib.takeBytes();

  // IHDR payload (13 bytes)
  final ByteData ihdr = ByteData(13)
    ..setUint32(0, width)
    ..setUint32(4, height)
    ..setUint8(8, 8) // bit depth 8
    ..setUint8(9, 6) // color type 6 (RGBA)
    ..setUint8(10, 0)
    ..setUint8(11, 0)
    ..setUint8(12, 0);

  final BytesBuilder png = BytesBuilder();
  png.add(<int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
  _writePngChunk(png, 'IHDR', ihdr.buffer.asUint8List());
  _writePngChunk(png, 'IDAT', idatPayload);
  _writePngChunk(png, 'IEND', Uint8List(0));
  return png.takeBytes();
}

void _writePngChunk(BytesBuilder out, String type, Uint8List data) {
  final ByteData lenBytes = ByteData(4)..setUint32(0, data.length);
  out.add(lenBytes.buffer.asUint8List());
  final Uint8List typeBytes = Uint8List.fromList(type.codeUnits);
  out.add(typeBytes);
  out.add(data);

  int crc = 0xFFFFFFFF;
  for (final int b in typeBytes) {
    crc = _crc32Step(crc, b);
  }
  for (final int b in data) {
    crc = _crc32Step(crc, b);
  }
  crc ^= 0xFFFFFFFF;
  final ByteData crcBytes = ByteData(4)..setUint32(0, crc);
  out.add(crcBytes.buffer.asUint8List());
}

int _crc32Step(int crc, int byte) {
  int c = crc ^ byte;
  for (int i = 0; i < 8; i++) {
    c = (c & 1) != 0 ? (0xEDB88320 ^ (c >>> 1)) : (c >>> 1);
  }
  return c;
}

/// Builds a 64x64 transparent PNG with two clearly disconnected opaque blocks:
/// - Left block:  x in [4..20),  y in [12..52)  (16x40 = 640 px)
/// - Right block: x in [44..60), y in [12..52)  (16x40 = 640 px)
Uint8List _buildTwoDisconnectedObjectsPng() {
  const int w = 64;
  const int h = 64;
  final Uint8List rgba = Uint8List(w * h * 4);
  void fillRect(int x0, int y0, int x1, int y1, int r, int g, int b) {
    for (int y = y0; y < y1; y++) {
      for (int x = x0; x < x1; x++) {
        final int idx = (y * w + x) * 4;
        rgba[idx] = r;
        rgba[idx + 1] = g;
        rgba[idx + 2] = b;
        rgba[idx + 3] = 255;
      }
    }
  }

  fillRect(4, 12, 20, 52, 245, 184, 0);
  fillRect(44, 12, 60, 52, 79, 70, 229);
  return _encodeRgbaPng(w, h, rgba);
}

/// Builds a 64x64 fully opaque solid PNG (should NOT auto-split).
Uint8List _buildSolidOpaquePng() {
  const int w = 64;
  const int h = 64;
  final Uint8List rgba = Uint8List(w * h * 4);
  for (int i = 0; i < w * h; i++) {
    final int idx = i * 4;
    rgba[idx] = 30;
    rgba[idx + 1] = 41;
    rgba[idx + 2] = 59;
    rgba[idx + 3] = 255;
  }
  return _encodeRgbaPng(w, h, rgba);
}

class _CountingTransport implements AuthHttpTransport {
  _CountingTransport(this.handler);

  final Future<AuthHttpResponse> Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) handler;

  int requestCount = 0;

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) {
    requestCount += 1;
    return handler(method, uri, headers, body);
  }
}

AuthSession _googleSession() {
  return const AuthSession(
    userId: 'google:creator-b9',
    tenantId: 'tenant:google:creator-b9',
    role: 'beta_creator',
    isAdmin: false,
    authProvider: 'google',
    displayName: 'Creator B9',
    email: 'creator-b9@example.com',
    accessToken: 'google-token-b9',
    expiresAt: '2026-12-25T00:00:00Z',
  );
}

void main() {
  late Uint8List twoObjectsPng;
  late String twoObjectsB64;
  late Uint8List solidPng;
  late String solidB64;

  setUpAll(() {
    twoObjectsPng = _buildTwoDisconnectedObjectsPng();
    twoObjectsB64 = base64Encode(twoObjectsPng);
    solidPng = _buildSolidOpaquePng();
    solidB64 = base64Encode(solidPng);
  });

  group('Auto-separation on AI result import', () {
    test(
      'openCompletedJobInEditor auto-splits disconnected foreground PNG while never displacing index-0 backdrop',
      () async {
        final _CountingTransport transport = _CountingTransport((
          String method,
          Uri uri,
          Map<String, String> headers,
          String? body,
        ) async {
          if (method == 'GET' && uri.path == '/api/v1/generate/jobs/job-peel-1') {
            return AuthHttpResponse(
              statusCode: 200,
              body: jsonEncode(<String, Object?>{
                'job_id': 'job-peel-1',
                'idempotency_key': 'peel-key-0001',
                'status': 'succeeded',
                'mode': 'raster_decompose',
                'aspect_ratio': '1:1',
                'prompt_preview': 'Peel product icons',
                'has_upload': true,
                'created_at': '2026-12-24T10:00:00Z',
                'updated_at': '2026-12-24T10:00:05Z',
                'result': <String, Object?>{
                  'mode': 'raster_decompose',
                  'aspect_ratio': '1:1',
                  'canvas_width': 1080,
                  'canvas_height': 1080,
                  'layers': <Map<String, Object?>>[
                    // Index 0 backdrop — even with disconnected pixels, MUST NOT be displaced!
                    <String, Object?>{
                      'id': 'bg-0',
                      'name': 'Canvas Scene',
                      'type': 'image',
                      'x': 0,
                      'y': 0,
                      'width': 1080,
                      'height': 1080,
                      'z_index': 0,
                      'image_png_base64': twoObjectsB64,
                    },
                    // Foreground disconnected PNG — MUST auto-split!
                    <String, Object?>{
                      'id': 'fg-icons',
                      'name': 'Sticker Pack',
                      'type': 'image',
                      'x': 100,
                      'y': 200,
                      'width': 640,
                      'height': 640,
                      'z_index': 1,
                      'image_png_base64': twoObjectsB64,
                    },
                    // Solid foreground PNG — MUST remain intact!
                    <String, Object?>{
                      'id': 'fg-solid',
                      'name': 'Solid Card',
                      'type': 'image',
                      'x': 760,
                      'y': 100,
                      'width': 200,
                      'height': 200,
                      'z_index': 2,
                      'image_png_base64': solidB64,
                    },
                  ],
                },
              }),
            );
          }
          return AuthHttpResponse(
            statusCode: 200,
            body: jsonEncode(<String, Object?>{
              'daily_limit': 15,
              'daily_used': 1,
              'daily_remaining': 14,
              'monthly_global_cap': 100,
              'monthly_global_used': 5,
              'monthly_remaining': 95,
              'generation_enabled': true,
              'unit_price_configured': true,
            }),
          );
        });

        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );
        final StudioController controller = StudioController(
          initialProjects: const <StudioProject>[],
        );
        addTearDown(controller.dispose);
        controller.setAuthenticatedSession(_googleSession());

        final StudioProject? opened = await controller.openCompletedJobInEditor(
          service,
          'job-peel-1',
        );
        expect(opened, isNotNull);

        // Index 0 backdrop (1) + split fg-icons (2 parts) + fg-solid (1) = 4 layers
        expect(opened!.layers.length, 4);

        // Index 0 backdrop was NEVER displaced
        expect(opened.layers[0].id, 'bg-0');
        expect(opened.layers[0].x, 0.0);
        expect(opened.layers[0].y, 0.0);
        expect(opened.layers[0].width, 1080.0);
        expect(opened.layers[0].height, 1080.0);

        // Foreground disconnected PNG expanded into deterministic stable IDs
        expect(opened.layers[1].id, 'fg-icons-part-1');
        expect(opened.layers[2].id, 'fg-icons-part-2');

        // Exact mapped canvas geometry (64x64 source mapped onto 640x640 at 100,200 => 10x scale)
        final List<CanvasLayer> splitParts = <CanvasLayer>[
          opened.layers[1],
          opened.layers[2],
        ]..sort((CanvasLayer a, CanvasLayer b) => a.x.compareTo(b.x));
        // Left block [4..20, 12..52] => x=100+40=140, y=200+120=320, w=160, h=400
        expect(splitParts[0].x, closeTo(140.0, 10.0));
        expect(splitParts[0].y, closeTo(320.0, 10.0));
        expect(splitParts[0].width, closeTo(160.0, 10.0));
        expect(splitParts[0].height, closeTo(400.0, 10.0));
        // Right block [44..60, 12..52] => x=100+440=540, y=200+120=320, w=160, h=400
        expect(splitParts[1].x, closeTo(540.0, 10.0));
        expect(splitParts[1].y, closeTo(320.0, 10.0));
        expect(splitParts[1].width, closeTo(160.0, 10.0));
        expect(splitParts[1].height, closeTo(400.0, 10.0));

        // Solid layer preserved untouched at z-index 3
        expect(opened.layers[3].id, 'fg-solid');
        expect(opened.layers[3].x, 760.0);
        expect(opened.layers[3].width, 200.0);
      },
    );

    test(
      'addGeneratedProject preserves named backdrop layer and all SVG shape/text labels intact',
      () {
        final StudioController controller = StudioController(
          initialProjects: const <StudioProject>[],
        );
        addTearDown(controller.dispose);

        const LayerEffects fx = LayerEffects(
          preset: LayerFilterPreset.warm,
          presetStrength: 0.75,
        );
        final StudioProject imported = StudioProject(
          id: 'proj-svg-and-png',
          title: 'Mixed SVG + PNG Import',
          preset: AspectPreset.square1x1,
          backgroundColor: const Color(0xFFFFFFFF),
          updatedAt: DateTime.utc(2026, 12, 24),
          layers: <CanvasLayer>[
            const CanvasLayer(
              id: 'svg-bg-card',
              name: 'Hero Backdrop Card',
              type: LayerType.shape,
              x: 0,
              y: 0,
              width: 1080,
              height: 1080,
            ),
            CanvasLayer(
              id: 'named-backdrop',
              name: 'Studio Background',
              type: LayerType.image,
              x: 0,
              y: 0,
              width: 1080,
              height: 1080,
              imagePngBase64: twoObjectsB64,
              imageBytes: twoObjectsPng,
            ),
            CanvasLayer(
              id: 'fg-badges',
              name: 'Floating Badges',
              type: LayerType.image,
              x: 200,
              y: 100,
              width: 320,
              height: 320,
              opacity: 0.85,
              effects: fx,
              imagePngBase64: twoObjectsB64,
              imageBytes: twoObjectsPng,
            ),
            const CanvasLayer(
              id: 'svg-headline',
              name: 'Primary Headline',
              type: LayerType.text,
              x: 80,
              y: 80,
              width: 600,
              height: 120,
              text: 'Launch Ready',
            ),
          ],
        );

        final StudioProject stored = controller.addGeneratedProject(imported);
        // 1 shape + 1 named backdrop (not split) + 2 split parts + 1 text = 5
        expect(stored.layers.length, 5);
        expect(stored.layers[0].id, 'svg-bg-card');
        expect(stored.layers[0].name, 'Hero Backdrop Card');
        expect(stored.layers[1].id, 'named-backdrop');
        expect(stored.layers[2].id, 'fg-badges-part-1');
        expect(stored.layers[3].id, 'fg-badges-part-2');
        expect(stored.layers[2].opacity, closeTo(0.85, 1e-6));
        expect(stored.layers[2].effects, fx);
        expect(stored.layers[3].opacity, closeTo(0.85, 1e-6));
        expect(stored.layers[3].effects, fx);
        expect(stored.layers[4].id, 'svg-headline');
        expect(stored.layers[4].name, 'Primary Headline');
        expect(stored.layers[4].text, 'Launch Ready');
      },
    );

    test(
      'addGeneratedProject skips locked and cropped non-backdrop foreground PNG layers',
      () {
        final StudioController controller = StudioController(
          initialProjects: const <StudioProject>[],
        );
        addTearDown(controller.dispose);

        final StudioProject imported = StudioProject(
          id: 'proj-locked-cropped-import',
          title: 'Locked & Cropped Import',
          preset: AspectPreset.square1x1,
          backgroundColor: const Color(0xFFFFFFFF),
          updatedAt: DateTime.utc(2026, 12, 24),
          layers: <CanvasLayer>[
            const CanvasLayer(
              id: 'bg-shape',
              name: 'Backdrop',
              type: LayerType.shape,
              x: 0,
              y: 0,
              width: 1080,
              height: 1080,
            ),
            CanvasLayer(
              id: 'fg-locked',
              name: 'Locked Sticker Sheet',
              type: LayerType.image,
              x: 100,
              y: 100,
              width: 320,
              height: 320,
              locked: true,
              imagePngBase64: twoObjectsB64,
              imageBytes: twoObjectsPng,
            ),
            CanvasLayer(
              id: 'fg-cropped',
              name: 'Cropped Sticker Sheet',
              type: LayerType.image,
              x: 500,
              y: 100,
              width: 320,
              height: 320,
              cropLeft: 0.1,
              imagePngBase64: twoObjectsB64,
              imageBytes: twoObjectsPng,
            ),
          ],
        );

        final StudioProject stored = controller.addGeneratedProject(imported);
        expect(stored.layers.length, 3);
        expect(stored.layers[0].id, 'bg-shape');
        expect(stored.layers[1].id, 'fg-locked');
        expect(stored.layers[1].locked, isTrue);
        expect(stored.layers[2].id, 'fg-cropped');
        expect(stored.layers[2].hasCrop, isTrue);
      },
    );
  });

  group('User-initiated local image split & cutout actions', () {
    StudioController createControllerWithImageLayer({
      required Uint8List pngBytes,
      bool locked = false,
      double rotation = 0.0,
      double cropLeft = 0.0,
      double cropRight = 0.0,
      LayerEffects effects = LayerEffects.none,
    }) {
      final StudioProject project = StudioProject(
        id: 'proj-split-test',
        title: 'Split Test',
        preset: AspectPreset.square1x1,
        backgroundColor: const Color(0xFFFFFFFF),
        updatedAt: DateTime.utc(2026, 12, 24),
        layers: <CanvasLayer>[
          const CanvasLayer(
            id: 'base-shape',
            name: 'Base',
            type: LayerType.shape,
            x: 0,
            y: 0,
            width: 1080,
            height: 1080,
          ),
          CanvasLayer(
            id: 'target-img',
            name: 'Composite Objects',
            type: LayerType.image,
            x: 100,
            y: 200,
            width: 320,
            height: 320,
            rotation: rotation,
            opacity: 0.9,
            locked: locked,
            cropLeft: cropLeft,
            cropRight: cropRight,
            effects: effects,
            imagePngBase64: base64Encode(pngBytes),
            imageBytes: pngBytes,
          ),
          const CanvasLayer(
            id: 'top-text',
            name: 'Top Label',
            type: LayerType.text,
            x: 100,
            y: 800,
            width: 400,
            height: 80,
            text: 'Caption',
          ),
        ],
      );
      final StudioController controller = StudioController(
        initialProjects: <StudioProject>[project],
      );
      controller.openProject(project.id);
      controller.selectLayer('target-img');
      return controller;
    }

    test(
      'splitSelectedImageLayerAuto splits with exact geometry, preserves z-order/effects, single undo/redo, 0 credits',
      () async {
        const LayerEffects fx = LayerEffects(
          preset: LayerFilterPreset.vivid,
          presetStrength: 0.6,
        );
        final StudioController controller = createControllerWithImageLayer(
          pngBytes: twoObjectsPng,
          effects: fx,
        );
        addTearDown(controller.dispose);

        expect(controller.canSplitSelectedLayer, isTrue);
        expect(controller.dailyAiCallsUsed, 0);

        final RasterSplitResult result =
            await controller.splitSelectedImageLayerAuto();
        expect(result.didSplit, isTrue);
        expect(result.parts.length, 2);
        expect(controller.dailyAiCallsUsed, 0);

        // Layer replaced at exact z-index 1 (between base-shape and top-text)
        final List<CanvasLayer> layers = controller.activeProject!.layers;
        expect(layers.length, 4);
        expect(layers[0].id, 'base-shape');
        expect(layers[1].id, 'target-img-part-1');
        expect(layers[2].id, 'target-img-part-2');
        expect(layers[3].id, 'top-text');

        // Preserves opacity, rotation, effects, and resets crop
        for (final CanvasLayer part in <CanvasLayer>[layers[1], layers[2]]) {
          expect(part.opacity, closeTo(0.9, 1e-6));
          expect(part.rotation, closeTo(0.0, 1e-6));
          expect(part.effects, fx);
          expect(part.hasCrop, isFalse);
          expect(controller.isLayerSelected(part.id), isTrue);
        }

        // Exact canvas geometry (64x64 -> 320x320 => 5x scale)
        final List<CanvasLayer> sorted = <CanvasLayer>[layers[1], layers[2]]
          ..sort((CanvasLayer a, CanvasLayer b) => a.x.compareTo(b.x));
        expect(sorted[0].x, closeTo(120.0, 5.0));
        expect(sorted[0].y, closeTo(260.0, 5.0));
        expect(sorted[0].width, closeTo(80.0, 5.0));
        expect(sorted[0].height, closeTo(200.0, 5.0));
        expect(sorted[1].x, closeTo(320.0, 5.0));
        expect(sorted[1].width, closeTo(80.0, 5.0));

        // Single undo restores original unsplit layer
        expect(controller.canUndo, isTrue);
        controller.undo();
        expect(controller.activeProject!.layers.length, 3);
        expect(controller.activeProject!.layers[1].id, 'target-img');
        expect(controller.canUndo, isFalse);

        // Redo restores split layers
        expect(controller.canRedo, isTrue);
        controller.redo();
        expect(controller.activeProject!.layers.length, 4);
        expect(controller.activeProject!.layers[1].id, 'target-img-part-1');
        expect(controller.activeProject!.layers[2].id, 'target-img-part-2');
      },
    );

    test(
      'splitSelectedImageLayerAuto on solid image is graceful no-op with 0 undo entries',
      () async {
        final StudioController controller = createControllerWithImageLayer(
          pngBytes: solidPng,
        );
        addTearDown(controller.dispose);

        final RasterSplitResult result =
            await controller.splitSelectedImageLayerAuto();
        expect(result.didSplit, isFalse);
        expect(result.outcome, SplitOutcome.singleSolidSubject);
        expect(controller.activeProject!.layers.length, 3);
        expect(controller.activeProject!.layers[1].id, 'target-img');
        expect(controller.canUndo, isFalse);
      },
    );

    test(
      'cutoutSelectedImageLayerRect lifts selection above remainder, selects lifted layer, single undo/redo',
      () async {
        final StudioController controller = createControllerWithImageLayer(
          pngBytes: twoObjectsPng,
        );
        addTearDown(controller.dispose);

        // Select left half covering left block [4..20, 12..52]
        final ManualCutoutResult result =
            await controller.cutoutSelectedImageLayerRect(
          const Rect.fromLTWH(0.0, 0.0, 0.5, 1.0),
        );
        expect(result.didCutout, isTrue);
        expect(result.liftedPart, isNotNull);
        expect(result.remainderPart, isNotNull);
        expect(controller.dailyAiCallsUsed, 0);

        // Exact z-order: [base-shape, remainder, lifted, top-text]
        final List<CanvasLayer> layers = controller.activeProject!.layers;
        expect(layers.length, 4);
        expect(layers[0].id, 'base-shape');
        expect(layers[1].id, 'target-img-remainder');
        expect(layers[2].id, 'target-img-cutout');
        expect(layers[3].id, 'top-text');

        // Lifted cutout is selected so user can drag immediately
        expect(controller.selectedLayerId, 'target-img-cutout');
        expect(controller.selectedLayerIds, <String>{'target-img-cutout'});

        // Single undo restores original layer
        controller.undo();
        expect(controller.activeProject!.layers.length, 3);
        expect(controller.activeProject!.layers[1].id, 'target-img');
        expect(controller.canUndo, isFalse);

        // Redo restores cutout
        controller.redo();
        expect(controller.activeProject!.layers.length, 4);
        expect(controller.activeProject!.layers[2].id, 'target-img-cutout');
      },
    );

    test(
      'cutoutSelectedImageLayerLasso lifts polygon above remainder with single undo/redo',
      () async {
        final StudioController controller = createControllerWithImageLayer(
          pngBytes: twoObjectsPng,
        );
        addTearDown(controller.dispose);

        // Polygon around the right block [44..60, 12..52] in normalized coords
        final ManualCutoutResult result =
            await controller.cutoutSelectedImageLayerLasso(
          const <Offset>[
            Offset(0.60, 0.10),
            Offset(0.98, 0.10),
            Offset(0.98, 0.90),
            Offset(0.60, 0.90),
          ],
        );
        expect(result.didCutout, isTrue);
        expect(result.liftedPart, isNotNull);
        expect(result.remainderPart, isNotNull);

        final List<CanvasLayer> layers = controller.activeProject!.layers;
        expect(layers.length, 4);
        expect(layers[1].id, 'target-img-remainder');
        expect(layers[2].id, 'target-img-cutout');
        expect(controller.selectedLayerId, 'target-img-cutout');

        // Single undo/redo
        controller.undo();
        expect(controller.activeProject!.layers.length, 3);
        expect(controller.activeProject!.layers[1].id, 'target-img');
        controller.redo();
        expect(controller.activeProject!.layers.length, 4);
        expect(controller.activeProject!.layers[2].id, 'target-img-cutout');
      },
    );

    test('lock guard and multi-selection guard block split and cutout',
        () async {
      final StudioController controller = createControllerWithImageLayer(
        pngBytes: twoObjectsPng,
        locked: true,
      );
      addTearDown(controller.dispose);

      expect(controller.canSplitSelectedLayer, isFalse);
      final RasterSplitResult lockedAuto =
          await controller.splitSelectedImageLayerAuto();
      expect(lockedAuto.didSplit, isFalse);
      final ManualCutoutResult lockedRect =
          await controller.cutoutSelectedImageLayerRect(
        const Rect.fromLTWH(0.0, 0.0, 0.5, 1.0),
      );
      expect(lockedRect.didCutout, isFalse);
      expect(controller.activeProject!.layers.length, 3);
      expect(controller.canUndo, isFalse);

      // Unlock, then multi-select
      controller.toggleLayerLock('target-img');
      expect(controller.canSplitSelectedLayer, isTrue);
      controller.selectLayer('top-text', additive: true);
      expect(controller.hasMultiSelection, isTrue);
      expect(controller.canSplitSelectedLayer, isFalse);
      final RasterSplitResult multiAuto =
          await controller.splitSelectedImageLayerAuto();
      expect(multiAuto.didSplit, isFalse);
    });

    test(
      'active AI layer_edit job guard blocks local split/cutout until job completes',
      () async {
        final Completer<AuthHttpResponse> submitCompleter =
            Completer<AuthHttpResponse>();
        final _CountingTransport transport = _CountingTransport((
          String method,
          Uri uri,
          Map<String, String> headers,
          String? body,
        ) {
          if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
            return submitCompleter.future;
          }
          return Future<AuthHttpResponse>.value(
            AuthHttpResponse(
              statusCode: 200,
              body: jsonEncode(<String, Object?>{
                'job_id': 'job-edit-1',
                'idempotency_key': 'peel-edit-key-1',
                'status': 'running',
                'mode': 'layer_edit',
                'aspect_ratio': '1:1',
                'prompt_preview': 'Make it gold',
                'has_upload': true,
                'created_at': '2026-12-24T10:00:00Z',
                'updated_at': '2026-12-24T10:00:01Z',
                'target_project_id': 'proj-split-test',
                'target_layer_id': 'target-img',
                'target_layer_name': 'Composite Objects',
              }),
            ),
          );
        });

        final GenerateService service = GenerateService(
          apiBaseUrl: 'https://api.peelstudio.example',
          transport: transport,
        );
        final StudioController controller = createControllerWithImageLayer(
          pngBytes: twoObjectsPng,
        );
        addTearDown(controller.dispose);
        controller.setAuthenticatedSession(_googleSession());

        // Start in-flight layer_edit submission
        final Future<GenerateJobResult> pendingSubmit =
            controller.submitLayerEditJob(
          service,
          projectId: 'proj-split-test',
          layerId: 'target-img',
          prompt: 'Make it gold',
        );

        // While POST is in flight, split is blocked
        expect(
          controller.isLayerEditInFlightForLayer(
            'proj-split-test',
            'target-img',
          ),
          isTrue,
        );
        expect(controller.canSplitSelectedLayer, isFalse);
        final RasterSplitResult blockedDuringPost =
            await controller.splitSelectedImageLayerAuto();
        expect(blockedDuringPost.didSplit, isFalse);

        // Complete POST with status=running background job
        submitCompleter.complete(
          AuthHttpResponse(
            statusCode: 202,
            body: jsonEncode(<String, Object?>{
              'job_id': 'job-edit-1',
              'idempotency_key': 'peel-edit-key-1',
              'status': 'running',
              'mode': 'layer_edit',
              'aspect_ratio': '1:1',
              'prompt_preview': 'Make it gold',
              'has_upload': true,
              'created_at': '2026-12-24T10:00:00Z',
              'updated_at': '2026-12-24T10:00:01Z',
              'target_project_id': 'proj-split-test',
              'target_layer_id': 'target-img',
              'target_layer_name': 'Composite Objects',
            }),
          ),
        );
        final GenerateJobResult submitted = await pendingSubmit;
        expect(submitted.isSuccess, isTrue);

        // While background layer_edit job is active (running), split remains blocked
        expect(
          controller.isLayerEditInFlightForLayer(
            'proj-split-test',
            'target-img',
          ),
          isTrue,
        );
        expect(controller.canSplitSelectedLayer, isFalse);
        final ManualCutoutResult blockedDuringJob =
            await controller.cutoutSelectedImageLayerRect(
          const Rect.fromLTWH(0.0, 0.0, 0.5, 1.0),
        );
        expect(blockedDuringJob.didCutout, isFalse);
        expect(controller.activeProject!.layers.length, 3);
      },
    );

    test(
      'non-PNG image layer is rejected with explicit PNG-only messaging and zero mutation',
      () async {
        final Uint8List jpegHeaderBytes = Uint8List.fromList(<int>[
          0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46,
        ]);
        final StudioController controller = createControllerWithImageLayer(
          pngBytes: jpegHeaderBytes,
        );
        addTearDown(controller.dispose);

        expect(controller.canSplitSelectedLayer, isFalse);
        final RasterSplitResult autoResult =
            await controller.splitSelectedImageLayerAuto();
        expect(autoResult.didSplit, isFalse);
        expect(autoResult.message.toLowerCase(), contains('png'));

        final ManualCutoutResult cutoutResult =
            await controller.cutoutSelectedImageLayerRect(
          const Rect.fromLTWH(0.0, 0.0, 0.5, 1.0),
        );
        expect(cutoutResult.didCutout, isFalse);
        expect(cutoutResult.message.toLowerCase(), contains('png'));
        expect(controller.activeProject!.layers.length, 3);
        expect(controller.canUndo, isFalse);
      },
    );

    test(
      '90-degree rotated layer rotates extracted part centers accurately around original center',
      () async {
        // Source layer at (100, 200) size 320x320 => origCenter = (260, 360), rotation = 90 deg CW.
        // Left block in 64x64 is x=[4..20), y=[12..52) => unrotated offset (-100, 0).
        // Rotating (-100, 0) by +90 deg CW => (0, -100) => rotated center (260, 260).
        // Right block in 64x64 is x=[44..60), y=[12..52) => unrotated offset (+100, 0).
        // Rotating (+100, 0) by +90 deg CW => (0, +100) => rotated center (260, 460).
        final StudioController controller = createControllerWithImageLayer(
          pngBytes: twoObjectsPng,
          rotation: 90.0,
        );
        addTearDown(controller.dispose);

        final RasterSplitResult result =
            await controller.splitSelectedImageLayerAuto();
        expect(result.didSplit, isTrue);
        expect(result.parts.length, 2);

        final List<CanvasLayer> parts = <CanvasLayer>[
          controller.activeProject!.layers[1],
          controller.activeProject!.layers[2],
        ]..sort(
            (CanvasLayer a, CanvasLayer b) =>
                (a.y + a.height / 2.0).compareTo(b.y + b.height / 2.0),
          );

        final double topCenterX = parts[0].x + parts[0].width / 2.0;
        final double topCenterY = parts[0].y + parts[0].height / 2.0;
        final double bottomCenterX = parts[1].x + parts[1].width / 2.0;
        final double bottomCenterY = parts[1].y + parts[1].height / 2.0;

        expect(topCenterX, closeTo(260.0, 5.0));
        expect(topCenterY, closeTo(260.0, 5.0));
        expect(bottomCenterX, closeTo(260.0, 5.0));
        expect(bottomCenterY, closeTo(460.0, 5.0));
        expect(parts[0].rotation, closeTo(90.0, 1e-6));
        expect(parts[1].rotation, closeTo(90.0, 1e-6));
      },
    );

    test(
      'cropped layer rejects auto split and manual cutouts with explicit reset-crop message and zero mutation',
      () async {
        const String expectedMessage =
            'Reset crop on this layer before splitting so hidden edges are not exposed.';
        final StudioController controller = createControllerWithImageLayer(
          pngBytes: twoObjectsPng,
          cropLeft: 0.15,
        );
        addTearDown(controller.dispose);

        final RasterSplitResult autoResult =
            await controller.splitSelectedImageLayerAuto();
        expect(autoResult.didSplit, isFalse);
        expect(autoResult.outcome, SplitOutcome.invalidImage);
        expect(autoResult.message, expectedMessage);

        final ManualCutoutResult rectResult =
            await controller.cutoutSelectedImageLayerRect(
          const Rect.fromLTWH(0.0, 0.0, 0.5, 1.0),
        );
        expect(rectResult.didCutout, isFalse);
        expect(rectResult.outcome, SplitOutcome.invalidImage);
        expect(rectResult.message, expectedMessage);

        final ManualCutoutResult lassoResult =
            await controller.cutoutSelectedImageLayerLasso(
          const <Offset>[
            Offset(0.0, 0.0),
            Offset(0.5, 0.0),
            Offset(0.5, 1.0),
            Offset(0.0, 1.0),
          ],
        );
        expect(lassoResult.didCutout, isFalse);
        expect(lassoResult.outcome, SplitOutcome.invalidImage);
        expect(lassoResult.message, expectedMessage);

        expect(controller.activeProject!.layers.length, 3);
        expect(controller.activeProject!.layers[1].id, 'target-img');
        expect(controller.canUndo, isFalse);
      },
    );

    test(
      'post-await source replacement or geometry change aborts split with zero stale mutation',
      () async {
        final StudioController controller = createControllerWithImageLayer(
          pngBytes: twoObjectsPng,
        );
        addTearDown(controller.dispose);

        // Launch async split, then immediately replace the layer's PNG before await completes
        final Future<RasterSplitResult> pendingSplit =
            controller.splitSelectedImageLayerAuto();
        final bool replaced = controller.replaceLayerImageBytes(
          'target-img',
          solidPng,
        );
        expect(replaced, isTrue);

        final RasterSplitResult result = await pendingSplit;
        expect(result.didSplit, isFalse);
        expect(result.outcome, SplitOutcome.invalidImage);
        // Layer remains the replaced solidPng layer, not overwritten by stale split parts
        expect(controller.activeProject!.layers.length, 3);
        expect(controller.activeProject!.layers[1].id, 'target-img');
        expect(
          controller.activeProject!.layers[1].imagePngBase64,
          solidB64,
        );
      },
    );

    test(
      'multi-image AI import caps auto-split to at most 3 foreground layers and 12 total extracted parts',
      () {
        final StudioController controller = StudioController(
          initialProjects: const <StudioProject>[],
        );
        addTearDown(controller.dispose);

        final StudioProject imported = StudioProject(
          id: 'proj-multi-cap',
          title: 'Multi-Layer Import Cap',
          preset: AspectPreset.square1x1,
          backgroundColor: const Color(0xFFFFFFFF),
          updatedAt: DateTime.utc(2026, 12, 24),
          layers: <CanvasLayer>[
            CanvasLayer(
              id: 'bg-0',
              name: 'Backdrop',
              type: LayerType.image,
              x: 0,
              y: 0,
              width: 1080,
              height: 1080,
              imagePngBase64: solidB64,
              imageBytes: solidPng,
            ),
            for (int i = 1; i <= 5; i++)
              CanvasLayer(
                id: 'fg-$i',
                name: 'Foreground $i',
                type: LayerType.image,
                x: 50.0 * i,
                y: 50.0 * i,
                width: 200,
                height: 200,
                imagePngBase64: twoObjectsB64,
                imageBytes: twoObjectsPng,
              ),
          ],
        );

        final StudioProject stored = controller.addGeneratedProject(imported);
        // 1 backdrop + 3 split layers (2 parts each = 6) + 2 unsplit layers = 9
        expect(stored.layers.length, 9);
        expect(stored.layers[0].id, 'bg-0');
        expect(stored.layers[1].id, 'fg-1-part-1');
        expect(stored.layers[2].id, 'fg-1-part-2');
        expect(stored.layers[3].id, 'fg-2-part-1');
        expect(stored.layers[4].id, 'fg-2-part-2');
        expect(stored.layers[5].id, 'fg-3-part-1');
        expect(stored.layers[6].id, 'fg-3-part-2');
        expect(stored.layers[7].id, 'fg-4');
        expect(stored.layers[8].id, 'fg-5');
      },
    );
  });

  group('Multiline text splitting', () {
    test(
      'splitSelectedMultilineTextLayer splits non-empty lines vertically, preserves typography/effects, single undo/redo',
      () {
        const LayerEffects textFx = LayerEffects(
          textEffect: LayerTextEffect(
            style: TextEffectStyle.lift,
            intensity: 0.7,
          ),
        );
        final StudioProject project = StudioProject(
          id: 'proj-text-split',
          title: 'Text Split',
          preset: AspectPreset.square1x1,
          backgroundColor: const Color(0xFFFFFFFF),
          updatedAt: DateTime.utc(2026, 12, 24),
          layers: const <CanvasLayer>[
            CanvasLayer(
              id: 'bg-0',
              name: 'Bg',
              type: LayerType.shape,
              x: 0,
              y: 0,
              width: 1080,
              height: 1080,
            ),
            CanvasLayer(
              id: 'headline-multi',
              name: 'Hero Stack',
              type: LayerType.text,
              x: 120,
              y: 200,
              width: 720,
              height: 300,
              text: 'Launch Day\n\nPeel Studio\nBuild 9',
              fontFamily: 'Playfair Display',
              fontSize: 50.0,
              fontWeight: FontWeight.w800,
              isItalic: true,
              isUnderline: true,
              textAlign: LayerTextAlign.center,
              lineHeight: 1.4,
              letterSpacing: 1.5,
              fillColor: Color(0xFF1E293B),
              opacity: 0.88,
              effects: textFx,
            ),
            CanvasLayer(
              id: 'single-line',
              name: 'Subtitle',
              type: LayerType.text,
              x: 120,
              y: 600,
              width: 500,
              height: 80,
              text: 'Only One Line\n   ',
            ),
          ],
        );

        final StudioController controller = StudioController(
          initialProjects: <StudioProject>[project],
        );
        addTearDown(controller.dispose);
        controller.openProject(project.id);

        // Single-line (with trailing blank line) cannot be split
        controller.selectLayer('single-line');
        expect(controller.canSplitSelectedTextLines, isFalse);
        expect(controller.splitSelectedMultilineTextLayer(), isFalse);

        // Multiline text can be split
        controller.selectLayer('headline-multi');
        expect(controller.canSplitSelectedTextLines, isTrue);

        // Locked multiline text cannot be split
        controller.toggleLayerLock('headline-multi');
        expect(controller.canSplitSelectedTextLines, isFalse);
        expect(controller.splitSelectedMultilineTextLayer(), isFalse);

        // Unlock and split
        controller.toggleLayerLock('headline-multi');
        // Clear undo stack effect from lock toggles by checking delta after split
        expect(controller.splitSelectedMultilineTextLayer(), isTrue);

        final List<CanvasLayer> layers = controller.activeProject!.layers;
        // bg-0 + 3 split lines + single-line = 5
        expect(layers.length, 5);
        expect(layers[0].id, 'bg-0');
        expect(layers[1].text, 'Launch Day');
        expect(layers[2].text, 'Peel Studio');
        expect(layers[3].text, 'Build 9');
        expect(layers[4].id, 'single-line');

        // Stacked vertically by fontSize * lineHeight = 50 * 1.4 = 70.0
        expect(layers[1].y, closeTo(200.0, 1e-6));
        expect(layers[2].y, closeTo(270.0, 1e-6));
        expect(layers[3].y, closeTo(340.0, 1e-6));

        // Typography, opacity, and effects preserved on every line
        for (final CanvasLayer line in layers.sublist(1, 4)) {
          expect(line.type, LayerType.text);
          expect(line.fontFamily, 'Playfair Display');
          expect(line.fontSize, 50.0);
          expect(line.fontWeight, FontWeight.w800);
          expect(line.isItalic, isTrue);
          expect(line.isUnderline, isTrue);
          expect(line.textAlign, LayerTextAlign.center);
          expect(line.lineHeight, 1.4);
          expect(line.letterSpacing, 1.5);
          expect(line.fillColor, const Color(0xFF1E293B));
          expect(line.opacity, closeTo(0.88, 1e-6));
          expect(line.effects, textFx);
          expect(controller.isLayerSelected(line.id), isTrue);
        }

        // Single undo restores the original multiline text layer
        controller.undo();
        expect(controller.activeProject!.layers.length, 3);
        expect(controller.activeProject!.layers[1].id, 'headline-multi');
        expect(
          controller.activeProject!.layers[1].text,
          'Launch Day\n\nPeel Studio\nBuild 9',
        );

        // Redo restores the 3 split text lines
        controller.redo();
        expect(controller.activeProject!.layers.length, 5);
        expect(controller.activeProject!.layers[1].text, 'Launch Day');
        expect(controller.activeProject!.layers[2].text, 'Peel Studio');
        expect(controller.activeProject!.layers[3].text, 'Build 9');
      },
    );
  });
}
