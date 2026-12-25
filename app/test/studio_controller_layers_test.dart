import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/models/layer_model.dart';
import 'package:peel_studio/models/project_model.dart';
import 'package:peel_studio/services/auth_http_transport.dart';
import 'package:peel_studio/services/auth_service.dart';
import 'package:peel_studio/services/generate_service.dart';
import 'package:peel_studio/state/studio_controller.dart';

/// Valid 1x1 transparent PNG.
const String _pngBase64A =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==';

/// Valid 1x1 opaque red PNG (distinct bytes).
const String _pngBase64B =
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC';

Uint8List _pngBytesA() => base64Decode(_pngBase64A);
Uint8List _pngBytesB() => base64Decode(_pngBase64B);

StudioProject _buildTestProject({
  String id = 'proj-layers-1',
  List<CanvasLayer>? layers,
}) {
  return StudioProject(
    id: id,
    title: 'Layer Studio Test',
    preset: AspectPreset.square1x1,
    backgroundColor: const Color(0xFFFFFFFF),
    updatedAt: DateTime.utc(2026, 12, 24, 7, 0),
    layers: layers ??
        <CanvasLayer>[
          const CanvasLayer(
            id: 'shape-1',
            name: 'Back Card',
            type: LayerType.shape,
            shapeKind: ShapeKind.roundedCard,
            x: 100,
            y: 120,
            width: 200,
            height: 100,
            cornerRadius: 16,
            fillColor: Color(0xFFF5B800),
            strokeColor: Color(0xFF111827),
            strokeWidth: 2,
          ),
          const CanvasLayer(
            id: 'text-1',
            name: 'Headline',
            type: LayerType.text,
            x: 320,
            y: 260,
            width: 240,
            height: 80,
            text: 'Layered Studio',
            fontSize: 48,
            fontWeight: FontWeight.w700,
            fillColor: Color(0xFF111827),
          ),
          CanvasLayer(
            id: 'img-1',
            name: 'Hero Cutout',
            type: LayerType.image,
            x: 600,
            y: 400,
            width: 300,
            height: 300,
            rotation: 12,
            imagePngBase64: _pngBase64A,
            imageBytes: _pngBytesA(),
          ),
        ],
  );
}

StudioController _controllerWithProject([StudioProject? project]) {
  final StudioProject p = project ?? _buildTestProject();
  final StudioController controller = StudioController(
    initialProjects: <StudioProject>[p],
  );
  controller.openProject(p.id);
  return controller;
}

CanvasLayer _layerById(StudioController c, String id) {
  return c.activeProject!.layers.firstWhere((CanvasLayer l) => l.id == id);
}

class _StubTransport implements AuthHttpTransport {
  _StubTransport(this.handler);

  final Future<AuthHttpResponse> Function(
    String method,
    Uri uri,
    Map<String, String> headers,
    String? body,
  ) handler;

  final List<String> calls = <String>[];

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) {
    calls.add('$method ${uri.path}');
    return handler(method, uri, headers, body);
  }
}

AuthSession _googleSession({
  String userId = 'google:user-a',
  String email = 'user-a@example.com',
  String token = 'token-a',
}) {
  return AuthSession(
    userId: userId,
    tenantId: 'tenant:$userId',
    role: 'beta_creator',
    isAdmin: false,
    authProvider: 'google',
    displayName: 'Studio Creator',
    email: email,
    accessToken: token,
    expiresAt: '2026-12-25T00:00:00Z',
  );
}

