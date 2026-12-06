import 'package:flutter/material.dart';

import '../theme/accent.dart';
import '../theme/privio_colors.dart';

/// A role, as a small label beside a name: "Admin".
///
/// Beside the name rather than in the line under it. As "@bruno · Admin" the
/// role was the tail of a grey sentence, and finding who runs a group meant
/// reading every line of the list to its end.
class RoleBadge extends StatelessWidget {
  const RoleBadge(this.label, {super.key});

  final String label;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: PrivioSpacing.sm, vertical: 2),
        decoration: BoxDecoration(
          color: context.accents.surface,
          borderRadius: const BorderRadius.all(PrivioRadius.pill),
        ),
        child: Text(
          label,
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: context.accents.accent,
                fontWeight: FontWeight.w600,
              ),
        ),
      );
}
