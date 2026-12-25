import 'package:flutter/material.dart';

import '../models/layer_effects.dart';
import '../models/layer_model.dart';
import '../state/studio_controller.dart';
import '../theme/peel_theme.dart';

/// Responsive, lock-guarded Effects & Style panel for a single selected layer.
///
/// Uses an eager [SingleChildScrollView] + [Column] (never lazy [ListView]) so
/// all controls remain discoverable in both desktop side panels and narrow
/// phone modal sheets (>= 320px).
class LayerEffectsPanel extends StatelessWidget {
  const LayerEffectsPanel({
    super.key,
    required this.controller,
    required this.layer,
    required this.compareOriginal,
    required this.onCompareOriginalChanged,
  });

  final StudioController controller;
  final CanvasLayer layer;
  final bool compareOriginal;
  final ValueChanged<bool> onCompareOriginalChanged;

  @override
  Widget build(BuildContext context) {
    final PeelPalette p = context.peel;
    final bool locked = layer.locked;
    final LayerEffects effects = layer.effects;
    final LayerAdjustments adjustments = effects.adjustments;
    final LayerShadow shadow = effects.shadow;
    final LayerGlow glow = effects.glow;
    final LayerTextEffect textEffect = effects.textEffect;
    final ShapeGradientFill shapeGradient = effects.shapeGradient;

    return SingleChildScrollView(
      key: const Key('effects-panel-root'),
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  layer.name,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: p.primaryInk,
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: p.studioBackdrop,
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: p.border),
                ),
                child: Text(
                  'Local • 0 credits',
                  style: TextStyle(
                    color: p.secondaryInk,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          if (locked) ...<Widget>[
            const SizedBox(height: 10),
            Container(
              key: const Key('effects-locked-banner'),
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: p.goldSoft,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: p.peelGold),
              ),
              child: Row(
                children: <Widget>[
                  Icon(
                    Icons.lock_outline,
                    size: 16,
                    color: p.primaryInk,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Layer is locked. Unlock it in the Layers list to edit effects.',
                      style: TextStyle(
                        color: p.primaryInk,
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
          const SizedBox(height: 10),
          // Top action bar: Compare Original, Reset All, Copy Style, Paste Style
          Wrap(
            spacing: 6,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: <Widget>[
              FilterChip(
                key: const Key('effects-compare-original-toggle'),
                avatar: Icon(
                  compareOriginal ? Icons.compare : Icons.compare_outlined,
                  size: 16,
                  color: compareOriginal ? p.studioIndigo : p.primaryInk,
                ),
                label: const Text('Compare Original'),
                selected: compareOriginal,
                onSelected: onCompareOriginalChanged,
              ),
              OutlinedButton.icon(
                key: const Key('effects-reset-all'),
                style: _compactButtonStyle(),
                onPressed: (!locked && effects.hasAnyEffect)
                    ? () {
                        if (compareOriginal) {
                          onCompareOriginalChanged(false);
                        }
                        controller.resetLayerEffects(layer.id);
                      }
                    : null,
                icon: const Icon(Icons.restart_alt, size: 16),
                label: const Text('Reset All'),
              ),
              OutlinedButton.icon(
                key: const Key('effects-copy-style'),
                style: _compactButtonStyle(),
                onPressed: controller.copySelectedLayerStyle,
                icon: const Icon(Icons.style_outlined, size: 16),
                label: const Text('Copy Style'),
              ),
              OutlinedButton.icon(
                key: const Key('effects-paste-style'),
                style: _compactButtonStyle(),
                onPressed: (!locked && controller.hasStyleClipboard)
                    ? () => controller.pasteStyleToSelectedLayers()
                    : null,
                icon: const Icon(Icons.format_paint_outlined, size: 16),
                label: const Text('Paste Style'),
              ),
            ],
          ),
          const SizedBox(height: 16),
          const Divider(height: 1),
          const SizedBox(height: 14),

          // FILTER PRESETS
          _sectionTitle(p, 'Filter Presets'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: LayerFilterPreset.values.map((LayerFilterPreset preset) {
              final bool selected = effects.preset == preset;
              return ChoiceChip(
                key: Key('effects-preset-${preset.name}'),
                label: Text(preset.label),
                selected: selected,
                onSelected: locked
                    ? null
                    : (bool isSelected) {
                        if (isSelected) {
                          controller.setLayerFilterPreset(layer.id, preset);
                        }
                      },
              );
            }).toList(),
          ),
          const SizedBox(height: 10),
          _buildSliderRow(
            palette: p,
            sliderKey: const Key('effects-preset-strength-slider'),
            label: 'Strength',
            valueLabel: '${(effects.presetStrength * 100).round()}%',
            value: effects.presetStrength.clamp(0.0, 1.0),
            min: 0.0,
            max: 1.0,
            enabled: !locked && effects.preset != LayerFilterPreset.none,
            onChanged: (double value) {
              controller.setLayerFilterPreset(
                layer.id,
                effects.preset,
                strength: value,
              );
            },
          ),
          if (effects.preset == LayerFilterPreset.duotone) ...<Widget>[
            const SizedBox(height: 8),
            _subLabel(p, 'Duotone Dark'),
            const SizedBox(height: 6),
            _buildColorSwatches(
              palette: p,
              keyPrefix: 'effects-duotone-dark',
              selectedColor: effects.duotoneDark,
              enabled: !locked,
              onSelect: (Color c) {
                controller.updateLayerEffects(
                  layer.id,
                  effects.copyWith(duotoneDark: c),
                );
              },
            ),
            const SizedBox(height: 8),
            _subLabel(p, 'Duotone Light'),
            const SizedBox(height: 6),
            _buildColorSwatches(
              palette: p,
              keyPrefix: 'effects-duotone-light',
              selectedColor: effects.duotoneLight,
              enabled: !locked,
              onSelect: (Color c) {
                controller.updateLayerEffects(
                  layer.id,
                  effects.copyWith(duotoneLight: c),
                );
              },
            ),
          ],

          const SizedBox(height: 14),
          const Divider(height: 1),
          const SizedBox(height: 14),

          // ADJUSTMENTS
          Row(
            children: <Widget>[
              Expanded(child: _sectionTitle(p, 'Adjustments')),
              TextButton(
                key: const Key('effects-reset-adjustments'),
                onPressed: (!locked && !adjustments.isIdentity)
                    ? () => controller.resetLayerAdjustments(layer.id)
                    : null,
                child: const Text('Reset'),
              ),
            ],
          ),
          const SizedBox(height: 4),
          _buildAdjustmentSlider(
            palette: p,
            fieldId: 'brightness',
            label: 'Brightness',
            value: adjustments.brightness.clamp(-1.0, 1.0),
            min: -1.0,
            max: 1.0,
            valueLabel: '${(adjustments.brightness * 100).round()}%',
            enabled: !locked,
            onChanged: (double v) => controller.updateLayerAdjustments(
              layer.id,
              adjustments.copyWith(brightness: v),
            ),
          ),
          _buildAdjustmentSlider(
            palette: p,
            fieldId: 'contrast',
            label: 'Contrast',
            value: adjustments.contrast.clamp(-1.0, 1.0),
            min: -1.0,
            max: 1.0,
            valueLabel: '${(adjustments.contrast * 100).round()}%',
            enabled: !locked,
            onChanged: (double v) => controller.updateLayerAdjustments(
              layer.id,
              adjustments.copyWith(contrast: v),
            ),
          ),
          _buildAdjustmentSlider(
            palette: p,
            fieldId: 'saturation',
            label: 'Saturation',
            value: adjustments.saturation.clamp(-1.0, 1.0),
            min: -1.0,
            max: 1.0,
            valueLabel: '${(adjustments.saturation * 100).round()}%',
            enabled: !locked,
            onChanged: (double v) => controller.updateLayerAdjustments(
              layer.id,
              adjustments.copyWith(saturation: v),
            ),
          ),
          _buildAdjustmentSlider(
            palette: p,
            fieldId: 'vibrance',
            label: 'Vibrance',
            value: adjustments.vibrance.clamp(-1.0, 1.0),
            min: -1.0,
            max: 1.0,
            valueLabel: '${(adjustments.vibrance * 100).round()}%',
            enabled: !locked,
            onChanged: (double v) => controller.updateLayerAdjustments(
              layer.id,
              adjustments.copyWith(vibrance: v),
            ),
          ),
          _buildAdjustmentSlider(
            palette: p,
            fieldId: 'warmth',
            label: 'Warmth',
            value: adjustments.warmth.clamp(-1.0, 1.0),
            min: -1.0,
            max: 1.0,
            valueLabel: '${(adjustments.warmth * 100).round()}%',
            enabled: !locked,
            onChanged: (double v) => controller.updateLayerAdjustments(
              layer.id,
              adjustments.copyWith(warmth: v),
            ),
          ),
          _buildAdjustmentSlider(
            palette: p,
            fieldId: 'tint',
            label: 'Tint',
            value: adjustments.tint.clamp(-1.0, 1.0),
            min: -1.0,
            max: 1.0,
            valueLabel: '${(adjustments.tint * 100).round()}%',
            enabled: !locked,
            onChanged: (double v) => controller.updateLayerAdjustments(
              layer.id,
              adjustments.copyWith(tint: v),
            ),
          ),
          _buildAdjustmentSlider(
            palette: p,
            fieldId: 'hue',
            label: 'Hue',
            value: adjustments.hue.clamp(-180.0, 180.0),
            min: -180.0,
            max: 180.0,
            valueLabel: '${adjustments.hue.round()}°',
            enabled: !locked,
            onChanged: (double v) => controller.updateLayerAdjustments(
              layer.id,
              adjustments.copyWith(hue: v),
            ),
          ),
          _buildAdjustmentSlider(
            palette: p,
            fieldId: 'highlights',
            label: 'Highlights',
            value: adjustments.highlights.clamp(-1.0, 1.0),
            min: -1.0,
            max: 1.0,
            valueLabel: '${(adjustments.highlights * 100).round()}%',
            enabled: !locked,
            onChanged: (double v) => controller.updateLayerAdjustments(
              layer.id,
              adjustments.copyWith(highlights: v),
            ),
          ),
          _buildAdjustmentSlider(
            palette: p,
            fieldId: 'shadows',
            label: 'Shadows',
            value: adjustments.shadows.clamp(-1.0, 1.0),
            min: -1.0,
            max: 1.0,
            valueLabel: '${(adjustments.shadows * 100).round()}%',
            enabled: !locked,
            onChanged: (double v) => controller.updateLayerAdjustments(
              layer.id,
              adjustments.copyWith(shadows: v),
            ),
          ),
          _buildAdjustmentSlider(
            palette: p,
            fieldId: 'fade',
            label: 'Fade',
            value: adjustments.fade.clamp(0.0, 1.0),
            min: 0.0,
            max: 1.0,
            valueLabel: '${(adjustments.fade * 100).round()}%',
            enabled: !locked,
            onChanged: (double v) => controller.updateLayerAdjustments(
              layer.id,
              adjustments.copyWith(fade: v),
            ),
          ),
          _buildAdjustmentSlider(
            palette: p,
            fieldId: 'blur',
            label: 'Blur',
            value: adjustments.blur.clamp(0.0, 24.0),
            min: 0.0,
            max: 24.0,
            valueLabel: '${adjustments.blur.toStringAsFixed(1)} px',
            enabled: !locked,
            onChanged: (double v) => controller.updateLayerAdjustments(
              layer.id,
              adjustments.copyWith(blur: v),
            ),
          ),
          _buildAdjustmentSlider(
            palette: p,
            fieldId: 'vignette',
            label: 'Vignette',
            value: adjustments.vignette.clamp(0.0, 1.0),
            min: 0.0,
            max: 1.0,
            valueLabel: '${(adjustments.vignette * 100).round()}%',
            enabled: !locked,
            onChanged: (double v) => controller.updateLayerAdjustments(
              layer.id,
              adjustments.copyWith(vignette: v),
            ),
          ),

          const SizedBox(height: 12),
          const Divider(height: 1),
          const SizedBox(height: 12),

          // DROP SHADOW
          Row(
            children: <Widget>[
              Expanded(child: _sectionTitle(p, 'Drop Shadow')),
              Switch(
                key: const Key('effects-shadow-toggle'),
                value: shadow.enabled,
                onChanged: locked
                    ? null
                    : (bool next) => controller.updateLayerShadow(
                          layer.id,
                          shadow.copyWith(enabled: next),
                        ),
              ),
            ],
          ),
          if (shadow.enabled) ...<Widget>[
            _buildSliderRow(
              palette: p,
              sliderKey: const Key('effects-shadow-opacity-slider'),
              label: 'Shadow Opacity',
              valueLabel: '${(shadow.opacity * 100).round()}%',
              value: shadow.opacity.clamp(0.0, 1.0),
              min: 0.0,
              max: 1.0,
              enabled: !locked,
              onChanged: (double v) => controller.updateLayerShadow(
                layer.id,
                shadow.copyWith(opacity: v),
              ),
            ),
            _buildSliderRow(
              palette: p,
              sliderKey: const Key('effects-shadow-offset-x-slider'),
              label: 'Offset X',
              valueLabel: '${shadow.offsetX.round()} px',
              value: shadow.offsetX.clamp(-60.0, 60.0),
              min: -60.0,
              max: 60.0,
              enabled: !locked,
              onChanged: (double v) => controller.updateLayerShadow(
                layer.id,
                shadow.copyWith(offsetX: v),
              ),
            ),
            _buildSliderRow(
              palette: p,
              sliderKey: const Key('effects-shadow-offset-y-slider'),
              label: 'Offset Y',
              valueLabel: '${shadow.offsetY.round()} px',
              value: shadow.offsetY.clamp(-60.0, 60.0),
              min: -60.0,
              max: 60.0,
              enabled: !locked,
              onChanged: (double v) => controller.updateLayerShadow(
                layer.id,
                shadow.copyWith(offsetY: v),
              ),
            ),
            _buildSliderRow(
              palette: p,
              sliderKey: const Key('effects-shadow-blur-slider'),
              label: 'Shadow Blur',
              valueLabel: '${shadow.blur.round()} px',
              value: shadow.blur.clamp(0.0, 60.0),
              min: 0.0,
              max: 60.0,
              enabled: !locked,
              onChanged: (double v) => controller.updateLayerShadow(
                layer.id,
                shadow.copyWith(blur: v),
              ),
            ),
            const SizedBox(height: 6),
            _subLabel(p, 'Shadow Color'),
            const SizedBox(height: 6),
            _buildColorSwatches(
              palette: p,
              keyPrefix: 'effects-shadow-color',
              selectedColor: shadow.color,
              enabled: !locked,
              onSelect: (Color c) => controller.updateLayerShadow(
                layer.id,
                shadow.copyWith(color: c),
              ),
            ),
          ],

          const SizedBox(height: 12),
          const Divider(height: 1),
          const SizedBox(height: 12),

          // GLOW
          Row(
            children: <Widget>[
              Expanded(child: _sectionTitle(p, 'Glow')),
              Switch(
                key: const Key('effects-glow-toggle'),
                value: glow.enabled,
                onChanged: locked
                    ? null
                    : (bool next) => controller.updateLayerGlow(
                          layer.id,
                          glow.copyWith(enabled: next),
                        ),
              ),
            ],
          ),
          if (glow.enabled) ...<Widget>[
            _buildSliderRow(
              palette: p,
              sliderKey: const Key('effects-glow-opacity-slider'),
              label: 'Glow Opacity',
              valueLabel: '${(glow.opacity * 100).round()}%',
              value: glow.opacity.clamp(0.0, 1.0),
              min: 0.0,
              max: 1.0,
              enabled: !locked,
              onChanged: (double v) => controller.updateLayerGlow(
                layer.id,
                glow.copyWith(opacity: v),
              ),
            ),
            _buildSliderRow(
              palette: p,
              sliderKey: const Key('effects-glow-blur-slider'),
              label: 'Glow Blur',
              valueLabel: '${glow.blur.round()} px',
              value: glow.blur.clamp(0.0, 60.0),
              min: 0.0,
              max: 60.0,
              enabled: !locked,
              onChanged: (double v) => controller.updateLayerGlow(
                layer.id,
                glow.copyWith(blur: v),
              ),
            ),
            _buildSliderRow(
              palette: p,
              sliderKey: const Key('effects-glow-spread-slider'),
              label: 'Glow Spread',
              valueLabel: '${glow.spread.round()} px',
              value: glow.spread.clamp(0.0, 24.0),
              min: 0.0,
              max: 24.0,
              enabled: !locked,
              onChanged: (double v) => controller.updateLayerGlow(
                layer.id,
                glow.copyWith(spread: v),
              ),
            ),
            const SizedBox(height: 6),
            _subLabel(p, 'Glow Color'),
            const SizedBox(height: 6),
            _buildColorSwatches(
              palette: p,
              keyPrefix: 'effects-glow-color',
              selectedColor: glow.color,
              enabled: !locked,
              onSelect: (Color c) => controller.updateLayerGlow(
                layer.id,
                glow.copyWith(color: c),
              ),
            ),
          ],

          const SizedBox(height: 12),
          const Divider(height: 1),
          const SizedBox(height: 12),

          // BLEND MODE
          _sectionTitle(p, 'Blend Mode'),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: LayerBlendMode.values.map((LayerBlendMode mode) {
              final bool selected = effects.blendMode == mode;
              return ChoiceChip(
                key: Key('effects-blend-${mode.name}'),
                label: Text(mode.label),
                selected: selected,
                onSelected: locked
                    ? null
                    : (bool isSelected) {
                        if (isSelected) {
                          controller.setLayerBlendMode(layer.id, mode);
                        }
                      },
              );
            }).toList(),
          ),

          // TEXT EFFECTS (for LayerType.text only)
          if (layer.type == LayerType.text) ...<Widget>[
            const SizedBox(height: 14),
            const Divider(height: 1),
            const SizedBox(height: 14),
            _sectionTitle(p, 'Text Effects'),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: TextEffectStyle.values.map((TextEffectStyle style) {
                final bool selected = textEffect.style == style;
                return ChoiceChip(
                  key: Key('effects-text-${style.name}'),
                  label: Text(style.label),
                  selected: selected,
                  onSelected: locked
                      ? null
                      : (bool isSelected) {
                          if (isSelected) {
                            controller.updateLayerTextEffect(
                              layer.id,
                              textEffect.copyWith(style: style),
                            );
                          }
                        },
                );
              }).toList(),
            ),
            if (textEffect.style != TextEffectStyle.none) ...<Widget>[
              const SizedBox(height: 10),
              if (textEffect.style != TextEffectStyle.curve)
                _buildSliderRow(
                  palette: p,
                  sliderKey: const Key('effects-text-intensity-slider'),
                  label: 'Intensity',
                  valueLabel: '${(textEffect.intensity * 100).round()}%',
                  value: textEffect.intensity.clamp(0.0, 1.0),
                  min: 0.0,
                  max: 1.0,
                  enabled: !locked,
                  onChanged: (double v) => controller.updateLayerTextEffect(
                    layer.id,
                    textEffect.copyWith(intensity: v),
                  ),
                ),
              if (textEffect.style == TextEffectStyle.lift ||
                  textEffect.style == TextEffectStyle.echo)
                _buildSliderRow(
                  palette: p,
                  sliderKey: const Key('effects-text-offset-slider'),
                  label: 'Offset',
                  valueLabel: '${textEffect.offset.round()} px',
                  value: textEffect.offset.clamp(0.0, 30.0),
                  min: 0.0,
                  max: 30.0,
                  enabled: !locked,
                  onChanged: (double v) => controller.updateLayerTextEffect(
                    layer.id,
                    textEffect.copyWith(offset: v),
                  ),
                ),
              if (textEffect.style == TextEffectStyle.hollow ||
                  textEffect.style == TextEffectStyle.outline)
                _buildSliderRow(
                  palette: p,
                  sliderKey: const Key('effects-text-thickness-slider'),
                  label: 'Thickness',
                  valueLabel: '${textEffect.thickness.toStringAsFixed(1)} px',
                  value: textEffect.thickness.clamp(0.5, 12.0),
                  min: 0.5,
                  max: 12.0,
                  enabled: !locked,
                  onChanged: (double v) => controller.updateLayerTextEffect(
                    layer.id,
                    textEffect.copyWith(thickness: v),
                  ),
                ),
              if (textEffect.style == TextEffectStyle.background)
                _buildSliderRow(
                  palette: p,
                  sliderKey: const Key('effects-text-bg-radius-slider'),
                  label: 'Highlight Radius',
                  valueLabel: '${textEffect.backgroundRadius.round()} px',
                  value: textEffect.backgroundRadius.clamp(0.0, 32.0),
                  min: 0.0,
                  max: 32.0,
                  enabled: !locked,
                  onChanged: (double v) => controller.updateLayerTextEffect(
                    layer.id,
                    textEffect.copyWith(backgroundRadius: v),
                  ),
                ),
              if (textEffect.style == TextEffectStyle.curve)
                _buildSliderRow(
                  palette: p,
                  sliderKey: const Key('effects-text-curve-slider'),
                  label: 'Curve Amount',
                  valueLabel: '${(textEffect.curveAmount * 100).round()}%',
                  value: textEffect.curveAmount.clamp(-1.0, 1.0),
                  min: -1.0,
                  max: 1.0,
                  enabled: !locked,
                  onChanged: (double v) => controller.updateLayerTextEffect(
                    layer.id,
                    textEffect.copyWith(curveAmount: v),
                  ),
                ),
              if (textEffect.style != TextEffectStyle.curve) ...<Widget>[
                const SizedBox(height: 6),
                _subLabel(p, 'Effect Color'),
                const SizedBox(height: 6),
                _buildColorSwatches(
                  palette: p,
                  keyPrefix: 'effects-text-color',
                  selectedColor: textEffect.color,
                  enabled: !locked,
                  onSelect: (Color c) => controller.updateLayerTextEffect(
                    layer.id,
                    textEffect.copyWith(color: c),
                  ),
                ),
              ],
              if (textEffect.style == TextEffectStyle.echo ||
                  textEffect.style == TextEffectStyle.neon) ...<Widget>[
                const SizedBox(height: 8),
                _subLabel(p, 'Secondary Color'),
                const SizedBox(height: 6),
                _buildColorSwatches(
                  palette: p,
                  keyPrefix: 'effects-text-secondary-color',
                  selectedColor: textEffect.secondaryColor,
                  enabled: !locked,
                  onSelect: (Color c) => controller.updateLayerTextEffect(
                    layer.id,
                    textEffect.copyWith(secondaryColor: c),
                  ),
                ),
              ],
            ],
          ],

          // SHAPE GRADIENT FILL (for LayerType.shape only)
          if (layer.type == LayerType.shape) ...<Widget>[
            const SizedBox(height: 14),
            const Divider(height: 1),
            const SizedBox(height: 14),
            Row(
              children: <Widget>[
                Expanded(child: _sectionTitle(p, 'Shape Gradient Fill')),
                Switch(
                  key: const Key('effects-shape-gradient-toggle'),
                  value: shapeGradient.enabled,
                  onChanged: locked
                      ? null
                      : (bool next) => controller.updateLayerShapeGradient(
                            layer.id,
                            shapeGradient.copyWith(enabled: next),
                          ),
                ),
              ],
            ),
            if (shapeGradient.enabled) ...<Widget>[
              const SizedBox(height: 6),
              _subLabel(p, 'Start Color'),
              const SizedBox(height: 6),
              _buildColorSwatches(
                palette: p,
                keyPrefix: 'effects-shape-gradient-start',
                selectedColor: shapeGradient.startColor,
                enabled: !locked,
                onSelect: (Color c) => controller.updateLayerShapeGradient(
                  layer.id,
                  shapeGradient.copyWith(startColor: c),
                ),
              ),
              const SizedBox(height: 8),
              _subLabel(p, 'End Color'),
              const SizedBox(height: 6),
              _buildColorSwatches(
                palette: p,
                keyPrefix: 'effects-shape-gradient-end',
                selectedColor: shapeGradient.endColor,
                enabled: !locked,
                onSelect: (Color c) => controller.updateLayerShapeGradient(
                  layer.id,
                  shapeGradient.copyWith(endColor: c),
                ),
              ),
              const SizedBox(height: 8),
              _buildSliderRow(
                palette: p,
                sliderKey: const Key('effects-shape-gradient-angle-slider'),
                label: 'Angle',
                valueLabel: '${shapeGradient.angleDegrees.round()}°',
                value: shapeGradient.angleDegrees.clamp(0.0, 360.0),
                min: 0.0,
                max: 360.0,
                enabled: !locked,
                onChanged: (double v) => controller.updateLayerShapeGradient(
                  layer.id,
                  shapeGradient.copyWith(angleDegrees: v),
                ),
              ),
            ],
          ],
        ],
      ),
    );
  }

