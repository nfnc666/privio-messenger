import 'package:flutter/material.dart';

import '../theme/accent.dart';
import '../theme/motion.dart';
import '../theme/privio_colors.dart';

/// A soft light in the accent colour, falling from one corner.
///
/// Black is the brand and stays the background. What this adds is the sense
/// that the black is a place: a few percent of the account's own colour near
/// the top, gone by a third of the way down. It is drawn *over* content where
/// it is used behind a title, so [strength] is kept low enough that white text
/// under it is still white — `ambient_test.dart` holds the brightest point to
/// under a tenth of the accent.
class AmbientGlow extends StatelessWidget {
  const AmbientGlow({
    super.key,
    this.alignment = const Alignment(-1, -1.15),
    this.strength = 0.09,
    this.radius = 0.9,
  });

  /// Where the light comes from.
  final Alignment alignment;

  /// How much of the accent the brightest point is, from 0 to 1.
  final double strength;

  /// How far it reaches, as a fraction of the shorter side.
  final double radius;

  @override
  Widget build(BuildContext context) {
    final accent = context.accents.accent;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: RadialGradient(
          center: alignment,
          radius: radius,
          colors: [
            accent.withValues(alpha: strength),
            accent.withValues(alpha: strength * 0.35),
            accent.withValues(alpha: 0),
          ],
          stops: const [0, 0.5, 1],
        ),
      ),
      child: const SizedBox.expand(),
    );
  }
}

/// The first screen's own light: three of them, the brightest behind the
/// mark, coming up once as the screen arrives.
///
/// Once, and then still. A light that drifts for as long as the screen is
/// open looks alive in a demo and is a GPU kept awake on a phone; and a
/// screen that never settles is one a test, or a person who asked for less
/// motion, can never be done with. Coming up is a fade, which is what
/// "reduce motion" keeps.
class Aurora extends StatelessWidget {
  const Aurora({super.key});

  /// How much of the accent the light behind the mark is.
  static const double peak = 0.24;

  @override
  Widget build(BuildContext context) {
    final accent = context.accents.accent;
    Widget light(Alignment from, double strength, double reach) => DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              center: from,
              radius: reach,
              colors: [
                accent.withValues(alpha: strength),
                accent.withValues(alpha: strength * 0.3),
                accent.withValues(alpha: 0),
              ],
              stops: const [0, 0.45, 1],
            ),
          ),
          child: const SizedBox.expand(),
        );
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: 1),
      duration: PrivioMotion.gentle * 2,
      curve: PrivioMotion.enter,
      builder: (context, shown, child) => Opacity(opacity: shown, child: child),
      child: Stack(
        fit: StackFit.expand,
        children: [
          light(const Alignment(0, -0.62), peak, 0.85),
          light(const Alignment(-1.2, 0.5), 0.10, 0.8),
          light(const Alignment(1.25, 1.1), 0.12, 0.9),
        ],
      ),
    );
  }
}

/// What a conversation is written on.
///
/// Two lights in the account's accent — one from the top, where the other
/// person's name is, one from the bottom, where yours are written — and over
/// them a drawing: locks, keys, shields, speech bubbles and fingerprints in
/// thin lines, the kind of pattern WhatsApp and Telegram put behind a chat,
/// about what this app is for.
///
/// The drawing is one bundled file, white on black, made for Privio (see
/// `assets/wallpaper/README.md`). White on black is what lets it take any of
/// the eight accents: it is multiplied by the accent as it is drawn, so the
/// lines are the accent and the black stays black. Nothing is fetched.
///
/// Everything here is quieter than the quietest bubble. The drawing is shown
/// at a tenth of its strength, and the test holds it there: a wallpaper that
/// can be read is a wallpaper competing with the messages.
class ChatWallpaper extends StatelessWidget {
  const ChatWallpaper({required this.child, super.key});

  final Widget child;

  /// The drawing.
  static const String pattern = 'assets/wallpaper/privio-doodle.png';

  /// How much of the drawing shows.
  static const double patternOpacity = 0.1;

  @override
  Widget build(BuildContext context) {
    final accent = context.accents.accent;
    return Stack(
      fit: StackFit.passthrough,
      children: [
        Positioned.fill(
          child: RepaintBoundary(
            child: CustomPaint(painter: _WallpaperPainter(accent)),
          ),
        ),
        Positioned.fill(
          child: IgnorePointer(
            child: Opacity(
              opacity: patternOpacity,
              child: Image.asset(
                pattern,
                fit: BoxFit.cover,
                color: accent,
                colorBlendMode: BlendMode.modulate,
                excludeFromSemantics: true,
                // A drawing that will not load leaves the lights, which is a
                // wallpaper too; it must never be a reason a chat shows an error.
                errorBuilder: (_, __, ___) => const SizedBox.shrink(),
              ),
            ),
          ),
        ),
        child,
      ],
    );
  }
}

class _WallpaperPainter extends CustomPainter {
  const _WallpaperPainter(this.accent);

  final Color accent;

  @override
  void paint(Canvas canvas, Size size) {
    final area = Offset.zero & size;
    canvas.drawRect(area, Paint()..color = PrivioColors.background);

    void light(Alignment from, double strength, double reach) {
      canvas.drawRect(
        area,
        Paint()
          ..shader = RadialGradient(
            center: from,
            radius: reach,
            colors: [accent.withValues(alpha: strength), accent.withValues(alpha: 0)],
          ).createShader(area),
      );
    }

    light(const Alignment(-0.9, -1.1), 0.13, 1.1);
    light(const Alignment(1.1, 1.05), 0.10, 0.95);
  }

  @override
  bool shouldRepaint(_WallpaperPainter old) => old.accent != accent;
}