void main() {
  group('CanvasLayer model contract', () {
    test('defaults new Build 7 properties and supports clearGroupId', () {
      const CanvasLayer base = CanvasLayer(
        id: 'l-1',
        name: 'Layer',
        type: LayerType.image,
        x: 10,
        y: 20,
        width: 100,
        height: 100,
      );

      expect(base.groupId, isNull);
      expect(base.flipHorizontal, isFalse);
      expect(base.flipVertical, isFalse);
      expect(base.aspectRatioLocked, isFalse);
      expect(base.fontFamily, 'Inter');
      expect(base.isItalic, isFalse);
      expect(base.isUnderline, isFalse);
      expect(base.lineHeight, 1.2);
      expect(base.letterSpacing, 0.0);
      expect(base.cropLeft, 0.0);
      expect(base.cropTop, 0.0);
      expect(base.cropRight, 0.0);
      expect(base.cropBottom, 0.0);
      expect(base.hasCrop, isFalse);

      final CanvasLayer grouped = base.copyWith(
        groupId: 'grp-1',
        cropLeft: 0.1,
      );
      expect(grouped.groupId, 'grp-1');
      expect(grouped.hasCrop, isTrue);

      final CanvasLayer ungrouped = grouped.copyWith(clearGroupId: true);
      expect(ungrouped.groupId, isNull);
    });
  });

  group('Selection, rename, stack ordering, and clipboard', () {
    test('supports multi-select, additive toggle, selectAll, and clearSelection', () {
      final StudioController c = _controllerWithProject();

      c.selectLayer('shape-1');
      expect(c.selectedLayerIds, <String>{'shape-1'});
      expect(c.selectedLayerId, 'shape-1');
      expect(c.hasMultiSelection, isFalse);
      expect(c.isLayerSelected('shape-1'), isTrue);

      c.selectLayer('text-1', additive: true);
      expect(c.selectedLayerIds, <String>{'shape-1', 'text-1'});
      expect(c.selectedLayerId, 'text-1');
      expect(c.hasMultiSelection, isTrue);
      expect(c.selectedLayers.length, 2);

      // Additive toggle removes an already selected layer
      c.selectLayer('text-1', additive: true);
      expect(c.selectedLayerIds, <String>{'shape-1'});
      expect(c.selectedLayerId, 'shape-1');

      c.selectAllLayers();
      expect(c.selectedLayerIds, <String>{'shape-1', 'text-1', 'img-1'});
      expect(c.selectedLayerId, 'img-1');

      c.clearSelection();
      expect(c.selectedLayerIds, isEmpty);
      expect(c.selectedLayerId, isNull);
    });

    test('supports renameLayer and ignores blank or locked layers', () {
      final StudioController c = _controllerWithProject();

      c.renameLayer('shape-1', '  Accent Panel  ');
      expect(_layerById(c, 'shape-1').name, 'Accent Panel');

      c.renameLayer('shape-1', '   ');
      expect(_layerById(c, 'shape-1').name, 'Accent Panel');

      c.toggleLayerLock('shape-1');
      c.renameLayer('shape-1', 'Should Not Rename');
      expect(_layerById(c, 'shape-1').name, 'Accent Panel');
    });

    test('supports reorderLayerByIndex and front/back/forward/backward', () {
      final StudioController c = _controllerWithProject();

      // Initial stack: [shape-1, text-1, img-1]
      c.bringLayerForward('shape-1');
      expect(
        c.activeProject!.layers.map((CanvasLayer l) => l.id).toList(),
        <String>['text-1', 'shape-1', 'img-1'],
      );

      c.bringLayerToFront('text-1');
      expect(
        c.activeProject!.layers.map((CanvasLayer l) => l.id).toList(),
        <String>['shape-1', 'img-1', 'text-1'],
      );

      c.sendLayerBackward('text-1');
      expect(
        c.activeProject!.layers.map((CanvasLayer l) => l.id).toList(),
        <String>['shape-1', 'text-1', 'img-1'],
      );

      c.sendLayerToBack('img-1');
      expect(
        c.activeProject!.layers.map((CanvasLayer l) => l.id).toList(),
        <String>['img-1', 'shape-1', 'text-1'],
      );

      c.reorderLayerByIndex(0, 2);
      expect(
        c.activeProject!.layers.map((CanvasLayer l) => l.id).toList(),
        <String>['shape-1', 'text-1', 'img-1'],
      );
    });

    test('supports duplicate, copy/paste, deleteSelectedLayers, and signOut/accountSwitch hygiene', () {
      final StudioController c = _controllerWithProject();

      c.selectLayer('shape-1');
      c.selectLayer('text-1', additive: true);
      c.duplicateSelectedLayers();
      expect(c.activeProject!.layers.length, 5);
      expect(c.selectedLayers.length, 2);
      expect(c.selectedLayers.first.x, 124);
      expect(c.selectedLayers.first.y, 144);

      expect(c.hasClipboard, isFalse);
      c.copySelectedLayers();
      expect(c.hasClipboard, isTrue);

      c.pasteLayers();
      expect(c.activeProject!.layers.length, 7);

      // Lock one selected layer and deleteSelectedLayers -> only unlocked deleted
      final String firstSelected = c.selectedLayers.first.id;
      final String secondSelected = c.selectedLayers.last.id;
      c.toggleLayerLock(firstSelected);
      c.deleteSelectedLayers();
      expect(
        c.activeProject!.layers.any((CanvasLayer l) => l.id == firstSelected),
        isTrue,
      );
      expect(
        c.activeProject!.layers.any((CanvasLayer l) => l.id == secondSelected),
        isFalse,
      );

      // signOut clears clipboard, selection, and active gesture
      c.beginTransformGesture();
      c.signOut();
      expect(c.hasClipboard, isFalse);
      expect(c.selectedLayerIds, isEmpty);
      expect(c.selectedLayerId, isNull);

      // Cross-user setAuthenticatedSession also clears clipboard & selection
      c.setAuthenticatedSession(_googleSession(userId: 'google:user-a'));
      final StudioProject p = c.createBlankProject(AspectPreset.square1x1);
      c.selectLayer(p.layers.first.id);
      c.copySelectedLayers();
      expect(c.hasClipboard, isTrue);

      c.setAuthenticatedSession(
        _googleSession(
          userId: 'google:user-b',
          email: 'user-b@example.com',
          token: 'token-b',
        ),
      );
      expect(c.hasClipboard, isFalse);
      expect(c.selectedLayerIds, isEmpty);
      expect(c.selectedLayerId, isNull);
    });
  });

  group('Grouping, multi-transform, align, and distribute', () {
    test('groups, selects whole group with primary id, moves/resizes together, and ungroups', () {
      final StudioController c = _controllerWithProject();

      c.selectLayer('shape-1');
      expect(c.canGroupSelection, isFalse);
      c.selectLayer('text-1', additive: true);
      expect(c.canGroupSelection, isTrue);
      expect(c.canUngroupSelection, isFalse);

      c.groupSelectedLayers();
      final String? gid = _layerById(c, 'shape-1').groupId;
      expect(gid, isNotNull);
      expect(_layerById(c, 'text-1').groupId, gid);
      expect(c.canGroupSelection, isFalse);
      expect(c.canUngroupSelection, isTrue);

      // Selecting one grouped layer (additive: false) selects all layers in group
      // and sets the clicked layer as primary selectedLayerId.
      c.selectLayer('img-1');
      expect(c.selectedLayerIds, <String>{'img-1'});
      c.selectLayer('shape-1');
      expect(c.selectedLayerIds, <String>{'shape-1', 'text-1'});
      expect(c.selectedLayerId, 'shape-1');

      // Move group together
      c.moveSelectedLayersBy(30, -20);
      expect(_layerById(c, 'shape-1').x, 130);
      expect(_layerById(c, 'shape-1').y, 100);
      expect(_layerById(c, 'text-1').x, 350);
      expect(_layerById(c, 'text-1').y, 240);

      // Resize group together about anchor (130, 100) by 2x
      c.resizeSelectedLayersBy(
        scaleX: 2.0,
        scaleY: 2.0,
        anchorX: 130,
        anchorY: 100,
      );
      expect(_layerById(c, 'shape-1').x, 130);
      expect(_layerById(c, 'shape-1').width, 400);
      expect(_layerById(c, 'text-1').x, 130 + (350 - 130) * 2.0);
      expect(_layerById(c, 'text-1').width, 480);

      // Ungroup
      c.ungroupSelectedLayers();
      expect(_layerById(c, 'shape-1').groupId, isNull);
      expect(_layerById(c, 'text-1').groupId, isNull);
      expect(c.canUngroupSelection, isFalse);
    });

    test('aligns single layer to canvas in all 6 directions', () {
      final StudioController c = _controllerWithProject();
      c.selectLayer('shape-1'); // 200x100 on 1080x1080 canvas

      c.alignSelectedLayers(LayerAlignDirection.left);
      expect(_layerById(c, 'shape-1').x, 0);

      c.alignSelectedLayers(LayerAlignDirection.centerHorizontal);
      expect(_layerById(c, 'shape-1').x, 440);

      c.alignSelectedLayers(LayerAlignDirection.right);
      expect(_layerById(c, 'shape-1').x, 880);

      c.alignSelectedLayers(LayerAlignDirection.top);
      expect(_layerById(c, 'shape-1').y, 0);

      c.alignSelectedLayers(LayerAlignDirection.centerVertical);
      expect(_layerById(c, 'shape-1').y, 490);

      c.alignSelectedLayers(LayerAlignDirection.bottom);
      expect(_layerById(c, 'shape-1').y, 980);
    });

    test('aligns multi-selection to selection bounding box in all 6 directions', () {
      final StudioController c = _controllerWithProject(
        _buildTestProject(
          layers: const <CanvasLayer>[
            CanvasLayer(
              id: 'a',
              name: 'A',
              type: LayerType.shape,
              x: 100,
              y: 100,
              width: 100,
              height: 100,
            ),
            CanvasLayer(
              id: 'b',
              name: 'B',
              type: LayerType.shape,
              x: 400,
              y: 500,
              width: 200,
              height: 100,
            ),
          ],
        ),
      );

      // Selection bbox: x in [100, 600] (center 350), y in [100, 600] (center 350)
      c.selectAllLayers();

      c.alignSelectedLayers(LayerAlignDirection.left);
      expect(_layerById(c, 'a').x, 100);
      expect(_layerById(c, 'b').x, 100);

      c.undo();
      c.alignSelectedLayers(LayerAlignDirection.centerHorizontal);
      expect(_layerById(c, 'a').x, 300);
      expect(_layerById(c, 'b').x, 250);

      c.undo();
      c.alignSelectedLayers(LayerAlignDirection.right);
      expect(_layerById(c, 'a').x, 500);
      expect(_layerById(c, 'b').x, 400);

      c.undo();
      c.alignSelectedLayers(LayerAlignDirection.top);
      expect(_layerById(c, 'a').y, 100);
      expect(_layerById(c, 'b').y, 100);

      c.undo();
      c.alignSelectedLayers(LayerAlignDirection.centerVertical);
      expect(_layerById(c, 'a').y, 300);
      expect(_layerById(c, 'b').y, 300);

      c.undo();
      c.alignSelectedLayers(LayerAlignDirection.bottom);
      expect(_layerById(c, 'a').y, 500);
      expect(_layerById(c, 'b').y, 500);
    });

    test('distributes 3+ unlocked layers horizontally and vertically', () {
      final StudioController c = _controllerWithProject(
        _buildTestProject(
          layers: const <CanvasLayer>[
            CanvasLayer(
              id: 'l1',
              name: 'L1',
              type: LayerType.shape,
              x: 0,
              y: 0,
              width: 100,
              height: 100,
            ),
            CanvasLayer(
              id: 'l2',
              name: 'L2',
              type: LayerType.shape,
              x: 120,
              y: 140,
              width: 100,
              height: 100,
            ),
            CanvasLayer(
              id: 'l3',
              name: 'L3',
              type: LayerType.shape,
              x: 600,
              y: 700,
              width: 100,
              height: 100,
            ),
          ],
        ),
      );

      c.selectAllLayers();
      c.distributeSelectedLayers(LayerDistributeAxis.horizontal);
      expect(_layerById(c, 'l1').x, 0);
      expect(_layerById(c, 'l2').x, 300);
      expect(_layerById(c, 'l3').x, 600);

      c.distributeSelectedLayers(LayerDistributeAxis.vertical);
      expect(_layerById(c, 'l1').y, 0);
      expect(_layerById(c, 'l2').y, 350);
      expect(_layerById(c, 'l3').y, 700);
    });
  });

  group('Geometry, opacity, flip, nudge, inspectors, local PNG, and gestures', () {
    test('handles exact geometry, aspectRatioLocked, opacity, flip, and nudge', () {
      final StudioController c = _controllerWithProject();

      // shape-1 is 200x100 (2:1 aspect ratio)
      c.toggleLayerAspectRatioLock('shape-1');
      expect(_layerById(c, 'shape-1').aspectRatioLocked, isTrue);

      c.setLayerGeometry('shape-1', width: 400);
      expect(_layerById(c, 'shape-1').width, 400);
      expect(_layerById(c, 'shape-1').height, 200);

      c.setLayerGeometry('shape-1', height: 150, rotation: -30);
      expect(_layerById(c, 'shape-1').width, 300);
      expect(_layerById(c, 'shape-1').height, 150);
      expect(_layerById(c, 'shape-1').rotation, 330);

      c.setLayerOpacity('shape-1', 0.45);
      expect(_layerById(c, 'shape-1').opacity, 0.45);
      c.setLayerOpacity('shape-1', 2.5);
      expect(_layerById(c, 'shape-1').opacity, 1.0);

      c.selectLayer('shape-1');
      c.flipSelectedLayersHorizontal();
      c.flipSelectedLayersVertical();
      expect(_layerById(c, 'shape-1').flipHorizontal, isTrue);
      expect(_layerById(c, 'shape-1').flipVertical, isTrue);

      final double startX = _layerById(c, 'shape-1').x;
      final double startY = _layerById(c, 'shape-1').y;
      c.nudgeSelectedLayers(10, -5);
      expect(_layerById(c, 'shape-1').x, startX + 10);
      expect(_layerById(c, 'shape-1').y, startY - 5);
    });

    test('handles text, shape, and image crop inspectors', () {
      final StudioController c = _controllerWithProject();

      c.updateLayerTextStyle(
        'text-1',
        fontFamily: 'Playfair Display',
        fontSize: 64,
        fontWeight: FontWeight.w800,
        isItalic: true,
        isUnderline: true,
        textAlign: LayerTextAlign.center,
        lineHeight: 1.5,
        letterSpacing: 2.5,
        color: const Color(0xFF4F46E5),
      );
      final CanvasLayer text = _layerById(c, 'text-1');
      expect(text.fontFamily, 'Playfair Display');
      expect(text.fontSize, 64);
      expect(text.fontWeight, FontWeight.w800);
      expect(text.isItalic, isTrue);
      expect(text.isUnderline, isTrue);
      expect(text.textAlign, LayerTextAlign.center);
      expect(text.lineHeight, 1.5);
      expect(text.letterSpacing, 2.5);
      expect(text.fillColor, const Color(0xFF4F46E5));

      c.updateLayerShapeStyle(
        'shape-1',
        fillColor: const Color(0xFF10B981),
        strokeColor: const Color(0xFFFFFFFF),
        strokeWidth: 6,
        cornerRadius: 32,
        shapeKind: ShapeKind.pillBadge,
      );
      final CanvasLayer shape = _layerById(c, 'shape-1');
      expect(shape.fillColor, const Color(0xFF10B981));
      expect(shape.strokeColor, const Color(0xFFFFFFFF));
      expect(shape.strokeWidth, 6);
      expect(shape.cornerRadius, 32);
      expect(shape.shapeKind, ShapeKind.pillBadge);

      c.setLayerImageCrop('img-1', left: 0.1, top: 0.2, right: 0.15, bottom: 0.05);
      final CanvasLayer cropped = _layerById(c, 'img-1');
      expect(cropped.hasCrop, isTrue);
      expect(cropped.cropLeft, closeTo(0.1, 1e-6));
      expect(cropped.cropTop, closeTo(0.2, 1e-6));
      expect(cropped.cropRight, closeTo(0.15, 1e-6));
      expect(cropped.cropBottom, closeTo(0.05, 1e-6));

      c.resetLayerImageCrop('img-1');
      expect(_layerById(c, 'img-1').hasCrop, isFalse);
    });

    test('validates local PNG magic bytes and <=5MB on replaceLayerImageBytes & addLocalImageLayer', () {
      final StudioController c = _controllerWithProject();

      // Reject non-PNG bytes
      final Uint8List jpegFake = Uint8List.fromList(<int>[0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0]);
      expect(c.replaceLayerImageBytes('img-1', jpegFake), isFalse);
      expect(c.addLocalImageLayer(jpegFake), isFalse);

      // Reject > 5 MB PNG
      final Uint8List oversized = Uint8List(5 * 1024 * 1024 + 1);
      oversized.setRange(0, 8, <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
      expect(c.replaceLayerImageBytes('img-1', oversized), isFalse);
      expect(c.addLocalImageLayer(oversized), isFalse);

      // Valid replace preserves geometry, rotation, name, z-index, and other layers
      final CanvasLayer before = _layerById(c, 'img-1');
      final int indexBefore = c.activeProject!.layers
          .indexWhere((CanvasLayer l) => l.id == 'img-1');
      final Uint8List newBytes = _pngBytesB();
      expect(c.replaceLayerImageBytes('img-1', newBytes), isTrue);

      final CanvasLayer after = _layerById(c, 'img-1');
      final int indexAfter = c.activeProject!.layers
          .indexWhere((CanvasLayer l) => l.id == 'img-1');
      expect(after.id, before.id);
      expect(after.name, before.name);
      expect(after.x, before.x);
      expect(after.y, before.y);
      expect(after.width, before.width);
      expect(after.height, before.height);
      expect(after.rotation, before.rotation);
      expect(indexAfter, indexBefore);
      expect(after.imagePngBase64, base64Encode(newBytes));
      expect(after.imageBytes, equals(newBytes));

      // Valid addLocalImageLayer appends and selects new layer
      final int countBefore = c.activeProject!.layers.length;
      expect(
        c.addLocalImageLayer(newBytes, name: 'Uploaded Sticker'),
        isTrue,
      );
      expect(c.activeProject!.layers.length, countBefore + 1);
      expect(c.selectedLayer!.name, 'Uploaded Sticker');
      expect(c.selectedLayer!.type, LayerType.image);
      expect(c.selectedLayer!.imagePngBase64, base64Encode(newBytes));
      expect(c.selectedLayer!.imageBytes, equals(newBytes));
    });

    test('commits single-step undo entry for beginTransformGesture / endTransformGesture', () {
      final StudioController c = _controllerWithProject();
      c.selectLayer('shape-1');
      final double startX = _layerById(c, 'shape-1').x;

      c.beginTransformGesture();
      c.moveSelectedLayersBy(10, 0, recordUndo: false);
      c.moveSelectedLayersBy(15, 0, recordUndo: false);
      c.moveSelectedLayersBy(25, 0, recordUndo: false);
      expect(c.canUndo, isFalse);
      c.endTransformGesture();

      expect(_layerById(c, 'shape-1').x, startX + 50);
      expect(c.canUndo, isTrue);

      // Single undo reverts all 3 drag increments at once
      c.undo();
      expect(_layerById(c, 'shape-1').x, startX);
      expect(c.canUndo, isFalse);
      expect(c.canRedo, isTrue);

      c.redo();
      expect(_layerById(c, 'shape-1').x, startX + 50);

      // No-op gesture does not push an extra undo entry
      c.undo();
      expect(c.canUndo, isFalse);
      c.beginTransformGesture();
      c.endTransformGesture();
      expect(c.canUndo, isFalse);
    });
  });

  group('Lock protection across all mutations', () {
    test('leaves locked layers completely untouched across every mutation', () {
      final StudioController c = _controllerWithProject();

      // Lock all three layers (shape, text, image)
      c.toggleLayerLock('shape-1');
      c.toggleLayerLock('text-1');
      c.toggleLayerLock('img-1');
      c.selectAllLayers();

      final List<CanvasLayer> before = List<CanvasLayer>.from(
        c.activeProject!.layers,
      );

      c.renameLayer('shape-1', 'Mutated');
      c.reorderLayerByIndex(0, 2);
      c.bringLayerForward('shape-1');
      c.sendLayerBackward('img-1');
      c.bringLayerToFront('shape-1');
      c.sendLayerToBack('img-1');
      c.deleteSelectedLayers();
      c.groupSelectedLayers();
      c.ungroupSelectedLayers();
      c.moveSelectedLayersBy(50, 50);
      c.resizeSelectedLayersBy(
        scaleX: 1.5,
        scaleY: 1.5,
        anchorX: 0,
        anchorY: 0,
      );
      c.alignSelectedLayers(LayerAlignDirection.left);
      c.distributeSelectedLayers(LayerDistributeAxis.horizontal);
      c.setLayerGeometry('shape-1', x: 999, y: 999, width: 500, height: 500, rotation: 90);
      c.toggleLayerAspectRatioLock('shape-1');
      c.setLayerOpacity('shape-1', 0.2);
      c.flipSelectedLayersHorizontal();
      c.flipSelectedLayersVertical();
      c.nudgeSelectedLayers(10, 10);
      c.updateLayerTextStyle('text-1', fontFamily: 'Mono', fontSize: 99, isItalic: true);
      c.updateLayerShapeStyle('shape-1', fillColor: const Color(0xFF000000), strokeWidth: 12);
      c.setLayerImageCrop('img-1', left: 0.2, top: 0.2);
      c.resetLayerImageCrop('img-1');
      expect(c.replaceLayerImageBytes('img-1', _pngBytesB()), isFalse);

      final List<CanvasLayer> after = c.activeProject!.layers;
      expect(after.length, before.length);
      for (int i = 0; i < before.length; i++) {
        expect(after[i].id, before[i].id);
        expect(after[i].name, before[i].name);
        expect(after[i].x, before[i].x);
        expect(after[i].y, before[i].y);
        expect(after[i].width, before[i].width);
        expect(after[i].height, before[i].height);
        expect(after[i].rotation, before[i].rotation);
        expect(after[i].opacity, before[i].opacity);
        expect(after[i].flipHorizontal, before[i].flipHorizontal);
        expect(after[i].flipVertical, before[i].flipVertical);
        expect(after[i].aspectRatioLocked, before[i].aspectRatioLocked);
        expect(after[i].groupId, before[i].groupId);
        expect(after[i].fontFamily, before[i].fontFamily);
        expect(after[i].fillColor, before[i].fillColor);
        expect(after[i].cropLeft, before[i].cropLeft);
        expect(after[i].imagePngBase64, before[i].imagePngBase64);
      }
    });
  });

  group('AI Re-Prompt eligibility and live quota burn-down', () {
    test('canAiRePromptSelectedLayer is true ONLY for single unlocked PNG image layer', () {
      final StudioController c = _controllerWithProject();

      // Single unlocked PNG image -> true
      c.selectLayer('img-1');
      expect(c.canAiRePromptSelectedLayer, isTrue);

      // Shape or text -> false
      c.selectLayer('shape-1');
      expect(c.canAiRePromptSelectedLayer, isFalse);
      c.selectLayer('text-1');
      expect(c.canAiRePromptSelectedLayer, isFalse);

      // Multi-selection including image -> false
      c.selectLayer('img-1');
      c.selectLayer('text-1', additive: true);
      expect(c.canAiRePromptSelectedLayer, isFalse);

      // Grouped image -> false
      c.groupSelectedLayers();
      c.selectLayer('img-1');
      expect(c.canAiRePromptSelectedLayer, isFalse);
      c.ungroupSelectedLayers();

      // Locked image -> false
      c.selectLayer('img-1');
      expect(c.canAiRePromptSelectedLayer, isTrue);
      c.toggleLayerLock('img-1');
      expect(c.canAiRePromptSelectedLayer, isFalse);
    });

    test('decrements live quota immediately on accepted layer_edit, blocks duplicate in-flight submit, and never decrements on apply/discard/undo/redo', () async {
      final Completer<AuthHttpResponse> postGate = Completer<AuthHttpResponse>();
      final _StubTransport transport = _StubTransport(
        (String method, Uri uri, Map<String, String> headers, String? body) async {
          if (method == 'POST' && uri.path == '/api/v1/generate/jobs') {
            return postGate.future;
          }
          return AuthHttpResponse(
            statusCode: 200,
            body: jsonEncode(<String, Object?>{
              'daily_limit': 15,
              'daily_used': 2,
              'daily_remaining': 13,
              'reset_at': '2026-12-25T00:00:00Z',
              'monthly_global_cap': 100,
              'monthly_global_used': 12,
              'monthly_remaining': 88,
              'unit_price_configured': true,
              'generation_enabled': true,
              'fail_closed_reason': null,
            }),
          );
        },
      );

      final GenerateService service = GenerateService(
        apiBaseUrl: 'https://api.peelstudio.example',
        transport: transport,
      );

      final StudioController c = _controllerWithProject();
      c.setAuthenticatedSession(_googleSession());
      await c.syncQuotaStatus(service);
      expect(c.dailyAiCallsUsed, 2);
      expect(c.dailyAiRemaining, 13);

      // Launch first layer_edit submission
      final Future<GenerateJobResult> firstSubmit = c.submitLayerEditJob(
        service,
        projectId: 'proj-layers-1',
        layerId: 'img-1',
        prompt: 'Make it metallic gold',
      );

      // Double-tap while in-flight is blocked before hitting transport
      final GenerateJobResult duplicateSubmit = await c.submitLayerEditJob(
        service,
        projectId: 'proj-layers-1',
        layerId: 'img-1',
        prompt: 'Make it metallic gold',
      );
      expect(duplicateSubmit.isSuccess, isFalse);

      // Complete first 202 Accepted with decremented quota
      postGate.complete(
        AuthHttpResponse(
          statusCode: 202,
          body: jsonEncode(<String, Object?>{
            'job_id': 'job-edit-1',
            'status': 'queued',
            'mode': 'layer_edit',
            'prompt_preview': 'Make it metallic gold',
            'target_project_id': 'proj-layers-1',
            'target_layer_id': 'img-1',
            'target_layer_name': 'Hero Cutout',
            'quota': <String, Object?>{
              'daily_used': 3,
              'daily_limit': 15,
              'daily_remaining': 12,
              'monthly_used': 13,
              'monthly_limit': 100,
              'monthly_remaining': 87,
              'reset_at': '2026-12-25T00:00:00Z',
            },
          }),
        ),
      );

      final GenerateJobResult accepted = await firstSubmit;
      expect(accepted.isSuccess, isTrue);
      expect(c.dailyAiCallsUsed, 3);
      expect(c.dailyAiRemaining, 12);
      expect(
        transport.calls.where((String s) => s == 'POST /api/v1/generate/jobs').length,
        1,
      );

      // Apply, undo, redo, and dismiss MUST NOT change live quota
      final bool applied = c.applyLayerEditToProject(
        projectId: 'proj-layers-1',
        layerId: 'img-1',
        editedPngBase64: _pngBase64B,
        jobId: 'job-edit-1',
      );
      expect(applied, isTrue);
      expect(c.dailyAiCallsUsed, 3);
      expect(c.dailyAiRemaining, 12);

      c.undo();
      expect(c.dailyAiCallsUsed, 3);
      expect(c.dailyAiRemaining, 12);

      c.redo();
      expect(c.dailyAiCallsUsed, 3);
      expect(c.dailyAiRemaining, 12);

      c.dismissBackgroundJob('job-edit-1');
      expect(c.dailyAiCallsUsed, 3);
      expect(c.dailyAiRemaining, 12);

      c.dispose();
    });
  });

  group('Post-review polish: legacy lock guards, grouped AI guard, local clipboard reset, aspect-lock resize, and slider undo', () {
    test('legacy lock guards block updateLayerFill, updateLayerStroke, updateTextLayer, reorderLayer, and deleteLayer', () {
      final StudioController c = _controllerWithProject();

      c.toggleLayerLock('shape-1');
      c.toggleLayerLock('text-1');

      final CanvasLayer shapeBefore = _layerById(c, 'shape-1');
      final CanvasLayer textBefore = _layerById(c, 'text-1');
      final List<String> orderBefore =
          c.activeProject!.layers.map((CanvasLayer l) => l.id).toList();

      c.updateLayerFill('shape-1', const Color(0xFF000000));
      c.updateLayerStroke(
        'shape-1',
        strokeColor: const Color(0xFFFF0000),
        strokeWidth: 12,
      );
      c.updateTextLayer(
        'text-1',
        text: 'Mutated',
        fontSize: 96,
        textAlign: LayerTextAlign.right,
        fontWeight: FontWeight.w900,
      );
      c.reorderLayer('shape-1', moveUp: true);
      c.deleteLayer('shape-1');
      c.deleteLayer('text-1');

      final CanvasLayer shapeAfter = _layerById(c, 'shape-1');
      final CanvasLayer textAfter = _layerById(c, 'text-1');
      expect(shapeAfter.fillColor, shapeBefore.fillColor);
      expect(shapeAfter.strokeColor, shapeBefore.strokeColor);
      expect(shapeAfter.strokeWidth, shapeBefore.strokeWidth);
      expect(textAfter.text, textBefore.text);
      expect(textAfter.fontSize, textBefore.fontSize);
      expect(textAfter.textAlign, textBefore.textAlign);
      expect(textAfter.fontWeight, textBefore.fontWeight);
      expect(
        c.activeProject!.layers.map((CanvasLayer l) => l.id).toList(),
        orderBefore,
      );
    });

    test('submitLayerEditJob rejects a grouped PNG layer with 0 HTTP calls', () async {
      final _StubTransport transport = _StubTransport(
        (String method, Uri uri, Map<String, String> headers, String? body) async {
          return const AuthHttpResponse(statusCode: 500, body: '{}');
        },
      );
      final GenerateService service = GenerateService(
        apiBaseUrl: 'https://api.peelstudio.example',
        transport: transport,
      );

      final StudioController c = _controllerWithProject();
      c.setAuthenticatedSession(_googleSession());
      c.selectLayer('img-1');
      c.selectLayer('text-1', additive: true);
      c.groupSelectedLayers();
      expect(_layerById(c, 'img-1').groupId, isNotNull);

      final GenerateJobResult result = await c.submitLayerEditJob(
        service,
        projectId: 'proj-layers-1',
        layerId: 'img-1',
        prompt: 'Add gold rim light',
      );

      expect(result.isSuccess, isFalse);
      expect(result.message.toLowerCase(), contains('ungroup'));
      expect(transport.calls, isEmpty);
      c.dispose();
    });

    test('signOut and account switch clear clipboard and active gesture snapshot', () {
      final StudioController c = _controllerWithProject();
      const AuthSession userA = AuthSession(
        userId: 'google:user-a',
        tenantId: 'tenant:user-a',
        role: 'beta_creator',
        isAdmin: false,
        authProvider: 'google',
        email: 'a@example.com',
        accessToken: 'tok-a',
      );
      const AuthSession userB = AuthSession(
        userId: 'google:user-b',
        tenantId: 'tenant:user-b',
        role: 'beta_creator',
        isAdmin: false,
        authProvider: 'google',
        email: 'b@example.com',
        accessToken: 'tok-b',
      );

      c.setAuthenticatedSession(userA);
      final StudioProject projA = _buildTestProject(id: 'proj-a');
      c.addGeneratedProject(projA);
      c.openProject(projA.id);
      c.selectLayer('shape-1');
      c.copySelectedLayers();
      expect(c.hasClipboard, isTrue);

      c.beginTransformGesture();
      c.setAuthenticatedSession(userB);
      expect(c.hasClipboard, isFalse);

      // Ending gesture after account switch should not push stale undo.
      c.endTransformGesture();
      expect(c.canUndo, isFalse);

      final StudioProject projB = _buildTestProject(id: 'proj-b');
      c.addGeneratedProject(projB);
      c.openProject(projB.id);
      c.selectLayer('shape-1');
      c.copySelectedLayers();
      expect(c.hasClipboard, isTrue);

      c.beginTransformGesture();
      c.signOut();
      expect(c.hasClipboard, isFalse);

      // Ending gesture after signOut should not push stale undo.
      c.endTransformGesture();
      expect(c.canUndo, isFalse);
    });

    test('resizeLayer preserves aspect ratio when aspectRatioLocked is true', () {
      final StudioController c = _controllerWithProject();
      // shape-1 starts at 200x100 (2:1 aspect ratio)
      c.toggleLayerAspectRatioLock('shape-1');

      c.resizeLayer('shape-1', width: 400, height: 150);
      final CanvasLayer afterWidthDriven = _layerById(c, 'shape-1');
      expect(afterWidthDriven.width, closeTo(400, 1e-6));
      expect(afterWidthDriven.height, closeTo(200, 1e-6));

      c.resizeLayer('shape-1', width: 410, height: 300);
      final CanvasLayer afterHeightDriven = _layerById(c, 'shape-1');
      expect(afterHeightDriven.width, closeTo(600, 1e-6));
      expect(afterHeightDriven.height, closeTo(300, 1e-6));
    });

    test('beginTransformGesture + multiple slider mutations + endTransformGesture records 1 undo step', () {
      final StudioController c = _controllerWithProject();
      expect(_layerById(c, 'shape-1').opacity, 1.0);

      c.beginTransformGesture();
      c.setLayerOpacity('shape-1', 0.9);
      c.setLayerOpacity('shape-1', 0.8);
      c.setLayerOpacity('shape-1', 0.7);
      c.setLayerOpacity('shape-1', 0.6);
      c.setLayerOpacity('shape-1', 0.5);
      expect(c.canUndo, isFalse);
      c.endTransformGesture();

      expect(_layerById(c, 'shape-1').opacity, closeTo(0.5, 1e-6));
      expect(c.canUndo, isTrue);

      c.undo();
      expect(_layerById(c, 'shape-1').opacity, closeTo(1.0, 1e-6));
      expect(c.canUndo, isFalse);
      expect(c.canRedo, isTrue);

      c.redo();
      expect(_layerById(c, 'shape-1').opacity, closeTo(0.5, 1e-6));
    });
  });
}