  ButtonStyle _compactButtonStyle() {
    return OutlinedButton.styleFrom(
      minimumSize: const Size(PeelTheme.minTouchTarget, PeelTheme.minTouchTarget),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      textStyle: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
    );
  }

  Widget _sectionTitle(PeelPalette p, String text) {
    return Text(
      text,
      style: TextStyle(
        color: p.primaryInk,
        fontSize: 14,
        fontWeight: FontWeight.w800,
      ),
    );
  }

  Widget _subLabel(PeelPalette p, String text) {
    return Text(
      text,
      style: TextStyle(
        color: p.secondaryInk,
        fontSize: 12,
        fontWeight: FontWeight.w700,
      ),
    );
  }

  Widget _buildAdjustmentSlider({
    required PeelPalette palette,
    required String fieldId,
    required String label,
    required double value,
    required double min,
    required double max,
    required String valueLabel,
    required bool enabled,
    required ValueChanged<double> onChanged,
  }) {
    final bool canReset = enabled && value != 0.0;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                '$label: $valueLabel',
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: palette.primaryInk,
                  fontSize: 12,
                  fontWeight: FontWeight.w700,
                ),
              ),
            ),
            IconButton(
              key: Key('effects-adj-$fieldId-reset'),
              tooltip: 'Reset $label',
              padding: EdgeInsets.zero,
              visualDensity: VisualDensity.compact,
              constraints: const BoxConstraints(
                minWidth: PeelTheme.minTouchTarget,
                minHeight: PeelTheme.minTouchTarget,
              ),
              onPressed: canReset ? () => onChanged(0.0) : null,
              icon: const Icon(Icons.refresh, size: 16),
            ),
          ],
        ),
        Slider(
          key: Key('effects-adj-$fieldId-slider'),
          value: value,
          min: min,
          max: max,
          activeColor: palette.studioIndigo,
          inactiveColor: palette.borderStrong,
          onChangeStart: enabled
              ? (_) => controller.beginTransformGesture()
              : null,
          onChangeEnd: enabled
              ? (_) => controller.endTransformGesture()
              : null,
          onChanged: enabled ? onChanged : null,
        ),
      ],
    );
  }

  Widget _buildSliderRow({
    required PeelPalette palette,
    required Key sliderKey,
    required String label,
    required String valueLabel,
    required double value,
    required double min,
    required double max,
    required bool enabled,
    required ValueChanged<double> onChanged,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text(
          '$label: $valueLabel',
          overflow: TextOverflow.ellipsis,
          style: TextStyle(
            color: palette.primaryInk,
            fontSize: 12,
            fontWeight: FontWeight.w700,
          ),
        ),
        Slider(
          key: sliderKey,
          value: value,
          min: min,
          max: max,
          activeColor: palette.studioIndigo,
          inactiveColor: palette.borderStrong,
          onChangeStart: enabled
              ? (_) => controller.beginTransformGesture()
              : null,
          onChangeEnd: enabled
              ? (_) => controller.endTransformGesture()
              : null,
          onChanged: enabled ? onChanged : null,
        ),
      ],
    );
  }

  Widget _buildColorSwatches({
    required PeelPalette palette,
    required String keyPrefix,
    required Color selectedColor,
    required bool enabled,
    required ValueChanged<Color> onSelect,
  }) {
    return Wrap(
      spacing: 4,
      runSpacing: 4,
      children: PeelColors.studioPalette.map((Color swatch) {
        final bool active = swatch.toARGB32() == selectedColor.toARGB32();
        final String hex = colorToHex(swatch);
        return Semantics(
          button: true,
          selected: active,
          enabled: enabled,
          label: 'Select color $hex',
          child: InkWell(
            key: Key('$keyPrefix-$hex'),
            onTap: enabled ? () => onSelect(swatch) : null,
            borderRadius: BorderRadius.circular(999),
            child: SizedBox(
              width: PeelTheme.minTouchTarget,
              height: PeelTheme.minTouchTarget,
              child: Center(
                child: Container(
                  width: 32,
                  height: 32,
                  decoration: BoxDecoration(
                    color: swatch,
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: active
                          ? palette.studioIndigo
                          : palette.borderStrong,
                      width: active ? 3 : 1.5,
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      }).toList(),
    );
  }
}
