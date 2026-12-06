import 'dart:ui' show ImageFilter;

import 'package:flutter/material.dart';

import '../theme/privio_colors.dart';

/// A pane of dark glass: what is behind it shows through, blurred, under a
/// tint and a hair of light along its edge.
///
/// Used for what floats over content — the tab bar, the bar a chat is written
/// in — so that a list scrolling beneath is still felt to be there. The tint
/// is dark enough that text on the pane keeps its contrast whatever passes
/// under it: over pure white, the worst there is, both the white of a chosen
/// label and the grey of the others still measure above 4.5:1.
/// `premium_look_test.dart` holds it to that — a more see-through pane looks
/// better in a screenshot and cannot be read over a photograph.
class Glass extends StatelessWidget {
  const Glass({
    required this.child,
    super.key,
    this.radius = BorderRadius.zero,
    this.border = true,
  });

  final Widget child;
  final BorderRadius radius;

  /// The light edge all the way round. Off for a bar that spans the screen,
  /// which draws its own single line instead.
  final bool border;

  /// How much of the pane is its own colour rather than what is behind it.
  static const double opacity = 0.86;

  /// The pane's own colour.
  static const Color tint = PrivioColors.surfaceRaised;

  /// The light edge.
  static const Color edge = Color(0x1AFFFFFF);

  @override
  Widget build(BuildContext context) => ClipRRect(
        borderRadius: radius,
        child: BackdropFilter(
          filter: ImageFilter.blur(sigmaX: 24, sigmaY: 24),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: tint.withValues(alpha: opacity),
              borderRadius: radius,
              border: border ? Border.all(color: edge) : null,
            ),
            child: child,
          ),
        ),
      );
}

/// How much of the bottom of the screen is taken by something floating over
/// it — the tab bar — rather than by the device itself.
///
/// The shell runs its tabs on under the bar and tells them so through the
/// bottom padding; a list reads that by itself, and anything a screen pins to
/// its own bottom edge has to ask. Zero wherever nothing floats.
double floatingBarHeight(BuildContext context) {
  final media = MediaQuery.of(context);
  final over = media.padding.bottom - media.viewPadding.bottom;
  return over > 0 ? over : 0;
}
