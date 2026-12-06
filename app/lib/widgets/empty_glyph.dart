import 'package:flutter/material.dart';

import '../theme/accent.dart';

/// The picture over an empty list: its icon, in a disc lit in the accent.
///
/// A grey icon on black is the look of something broken or still loading. An
/// empty list is neither — it is a place where something will be — and the
/// light is what says so.
class EmptyGlyph extends StatelessWidget {
  const EmptyGlyph(this.icon, {super.key});

  final IconData icon;

  /// How wide the disc is.
  static const double size = 76;

  @override
  Widget build(BuildContext context) {
    final accents = context.accents;
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [accents.dim, accents.surface],
        ),
        border: Border.all(color: accents.accent.withValues(alpha: 0.3)),
        boxShadow: [
          BoxShadow(color: accents.accent.withValues(alpha: 0.22), blurRadius: 32),
        ],
      ),
      child: Icon(icon, size: 34, color: accents.accent),
    );
  }
}
