import 'package:flutter/material.dart';

import '../theme/privio_colors.dart';

/// The name of one of the five tabs, at the top of it.
///
/// Larger and heavier than the title of a page that was opened from somewhere:
/// these are the places the app is made of, and the size is what says a
/// screen is one of them rather than a step into one. Scales down rather than
/// being cut off when the actions beside it leave it little room.
class LargeTitle extends StatelessWidget {
  const LargeTitle(this.text, {super.key});

  final String text;

  static const TextStyle style = TextStyle(
    fontSize: 28,
    height: 34 / 28,
    fontWeight: FontWeight.w700,
    color: PrivioColors.textPrimary,
  );

  @override
  Widget build(BuildContext context) => FittedBox(
        fit: BoxFit.scaleDown,
        alignment: AlignmentDirectional.centerStart,
        child: Text(text, maxLines: 1, style: style),
      );
}
