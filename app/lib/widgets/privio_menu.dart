import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../l10n/app_localizations.dart';
import '../screens/settings_screen.dart';
import '../theme/accent.dart';
import '../theme/privio_colors.dart';
import 'ambient.dart';
import 'avatar.dart';

/// Lets a screen inside the shell open the shell's menu.
///
/// Each place in the app is a screen with a bar of its own, and the menu
/// belongs to the shell around them; this is how the button in one reaches
/// the drawer of the other. Absent where a screen was opened from somewhere
/// else — the contact list reached from a chat has a back arrow instead.
class MenuScope extends InheritedWidget {
  const MenuScope({required this.open, required super.child, super.key});

  final VoidCallback open;

  static MenuScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MenuScope>();

  @override
  bool updateShouldNotify(MenuScope oldWidget) => false;
}

/// The three lines at the top left of each place in the app.
///
/// Null outside the shell, so it can be handed straight to `AppBar.leading`
/// and leave room for whatever a pushed screen would otherwise show there.
class MenuButton extends StatelessWidget {
  const MenuButton._(this._open);

  final VoidCallback _open;

  static Widget? maybeOf(BuildContext context) {
    final scope = MenuScope.maybeOf(context);
    return scope == null ? null : MenuButton._(scope.open);
  }

  @override
  Widget build(BuildContext context) => IconButton(
        key: const Key('menu-open'),
        onPressed: _open,
        icon: const Icon(Icons.menu_rounded),
        tooltip: MaterialLocalizations.of(context).openAppDrawerTooltip,
      );
}

/// One place the menu leads to.
class MenuEntry {
  const MenuEntry({required this.label, required this.icon, required this.activeIcon});

  final String label;
  final IconData icon;
  final IconData activeIcon;
}

/// The menu: who is signed in at the top, then everywhere there is to go.
///
/// One list rather than a row of tabs. A row of tabs holds five things and
/// then has to start hiding the sixth; a list holds as many as there are, in
/// words, and puts the account they all belong to above them — which is where
/// somebody looks to check whose phone they are holding.
class PrivioMenu extends StatelessWidget {
  const PrivioMenu({
    required this.entries,
    required this.selected,
    required this.onSelect,
    required this.onProfile,
    required this.profileSelected,
    super.key,
  });

  final List<MenuEntry> entries;

  /// Which entry is showing, or -1 while the profile is.
  final int selected;
  final ValueChanged<int> onSelect;
  final VoidCallback onProfile;
  final bool profileSelected;

