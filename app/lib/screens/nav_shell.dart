import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/accent.dart';
import '../theme/motion.dart';
import '../theme/privio_colors.dart';
import 'account_screen.dart';
import 'calls_screen.dart';
import 'channels_screen.dart';
import 'chats_screen.dart';
import 'contacts_screen.dart';
import '../core/app_state.dart';
import '../l10n/app_localizations.dart';
import '../widgets/ambient.dart';
import '../widgets/glass.dart';

/// One destination in the bottom bar.
class NavDestination {
  const NavDestination({
    required this.label,
    required this.icon,
    required this.activeIcon,
    required this.builder,
  });

  /// Read from the translations rather than stored, because a static list
  /// built once at start-up would keep whichever language was in force then.
  final String Function(AppText) label;
  final IconData icon;
  final IconData activeIcon;
  final WidgetBuilder builder;
}

/// The tabbed shell.
///
/// The five tabs from the brief. The destinations are data, so shipping a new
/// tab is one entry here rather than a rewrite. Screens keep their state across
/// tab switches via [IndexedStack].
class NavShell extends StatefulWidget {
  const NavShell({super.key});

  static final List<NavDestination> destinations = [
    NavDestination(
      label: (text) => text.navChats,
      icon: Icons.chat_bubble_outline_rounded,
      activeIcon: Icons.chat_bubble_rounded,
      builder: (_) => const ChatsScreen(),
    ),
    NavDestination(
      label: (text) => text.navChannels,
      icon: Icons.campaign_outlined,
      activeIcon: Icons.campaign_rounded,
      builder: (_) => const ChannelsScreen(),
    ),
    NavDestination(
      label: (text) => text.navCalls,
      icon: Icons.call_outlined,
      activeIcon: Icons.call_rounded,
      builder: (_) => const CallsScreen(),
    ),
    NavDestination(
      label: (text) => text.navContacts,
      icon: Icons.people_outline_rounded,
      activeIcon: Icons.people_rounded,
      builder: (_) => const ContactsScreen(),
    ),
    NavDestination(
      label: (text) => text.navAccount,
      icon: Icons.person_outline_rounded,
      activeIcon: Icons.person_rounded,
      builder: (_) => const AccountScreen(),
    ),
  ];

  @override
  State<NavShell> createState() => _NavShellState();
}

class _NavShellState extends State<NavShell> with SingleTickerProviderStateMixin {
  int _index = 0;

  /// A tab arrives by fading up from the black behind it as it rises into
  /// place. A cut between two lists that look alike reads as nothing having
  /// happened.
  late final AnimationController _arrive = AnimationController(
    vsync: this,
    duration: PrivioMotion.standard,
    value: 1,
  );
  late final CurvedAnimation _arriving = CurvedAnimation(
    parent: _arrive,
    curve: PrivioMotion.enter,
  );

  @override
  void dispose() {
    _arriving.dispose();
    _arrive.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final destinations = NavShell.destinations;
    final text = AppText.of(context);

    return Scaffold(
      body: FadeTransition(
        opacity: _arriving,
        child: AnimatedBuilder(
          animation: _arriving,
          builder: (context, child) => Transform.translate(
            // With motion reduced the fade stays and the rise goes.
            offset: Offset(
              0,
              PrivioMotion.reduced(context) ? 0 : (1 - _arriving.value) * PrivioMotion.rise,
            ),
            child: child,
          ),
          child: Stack(
            fit: StackFit.expand,
            children: [
              IndexedStack(
                index: _index,
                children: [for (final destination in destinations) destination.builder(context)],
              ),
              // Light from the corner the titles sit in, in the account's own
              // colour: the difference between a black screen and a dark room.
              // Painted over the tabs and touched by nothing — it adds a few
              // percent of colour and cannot hide or catch anything.
              const IgnorePointer(child: AmbientGlow()),
            ],
          ),
        ),
      ),
      // The lists run on under the bar, which floats over them as a pane of
      // glass; the scaffold tells each of them how much room it takes, so the
      // last row can still be scrolled clear of it.
      extendBody: true,
      bottomNavigationBar: PrivioNavBar(
        index: _index,
        labels: [for (final destination in destinations) destination.label(text)],
        icons: [for (final destination in destinations) destination.icon],
        activeIcons: [for (final destination in destinations) destination.activeIcon],
        unread: ListenableBuilder(
          listenable: PrivioScope.of(context).conversations,
          builder: (context, _) => _UnreadDot(
            count: PrivioScope.of(context)
                .conversations
                .chats
                .fold<int>(0, (sum, chat) => sum + chat.unreadCount),
          ),
        ),
        onTap: (index) {
          if (index != _index) {
            _arrive.duration =
                PrivioMotion.reduced(context) ? PrivioMotion.quick : PrivioMotion.standard;
            _arrive.forward(from: 0);
            // A tick under the thumb: the bar is glass, and glass should feel
            // like something was touched.
            unawaited(HapticFeedback.selectionClick());
          }
          setState(() => _index = index);
          // Told rather than inferred, so a screen the stack is keeping
          // alive can refresh what it read on the way in.
          PrivioScope.of(context).selectedTab = index;
        },
      ),
    );
  }
}

