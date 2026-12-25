import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:peel_studio/models/layer_model.dart';
import 'package:peel_studio/models/project_model.dart';
import 'package:peel_studio/services/svg_exporter.dart';

void main() {
  const SvgExporter exporter = SvgExporter();

  group('SvgExporter', () {
    test('exports valid standalone SVG with <g> groups and live <text>', () {
      final StudioProject project = StarterProjects.creatorLaunchSquare(
        id: 'test-1',
        updatedAt: DateTime.utc(2026, 12, 24),
      );

      final String svg = exporter.exportProject(project);

      expect(svg, contains('<?xml version="1.0" encoding="UTF-8"?>'));
      expect(svg, contains('<svg xmlns="http://www.w3.org/2000/svg"'));
      expect(svg, contains('viewBox="0 0 1080 1080"'));
      expect(svg, contains('<g id="layer-hero-card"'));
      expect(svg, contains('<text '));
      expect(svg, contains('Peel ideas into'));
      expect(svg, contains('</svg>'));
    });

    test('escapes XML special characters to prevent XSS/injection', () {
      final StudioProject project = StudioProject(
        id: 'xss-proj',
        title: 'Launch <script>alert("xss")</script> & More',
        preset: AspectPreset.square1x1,
        backgroundColor: const Color(0xFFFFFFFF),
        updatedAt: DateTime.utc(2026, 12, 24),
        layers: const <CanvasLayer>[
          CanvasLayer(
            id: 'unsafe id" onclick="evil()',
            name: 'Layer <img src=x onerror=alert(1)>',
            type: LayerType.text,
            x: 20,
            y: 40,
            width: 400,
            height: 80,
            text: '<script>alert("pwn")</script> & \'quotes\'',
          ),
        ],
      );

      final String svg = exporter.exportProject(project);

      expect(svg, isNot(contains('<script>')));
      expect(svg, isNot(contains('onclick="evil()"')));
      expect(svg, contains('&lt;script&gt;alert(&quot;pwn&quot;)&lt;/script&gt;'));
      expect(svg, contains('&amp; &apos;quotes&apos;'));
    });

    test('omits hidden layers from exported SVG', () {
      final StudioProject project = StudioProject(
        id: 'vis-proj',
        title: 'Visibility Test',
        preset: AspectPreset.square1x1,
        backgroundColor: const Color(0xFFFFFFFF),
        updatedAt: DateTime.utc(2026, 12, 24),
        layers: const <CanvasLayer>[
          CanvasLayer(
            id: 'visible-layer',
            name: 'Visible',
            type: LayerType.text,
            x: 10,
            y: 10,
            width: 200,
            height: 50,
            text: 'Shown',
            visible: true,
          ),
          CanvasLayer(
            id: 'hidden-layer',
            name: 'Hidden',
            type: LayerType.text,
            x: 10,
            y: 80,
            width: 200,
            height: 50,
            text: 'Secret',
            visible: false,
          ),
        ],
      );

      final String svg = exporter.exportProject(project);

      expect(svg, contains('id="visible-layer"'));
      expect(svg, isNot(contains('id="hidden-layer"')));
      expect(svg, isNot(contains('Secret')));
    });
  });
}
