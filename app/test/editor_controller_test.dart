import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/models/layer_model.dart';
import 'package:peel_studio/models/project_model.dart';
import 'package:peel_studio/state/studio_controller.dart';

void main() {
  group('StudioController', () {
    test('supports adding, moving, resizing, rotating, and undo/redo', () {
      final StudioController controller = StudioController();
      final StudioProject project =
          controller.createBlankProject(AspectPreset.square1x1);
      final int initialCount = project.layers.length;

      controller.addTextLayer(text: 'Hello Peel');
      expect(controller.activeProject!.layers.length, initialCount + 1);
      expect(controller.canUndo, isTrue);

      final CanvasLayer added = controller.selectedLayer!;
      final double startX = added.x;
      controller.moveLayer(added.id, 40, 25);
      expect(controller.selectedLayer!.x, startX + 40);

      controller.resizeLayer(added.id, width: 500, height: 180);
      expect(controller.selectedLayer!.width, 500);
      expect(controller.selectedLayer!.height, 180);

      controller.rotateLayer(added.id, 15);
      expect(controller.selectedLayer!.rotation, 15);

      controller.undo();
      expect(controller.selectedLayer!.rotation, 0);
      expect(controller.canRedo, isTrue);

      controller.redo();
      expect(controller.selectedLayer!.rotation, 15);
    });

    test('supports z-index reorder, visibility, lock, recolor, and delete', () {
      final StudioController controller = StudioController();
      controller.createBlankProject(AspectPreset.portrait4x5);
      controller.addShapeLayer(ShapeKind.circle);

      final List<CanvasLayer> layers = controller.activeProject!.layers;
      final String topLayerId = layers.last.id;

      // Move down
      controller.reorderLayer(topLayerId, moveUp: false);
      expect(
        controller.activeProject!.layers[layers.length - 2].id,
        topLayerId,
      );

      // Recolor
      controller.updateLayerFill(topLayerId, const Color(0xFF10B981));
      expect(
        controller.activeProject!.layers
            .firstWhere((CanvasLayer l) => l.id == topLayerId)
            .fillColor,
        const Color(0xFF10B981),
      );

      // Lock prevents moving
      final double lockedX = controller.activeProject!.layers
          .firstWhere((CanvasLayer l) => l.id == topLayerId)
          .x;
      controller.toggleLayerLock(topLayerId);
      controller.moveLayer(topLayerId, 100, 100);
      expect(
        controller.activeProject!.layers
            .firstWhere((CanvasLayer l) => l.id == topLayerId)
            .x,
        lockedX,
      );

      // Visibility toggle
      controller.toggleLayerVisibility(topLayerId);
      expect(
        controller.activeProject!.layers
            .firstWhere((CanvasLayer l) => l.id == topLayerId)
            .visible,
        isFalse,
      );

      // Delete layer: locked layer is protected until unlocked
      final int beforeDelete = controller.activeProject!.layers.length;
      controller.deleteLayer(topLayerId);
      expect(controller.activeProject!.layers.length, beforeDelete);

      controller.toggleLayerLock(topLayerId);
      controller.deleteLayer(topLayerId);
      expect(controller.activeProject!.layers.length, beforeDelete - 1);
    });

    test('deletes project cleanly', () {
      final StudioController controller = StudioController();
      final int initialCount = controller.projects.length;
      final String idToDelete = controller.projects.first.id;
      controller.openProject(idToDelete);

      controller.deleteProject(idToDelete);
      expect(controller.projects.length, initialCount - 1);
      expect(controller.activeProject, isNull);
    });
  });
}