  @override
  Widget build(BuildContext context) {
    final state = PrivioScope.of(context);
    final text = AppText.of(context);
    final theme = Theme.of(context);
    final accents = context.accents;
    final username = state.names.username ?? state.username ?? '';
    final label = state.names.label.isEmpty ? username : state.names.label;

    return Drawer(
      backgroundColor: PrivioColors.background,
      shape: const RoundedRectangleBorder(),
      child: Stack(
        children: [
          const Positioned.fill(child: IgnorePointer(child: AmbientGlow(strength: 0.14))),
          SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Whose this is. Tapping it opens the account itself.
                InkWell(
                  key: const Key('menu-profile'),
                  onTap: onProfile,
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(
                      PrivioSpacing.xl,
                      PrivioSpacing.xl,
                      PrivioSpacing.lg,
                      PrivioSpacing.xl,
                    ),
                    child: Row(
                      children: [
                        PrivioAvatar(
                          label: label.isEmpty ? '?' : label,
                          size: 56,
                          seed: (state.accountId ?? username).hashCode.abs(),
                          imageBytes: state.conversations.ownAvatar,
                        ),
                        const SizedBox(width: PrivioSpacing.lg),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                label,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: theme.textTheme.titleMedium,
                              ),
                              const SizedBox(height: 2),
                              // The part that cannot be forged, always shown.
                              if (username.isNotEmpty)
                                Text(
                                  '@$username',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: profileSelected
                                        ? accents.accent
                                        : PrivioColors.textSecondary,
                                  ),
                                ),
                            ],
                          ),
                        ),
                        const Icon(Icons.chevron_right_rounded, color: PrivioColors.textTertiary),
                      ],
                    ),
                  ),
                ),
                const Divider(height: 1, color: PrivioColors.border),
                const SizedBox(height: PrivioSpacing.sm),
                Expanded(
                  child: ListView(
                    padding: EdgeInsets.zero,
                    children: [
                      for (var i = 0; i < entries.length; i++)
                        _MenuRow(
                          key: Key('menu-entry-$i'),
                          label: entries[i].label,
                          icon: i == selected ? entries[i].activeIcon : entries[i].icon,
                          selected: i == selected,
                          onTap: () => onSelect(i),
                          // How much is waiting, on the row it is waiting in.
                          trailing: i == 0
                              ? ListenableBuilder(
                                  listenable: state.conversations,
                                  builder: (context, _) => _Count(
                                    state.conversations.chats
                                        .fold<int>(0, (sum, chat) => sum + chat.unreadCount),
                                  ),
                                )
                              : null,
                        ),
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: PrivioSpacing.sm),
                        child: Divider(height: 1, color: PrivioColors.border),
                      ),
                      _MenuRow(
                        key: const Key('menu-settings'),
                        label: text.settingsTitle,
                        icon: Icons.settings_outlined,
                        selected: false,
                        onTap: () {
                          Navigator.of(context).pop();
                          Navigator.of(context).push(
                            MaterialPageRoute<void>(builder: (_) => const SettingsScreen()),
                          );
                        },
                      ),
                      // Only where there is a lock to put on. One tap and the
                      // code is asked for again — for handing the phone to
                      // somebody, or putting it down somewhere.
                      if (state.screenLockSet)
                        _MenuRow(
                          key: const Key('menu-lock'),
                          label: text.menuLockNow,
                          icon: Icons.lock_outline_rounded,
                          selected: false,
                          onTap: () {
                            Navigator.of(context).pop();
                            state.lock();
                          },
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _MenuRow extends StatelessWidget {
  const _MenuRow({
    required this.label,
    required this.icon,
    required this.selected,
    required this.onTap,
    super.key,
    this.trailing,
  });

  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback onTap;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final accents = context.accents;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: PrivioSpacing.md, vertical: 2),
      child: Material(
        color: selected ? accents.accent.withValues(alpha: 0.14) : Colors.transparent,
        borderRadius: const BorderRadius.all(PrivioRadius.card),
        child: InkWell(
          borderRadius: const BorderRadius.all(PrivioRadius.card),
          onTap: onTap,
          child: Semantics(
            selected: selected,
            button: true,
            child: Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: PrivioSpacing.lg,
                vertical: PrivioSpacing.md + 2,
              ),
              child: Row(
                children: [
                  Icon(icon, size: 24, color: selected ? accents.accent : PrivioColors.textSecondary),
                  const SizedBox(width: PrivioSpacing.lg),
                  Expanded(
                    child: Text(
                      label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodyLarge?.copyWith(
                            fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
                            color: selected ? accents.accent : PrivioColors.textPrimary,
                          ),
                    ),
                  ),
                  if (trailing != null) trailing!,
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// How many messages are waiting. Nothing at all when nothing is.
class _Count extends StatelessWidget {
  const _Count(this.count);

  final int count;

  @override
  Widget build(BuildContext context) {
    if (count <= 0) return const SizedBox.shrink();
    return Container(
      constraints: const BoxConstraints(minWidth: 22),
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: context.accents.accent,
        borderRadius: const BorderRadius.all(PrivioRadius.pill),
      ),
      child: Text(
        count > 99 ? '99+' : '$count',
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 12,
          height: 16 / 12,
          fontWeight: FontWeight.w700,
          color: context.accents.onAccent,
        ),
      ),
    );
  }
}
