import 'package:flutter/material.dart';

import 'layer_model.dart';

/// Supported V1 social media aspect presets.
enum AspectPreset {
  square1x1(
    label: '1:1 Square',
    ratioLabel: '1:1',
    width: 1080,
    height: 1080,
    useCase: 'Instagram & LinkedIn feed posts',
  ),
  portrait4x5(
    label: '4:5 Portrait',
    ratioLabel: '4:5',
    width: 1080,
    height: 1350,
    useCase: 'Instagram feed portrait carousels',
  ),
  story9x16(
    label: '9:16 Story / Reel',
    ratioLabel: '9:16',
    width: 1080,
    height: 1920,
    useCase: 'Stories, Reels, Shorts, TikTok covers',
  ),
  thumbnail16x9(
    label: '16:9 Thumbnail',
    ratioLabel: '16:9',
    width: 1920,
    height: 1080,
    useCase: 'YouTube thumbnails & slide covers',
  );

  const AspectPreset({
    required this.label,
    required this.ratioLabel,
    required this.width,
    required this.height,
    required this.useCase,
  });

  final String label;
  final String ratioLabel;
  final int width;
  final int height;
  final String useCase;

  double get aspectRatio => width / height;
  String get dimensionsLabel => '$width × $height';
}

/// Immutable layered studio project stored locally.
class StudioProject {
  const StudioProject({
    required this.id,
    required this.title,
    required this.preset,
    required this.backgroundColor,
    required this.layers,
    required this.updatedAt,
  });

  final String id;
  final String title;
  final AspectPreset preset;
  final Color backgroundColor;

  /// Layers ordered bottom-to-top (index 0 is furthest back).
  final List<CanvasLayer> layers;
  final DateTime updatedAt;

  int get width => preset.width;
  int get height => preset.height;

  StudioProject copyWith({
    String? id,
    String? title,
    AspectPreset? preset,
    Color? backgroundColor,
    List<CanvasLayer>? layers,
    DateTime? updatedAt,
  }) {
    return StudioProject(
      id: id ?? this.id,
      title: title ?? this.title,
      preset: preset ?? this.preset,
      backgroundColor: backgroundColor ?? this.backgroundColor,
      layers: layers ?? this.layers,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }
}

/// Built-in rich multi-layer starter compositions for local-first editing.
abstract final class StarterProjects {
  static List<StudioProject> initialProjects() {
    final DateTime now = DateTime.now().toUtc();
    return <StudioProject>[
      creatorLaunchSquare(
        id: 'starter-launch-1x1',
        updatedAt: now.subtract(const Duration(minutes: 12)),
      ),
      weeklyDropStory(
        id: 'starter-story-9x16',
        updatedAt: now.subtract(const Duration(hours: 2)),
      ),
    ];
  }

