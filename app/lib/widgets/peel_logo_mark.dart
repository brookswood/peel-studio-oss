import 'package:flutter/material.dart';

import '../theme/peel_theme.dart';

/// CustomPainter rendering the exact approved Peel Studio geometric peeled-layer mark
/// (Studio Indigo back card, Studio Surface middle card, Peel Gold front card with peeled flap).
class PeelLogoMark extends StatelessWidget {
  const PeelLogoMark({
    super.key,
    this.size = 40.0,
  });

  final double size;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: 'Peel Studio logo',
      image: true,
      child: SizedBox(
        width: size,
        height: size,
        child: CustomPaint(
          painter: _PeelLogoMarkPainter(),
        ),
      ),
    );
  }
}

class _PeelLogoMarkPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final double scale = size.width / 128.0;
    canvas.save();
    canvas.scale(scale, scale);

    final Paint strokePaint = Paint()
      ..color = PeelColors.primaryInk
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4.0
      ..strokeJoin = StrokeJoin.round;

    // 1. Back layer: Studio Indigo
    final RRect backRect = RRect.fromRectAndRadius(
      const Rect.fromLTWH(14, 36, 74, 74),
      const Radius.circular(16),
    );
    canvas.drawRRect(
      backRect,
      Paint()..color = PeelColors.studioIndigo,
    );
    canvas.drawRRect(backRect, strokePaint);

    // 2. Middle layer: Studio Surface
    final RRect midRect = RRect.fromRectAndRadius(
      const Rect.fromLTWH(27, 25, 74, 74),
      const Radius.circular(16),
    );
    canvas.drawRRect(
      midRect,
      Paint()..color = PeelColors.studioSurface,
    );
    canvas.drawRRect(midRect, strokePaint);

    // 3. Front layer: Peel Gold with peeled top-right corner
    final Path frontPath = Path()
      ..moveTo(56, 14)
      ..lineTo(86, 14)
      ..lineTo(114, 42)
      ..lineTo(114, 72)
      ..arcToPoint(
        const Offset(98, 88),
        radius: const Radius.circular(16),
      )
      ..lineTo(56, 88)
      ..arcToPoint(
        const Offset(40, 72),
        radius: const Radius.circular(16),
      )
      ..lineTo(40, 30)
      ..arcToPoint(
        const Offset(56, 14),
        radius: const Radius.circular(16),
      )
      ..close();

    canvas.drawPath(frontPath, Paint()..color = PeelColors.peelGold);
    canvas.drawPath(frontPath, strokePaint);

    // 4. Peeled corner flap
    final Path flapPath = Path()
      ..moveTo(86, 14)
      ..lineTo(86, 32)
      ..quadraticBezierTo(86, 42, 96, 42)
      ..lineTo(114, 42)
      ..close();

    canvas.drawPath(flapPath, Paint()..color = PeelColors.studioSurface);
    canvas.drawPath(flapPath, strokePaint);

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

class PeelWordmark extends StatelessWidget {
  const PeelWordmark({
    super.key,
    this.markSize = 32.0,
    this.fontSize = 18.0,
  });

  final double markSize;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final PeelPalette p = context.peel;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        PeelLogoMark(size: markSize),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            'Peel Studio',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              color: p.primaryInk,
              fontSize: fontSize,
              fontWeight: FontWeight.w800,
              letterSpacing: -0.4,
            ),
          ),
        ),
      ],
    );
  }
}