/// The tab bar: a pill of glass floating over the bottom of whichever list is
/// showing.
///
/// Its own widget, not a `BottomNavigationBar` in a costume: that one is a
/// slab the width of the screen, and what makes this one read as part of a
/// finished app is that it is not.
class PrivioNavBar extends StatelessWidget {
  const PrivioNavBar({
    required this.index,
    required this.labels,
    required this.icons,
    required this.activeIcons,
    required this.onTap,
    super.key,
    this.unread,
  });

  final int index;
  final List<String> labels;
  final List<IconData> icons;
  final List<IconData> activeIcons;
  final ValueChanged<int> onTap;

  /// Drawn over the first tab's icon: how much is waiting in the chats.
  final Widget? unread;

  /// How tall the pill is. A thumb's worth, and room for a label.
  static const double height = 64;

  @override
  Widget build(BuildContext context) {
    final accents = context.accents;
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.only(bottom: PrivioSpacing.sm),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(
          PrivioSpacing.lg,
          PrivioSpacing.sm,
          PrivioSpacing.lg,
          0,
        ),
        child: DecoratedBox(
          // The shadow is what says "above": without it the pill is a shape
          // drawn on the list rather than something over it.
          decoration: const BoxDecoration(
            borderRadius: BorderRadius.all(Radius.circular(height / 2)),
            boxShadow: [
              BoxShadow(color: Color(0x99000000), blurRadius: 24, offset: Offset(0, 8)),
            ],
          ),
          child: Glass(
            radius: const BorderRadius.all(Radius.circular(height / 2)),
            child: SizedBox(
              height: height,
              child: Row(
                children: [
                  for (var i = 0; i < labels.length; i++)
                    Expanded(
                      child: Semantics(
                        selected: i == index,
                        button: true,
                        child: InkResponse(
                          onTap: () => onTap(i),
                          radius: 44,
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              // The chosen tab sits in a lit capsule, so where
                              // you are is a shape as well as a colour.
                              AnimatedContainer(
                                duration: PrivioMotion.quick,
                                curve: PrivioMotion.enter,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: PrivioSpacing.lg,
                                  vertical: 3,
                                ),
                                decoration: BoxDecoration(
                                  color: i == index
                                      ? accents.accent.withValues(alpha: 0.16)
                                      : accents.accent.withValues(alpha: 0),
                                  borderRadius: const BorderRadius.all(PrivioRadius.pill),
                                ),
                                child: Stack(
                                  clipBehavior: Clip.none,
                                  children: [
                                    i == index
                                        // Pops as it is chosen, so the eye goes
                                        // to where it is now.
                                        ? _Chosen(
                                            child: Icon(activeIcons[i], size: 24, color: accents.accent),
                                          )
                                        : Icon(icons[i], size: 24, color: PrivioColors.textSecondary),
                                    if (i == 0 && unread != null)
                                      Positioned(top: -4, right: -10, child: unread!),
                                  ],
                                ),
                              ),
                              const SizedBox(height: 3),
                              Text(
                                labels[i],
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 11,
                                  height: 14 / 11,
                                  fontWeight: i == index ? FontWeight.w600 : FontWeight.w400,
                                  color: i == index ? accents.accent : PrivioColors.textSecondary,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// How many messages are waiting, on the Chats tab, so it can be seen from
/// any other tab. Nothing at all when nothing is.
class _UnreadDot extends StatelessWidget {
  const _UnreadDot({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    if (count <= 0) return const SizedBox.shrink();
    return Container(
      constraints: const BoxConstraints(minWidth: 16),
      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
      decoration: BoxDecoration(
        color: context.accents.accent,
        borderRadius: const BorderRadius.all(PrivioRadius.pill),
        border: Border.all(color: PrivioColors.surfaceRaised, width: 1.5),
      ),
      child: Text(
        count > 99 ? '99+' : '$count',
        textAlign: TextAlign.center,
        style: TextStyle(
          fontSize: 10,
          height: 12 / 10,
          fontWeight: FontWeight.w700,
          color: context.accents.onAccent,
        ),
      ),
    );
  }
}

/// An icon that grows into place as its tab is chosen — or simply is there,
/// when the device asks for less motion.
class _Chosen extends StatelessWidget {
  const _Chosen({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (PrivioMotion.reduced(context)) return child;
    return TweenAnimationBuilder<double>(
      tween: Tween(begin: 0.6, end: 1),
      duration: PrivioMotion.standard,
      curve: PrivioMotion.pop,
      builder: (context, scale, child) => Transform.scale(scale: scale, child: child),
      child: child,
    );
  }
}