  static StudioProject creatorLaunchSquare({
    required String id,
    required DateTime updatedAt,
    String title = 'Creator Drop — 1:1 Launch',
  }) {
    return StudioProject(
      id: id,
      title: title,
      preset: AspectPreset.square1x1,
      backgroundColor: const Color(0xFF111827),
      updatedAt: updatedAt,
      layers: const <CanvasLayer>[
        CanvasLayer(
          id: 'layer-bg-accent',
          name: 'Indigo Accent Orb',
          type: LayerType.shape,
          shapeKind: ShapeKind.circle,
          x: 680,
          y: -120,
          width: 520,
          height: 520,
          fillColor: Color(0xFF4F46E5),
          opacity: 0.9,
        ),
        CanvasLayer(
          id: 'layer-hero-card',
          name: 'Studio Hero Card',
          type: LayerType.shape,
          shapeKind: ShapeKind.roundedCard,
          x: 90,
          y: 120,
          width: 900,
          height: 840,
          cornerRadius: 48,
          fillColor: Color(0xFFFFFFFF),
          strokeColor: Color(0xFF111827),
          strokeWidth: 6,
        ),
        CanvasLayer(
          id: 'layer-pill-badge',
          name: 'Release Pill Badge',
          type: LayerType.shape,
          shapeKind: ShapeKind.pillBadge,
          x: 150,
          y: 190,
          width: 340,
          height: 76,
          fillColor: Color(0xFFF5B800),
        ),
        CanvasLayer(
          id: 'layer-badge-text',
          name: 'Badge Label',
          type: LayerType.text,
          x: 150,
          y: 205,
          width: 340,
          height: 52,
          text: 'NEW RELEASE',
          fontSize: 32,
          fontWeight: FontWeight.w800,
          fillColor: Color(0xFF111827),
          textAlign: LayerTextAlign.center,
        ),
        CanvasLayer(
          id: 'layer-headline',
          name: 'Main Headline',
          type: LayerType.text,
          x: 150,
          y: 330,
          width: 780,
          height: 260,
          text: 'Peel ideas into\neditable layers.',
          fontSize: 88,
          fontWeight: FontWeight.w800,
          fillColor: Color(0xFF111827),
        ),
        CanvasLayer(
          id: 'layer-subcopy',
          name: 'Subtitle Copy',
          type: LayerType.text,
          x: 150,
          y: 620,
          width: 760,
          height: 120,
          text: 'Fast layered graphics for solo creators and lean teams.',
          fontSize: 38,
          fontWeight: FontWeight.w500,
          fillColor: Color(0xFF4B5563),
        ),
        CanvasLayer(
          id: 'layer-cta-pill',
          name: 'Footer Accent Bar',
          type: LayerType.shape,
          shapeKind: ShapeKind.roundedCard,
          x: 150,
          y: 800,
          width: 420,
          height: 88,
          cornerRadius: 24,
          fillColor: Color(0xFF4F46E5),
        ),
        CanvasLayer(
          id: 'layer-cta-text',
          name: 'Footer CTA Text',
          type: LayerType.text,
          x: 150,
          y: 822,
          width: 420,
          height: 48,
          text: 'SWIPE FOR TEMPLATES →',
          fontSize: 28,
          fontWeight: FontWeight.w700,
          fillColor: Color(0xFFFFFFFF),
          textAlign: LayerTextAlign.center,
        ),
      ],
    );
  }

  static StudioProject weeklyDropStory({
    required String id,
    required DateTime updatedAt,
    String title = 'Weekly Creator Story — 9:16',
  }) {
    return StudioProject(
      id: id,
      title: title,
      preset: AspectPreset.story9x16,
      backgroundColor: const Color(0xFFF6F7F9),
      updatedAt: updatedAt,
      layers: const <CanvasLayer>[
        CanvasLayer(
          id: 'story-gold-block',
          name: 'Peel Gold Banner',
          type: LayerType.shape,
          shapeKind: ShapeKind.roundedCard,
          x: 72,
          y: 180,
          width: 936,
          height: 620,
          cornerRadius: 56,
          fillColor: Color(0xFFF5B800),
          strokeColor: Color(0xFF111827),
          strokeWidth: 8,
        ),
        CanvasLayer(
          id: 'story-title',
          name: 'Story Headline',
          type: LayerType.text,
          x: 130,
          y: 280,
          width: 820,
          height: 360,
          text: '3 LAYERED\nSOCIAL TIPS\nFOR FRIDAY',
          fontSize: 96,
          fontWeight: FontWeight.w800,
          fillColor: Color(0xFF111827),
        ),
        CanvasLayer(
          id: 'story-card',
          name: 'Detail Card',
          type: LayerType.shape,
          shapeKind: ShapeKind.roundedCard,
          x: 72,
          y: 860,
          width: 936,
          height: 760,
          cornerRadius: 48,
          fillColor: Color(0xFFFFFFFF),
          strokeColor: Color(0xFFE5E7EB),
          strokeWidth: 4,
        ),
        CanvasLayer(
          id: 'story-body',
          name: 'Checklist Copy',
          type: LayerType.text,
          x: 130,
          y: 960,
          width: 820,
          height: 440,
          text: '01  Keep headlines bold\n02  Leave generous margin\n03  Export crisp 2x PNG',
          fontSize: 52,
          fontWeight: FontWeight.w600,
          fillColor: Color(0xFF111827),
        ),
        CanvasLayer(
          id: 'story-badge',
          name: 'Handle Pill',
          type: LayerType.shape,
          shapeKind: ShapeKind.pillBadge,
          x: 240,
          y: 1460,
          width: 600,
          height: 92,
          fillColor: Color(0xFF111827),
        ),
        CanvasLayer(
          id: 'story-handle',
          name: 'Creator Handle',
          type: LayerType.text,
          x: 240,
          y: 1486,
          width: 600,
          height: 48,
          text: '@PEELSTUDIO.APP',
          fontSize: 34,
          fontWeight: FontWeight.w700,
          fillColor: Color(0xFFF5B800),
          textAlign: LayerTextAlign.center,
        ),
      ],
    );
  }

