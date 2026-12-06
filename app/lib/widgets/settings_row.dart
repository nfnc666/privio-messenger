import 'package:flutter/material.dart';

import '../theme/accent.dart';
import '../theme/privio_colors.dart';

/// One row inside a [SettingsSection]: icon, label, optional value, chevron.
class SettingsRow extends StatelessWidget {
  const SettingsRow({
    required this.label,
    super.key,
    this.icon,
    this.value,
    this.onTap,
    this.trailing,
    this.destructive = false,
    this.iconTint,
    this.subtitle,
    this.enabled = true,
  });

  final String label;
  final IconData? icon;

  /// When set, the icon's tile is filled with this colour and the icon is
  /// white. The channel screens use it; every other row's tile is a quiet
  /// shade of the accent.
  final Color? iconTint;

  /// A second line under the label, for a row whose meaning needs one.
  final String? subtitle;

  /// A row that is shown but cannot be used — a permission somebody lacks,
  /// rather than a row hidden so they cannot tell it exists.
  final bool enabled;
  final String? value;
  final VoidCallback? onTap;
  final Widget? trailing;

  /// Destructive rows drop the icon and colour the label, as in the mockups.
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colour = destructive
        ? PrivioColors.danger
        : enabled
            ? PrivioColors.textPrimary
            : PrivioColors.textTertiary;

    return InkWell(
      onTap: enabled ? onTap : null,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: PrivioSpacing.lg,
          vertical: PrivioSpacing.md + 2,
        ),
        child: Row(
          children: [
            if (icon != null && !destructive) ...[
              if (iconTint != null)
                Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: iconTint,
                    borderRadius: BorderRadius.circular(PrivioSpacing.sm),
                  ),
                  child: Icon(icon, size: 18, color: Colors.white),
                )
              else
                // Every other row's icon sits on a quiet tile of the chosen
                // accent. Loose grey icons down a long list read as one grey
                // column; a tile per row gives the eye something to land on
                // while it looks for the one it wants.
                Container(
                  width: 30,
                  height: 30,
                  decoration: BoxDecoration(
                    color: enabled ? context.accents.surface : PrivioColors.surfaceHigh,
                    borderRadius: BorderRadius.circular(PrivioSpacing.sm),
                  ),
                  child: Icon(
                    icon,
                    size: 18,
                    color: enabled ? context.accents.accent : PrivioColors.textTertiary,
                  ),
                ),
              const SizedBox(width: PrivioSpacing.md),
            ],
            Expanded(
              // The label before the value: three parts to its two. At equal
              // halves, "Telefonnummer hinzufügen" beside "Keine Nummer
              // verknüpft" broke into "Telefonnumm" and "er" at large text.
              flex: 3,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    label,
                    style: theme.textTheme.bodyMedium?.copyWith(color: colour),
                  ),
                  if (subtitle != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        subtitle!,
                        style: theme.textTheme.bodySmall
                            ?.copyWith(color: PrivioColors.textTertiary),
                      ),
                    ),
                ],
              ),
            ),
            if (value != null)
              // Two fifths of the row. Unbounded, a long value took the whole
              // width and pressed the label into a column one letter wide — a
              // channel description did exactly that on a phone with large
              // text. And all of the two fifths, not up to them: a short value
              // in a loose box left the rest of its share empty after the
              // chevron, so a row with a value had its chevron further left
              // than the row above it without one.
              Expanded(
                flex: 2,
                child: Padding(
                  padding: const EdgeInsets.only(left: PrivioSpacing.sm),
                  child: Text(
                    value!,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.end,
                    style: theme.textTheme.bodySmall?.copyWith(color: PrivioColors.textSecondary),
                  ),
                ),
              ),
            if (trailing != null) trailing!,
            if (trailing == null && onTap != null && !destructive && enabled)
              const Padding(
                padding: EdgeInsets.only(left: PrivioSpacing.sm),
                child: Icon(Icons.chevron_right_rounded, size: 20, color: PrivioColors.textTertiary),
              ),
          ],
        ),
      ),
    );
  }
}

/// A grouped card of [SettingsRow]s with hairline separators.
class SettingsSection extends StatelessWidget {
  const SettingsSection({required this.children, super.key, this.caption});

  final List<Widget> children;
  final String? caption;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (caption != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              PrivioSpacing.lg,
              PrivioSpacing.xl,
              PrivioSpacing.lg,
              PrivioSpacing.sm,
            ),
            child: Text(
              caption!.toUpperCase(),
              style: Theme.of(context).textTheme.labelSmall?.copyWith(letterSpacing: 0.8),
            ),
          ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: PrivioSpacing.gutter),
          // A Material rather than a coloured box: a row's tap ripple is
          // painted on the nearest Material, and under a coloured box it was
          // painted behind the box — every row in every section gave no
          // feedback at all when tapped.
          child: Material(
            color: PrivioColors.surface,
            // A hair of light round the card: on true black a panel one shade
            // up has no edge to speak of, and the line is what makes it one.
            shape: const RoundedRectangleBorder(
              borderRadius: BorderRadius.all(PrivioRadius.card),
              side: BorderSide(color: PrivioColors.cardEdge),
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              children: [
                for (var i = 0; i < children.length; i++) ...[
                  if (i > 0) const Divider(indent: PrivioSpacing.lg),
                  children[i],
                ],
              ],
            ),
          ),
        ),
      ],
    );
  }
}