  static StudioProject podcastThumbnail16x9({
    required String id,
    required DateTime updatedAt,
    String title = 'Creator Episode — 16:9 Cover',
  }) {
    return StudioProject(
      id: id,
      title: title,
      preset: AspectPreset.thumbnail16x9,
      backgroundColor: const Color(0xFF111827),
      updatedAt: updatedAt,
      layers: const <CanvasLayer>[
        CanvasLayer(
          id: 'thumb-gold-panel',
          name: 'Right Gold Panel',
          type: LayerType.shape,
          shapeKind: ShapeKind.roundedCard,
          x: 1180,
          y: 80,
          width: 660,
          height: 920,
          cornerRadius: 48,
          fillColor: Color(0xFFF5B800),
        ),
        CanvasLayer(
          id: 'thumb-circle',
          name: 'Studio Circle Accent',
          type: LayerType.shape,
          shapeKind: ShapeKind.circle,
          x: 1320,
          y: 260,
          width: 380,
          height: 380,
          fillColor: Color(0xFF4F46E5),
          strokeColor: Color(0xFF111827),
          strokeWidth: 10,
        ),
        CanvasLayer(
          id: 'thumb-ep-pill',
          name: 'Episode Pill',
          type: LayerType.shape,
          shapeKind: ShapeKind.pillBadge,
          x: 100,
          y: 130,
          width: 360,
          height: 82,
          fillColor: Color(0xFF4F46E5),
        ),
        CanvasLayer(
          id: 'thumb-ep-label',
          name: 'Episode Label',
          type: LayerType.text,
          x: 100,
          y: 152,
          width: 360,
          height: 46,
          text: 'EPISODE 14',
          fontSize: 34,
          fontWeight: FontWeight.w800,
          fillColor: Color(0xFFFFFFFF),
          textAlign: LayerTextAlign.center,
        ),
        CanvasLayer(
          id: 'thumb-headline',
          name: 'Episode Headline',
          type: LayerType.text,
          x: 100,
          y: 280,
          width: 1020,
          height: 480,
          text: 'Ship Layered\nSocial Assets\nin 60 Seconds',
          fontSize: 116,
          fontWeight: FontWeight.w800,
          fillColor: Color(0xFFFFFFFF),
        ),
        CanvasLayer(
          id: 'thumb-footer',
          name: 'Episode Footer',
          type: LayerType.text,
          x: 100,
          y: 840,
          width: 960,
          height: 90,
          text: 'Editable SVG + 2x PNG workflow for lean teams',
          fontSize: 42,
          fontWeight: FontWeight.w500,
          fillColor: Color(0xFFD1D5DB),
        ),
      ],
    );
  }

  static StudioProject blankProject({
    required String id,
    required AspectPreset preset,
    required DateTime updatedAt,
    String? title,
  }) {
    final double w = preset.width.toDouble();
    final double h = preset.height.toDouble();
    return StudioProject(
      id: id,
      title: title ?? 'Untitled ${preset.ratioLabel} Design',
      preset: preset,
      backgroundColor: const Color(0xFFFFFFFF),
      updatedAt: updatedAt,
      layers: <CanvasLayer>[
        CanvasLayer(
          id: 'layer-starter-card',
          name: 'Accent Card',
          type: LayerType.shape,
          shapeKind: ShapeKind.roundedCard,
          x: w * 0.1,
          y: h * 0.12,
          width: w * 0.8,
          height: h * 0.34,
          cornerRadius: 36,
          fillColor: const Color(0xFFF5B800),
        ),
        CanvasLayer(
          id: 'layer-starter-title',
          name: 'Headline',
          type: LayerType.text,
          x: w * 0.15,
          y: h * 0.2,
          width: w * 0.7,
          height: h * 0.2,
          text: 'Start peeling layers',
          fontSize: (w * 0.068).clamp(42.0, 96.0),
          fontWeight: FontWeight.w800,
          fillColor: const Color(0xFF111827),
        ),
      ],
    );
  }
}
