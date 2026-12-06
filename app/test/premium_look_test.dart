import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privio/core/app_state.dart';
import 'package:privio/core/secure_store.dart';
import 'package:privio/data/message_store.dart';
import 'package:privio/l10n/app_localizations.dart';
import 'package:privio/models/models.dart';
import 'package:privio/screens/auth_screen.dart';
import 'package:privio/screens/chat_screen.dart';
import 'package:privio/screens/nav_shell.dart';
import 'package:privio/screens/settings_screen.dart';
import 'package:privio/screens/welcome_screen.dart';
import 'package:privio/theme/accent.dart';
import 'package:privio/theme/privio_colors.dart';
import 'package:privio/theme/privio_theme.dart';
import 'package:privio/widgets/ambient.dart';
import 'package:privio/widgets/avatar.dart';
import 'package:privio/widgets/chat_list_row.dart';
import 'package:privio/widgets/empty_glyph.dart';
import 'package:privio/widgets/glass.dart';
import 'package:privio/widgets/large_title.dart';
import 'package:privio/widgets/message_bubble.dart';
import 'package:privio/widgets/privio_menu.dart';

import 'duress_test.dart' show armedDevice;
import 'widget_test.dart' show quietServices;

/// The look that came from setting Privio beside the other messengers: colour
/// in the avatars, a menu with the account at the top of it, bubbles with a
/// surface, a conversation written on something, and light on the black.
///
/// Every one of those is a way to make text harder to read, so most of this
/// file measures. What is drawn on a gradient, on glass or on a wallpaper is
/// held to the same 4.5:1 the flat version had.
double _contrast(Color a, Color b) => PrivioAccents.contrastRatio(a, b);

/// [top] at its own opacity over an opaque [bottom].
Color _over(Color top, Color bottom) => Color.alphaBlend(top, bottom);

Message _m(String id, DateTime at, {bool mine = false, String? from}) => Message(
      id: id,
      clientId: id,
      body: id,
      sentAt: at,
      isMine: mine,
      senderAccountId: mine ? null : from,
    );

Future<AppState> _account(WidgetTester tester) async {
  final state = AppState(services: await quietServices(), store: InMemorySecureStore());
  await tester.runAsync(state.initialise);
  state.conversations
    ..accountId = 'acc-me'
    ..ensureSaved(username: 'privio_user');
  addTearDown(state.conversations.stop);
  return state;
}

Future<void> _show(WidgetTester tester, AppState state, Widget home) async {
  // A phone with a home indicator: 390 x 844 points, 34 of them not ours.
  tester.view.physicalSize = const Size(390 * 2, 844 * 2);
  tester.view.devicePixelRatio = 2;
  tester.view.padding = const FakeViewPadding(bottom: 34 * 2);
  tester.view.viewPadding = const FakeViewPadding(bottom: 34 * 2);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(PrivioScope(
    notifier: state,
    child: MaterialApp(
      theme: PrivioTheme.dark(),
      locale: const Locale('en'),
      localizationsDelegates: AppText.localizationsDelegates,
      supportedLocales: AppText.supportedLocales,
      home: home,
    ),
  ));
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  proxyOnWelcome();

  testWidgets('Saved wears its bookmark at the top of its own chat, not an initial', (tester) async {
    final state = await _account(tester);
    await _show(tester, state, const ChatScreen(accountId: 'acc-me', title: 'Saved'));
    final bar = find.byType(AppBar);
    expect(find.descendant(of: bar, matching: find.byIcon(Icons.bookmark_rounded)), findsOneWidget);
    expect(find.descendant(of: bar, matching: find.byType(PrivioAvatar)), findsNothing);
  });

  testWidgets('signing in happens in the same light as the first screen, and it rests', (tester) async {
    final state = await _account(tester);
    await _show(tester, state, const AuthScreen(mode: AuthMode.signIn));
    expect(find.byType(Aurora), findsOneWidget);
    await tester.pumpAndSettle(const Duration(milliseconds: 100), EnginePhase.sendSemanticsUpdate, const Duration(seconds: 5));
    // The fields are below the bar, not under it.
    expect(
      tester.getTopLeft(find.byType(TextFormField).first).dy,
      greaterThan(tester.getBottomLeft(find.byType(AppBar)).dy),
    );
  });
  group('avatars in colour', () {
    test('white initials can be read on every pair', () {
      for (final (index, (light, deep)) in PrivioAvatar.gradients.indexed) {
        final middle = Color.lerp(light, deep, 0.5)!;
        expect(
          _contrast(middle, PrivioColors.textPrimary),
          greaterThanOrEqualTo(4.5),
          reason: 'pair $index, where the initials are drawn',
        );
        expect(
          _contrast(light, PrivioColors.textPrimary),
          greaterThanOrEqualTo(3),
          reason: 'pair $index, at its lightest corner',
        );
      }
    });

    test('the same person is the same colour every time, and people differ', () {
      expect(PrivioAvatar.gradientFor(41), PrivioAvatar.gradientFor(41));
      expect(PrivioAvatar.gradientFor(-41), PrivioAvatar.gradientFor(41));
      final seen = {for (var seed = 0; seed < 8; seed++) PrivioAvatar.gradientFor(seed)};
      expect(seen.length, PrivioAvatar.gradients.length);
    });

    testWidgets('a chat row draws a face, not a bullet point', (tester) async {
      await tester.pumpWidget(MaterialApp(
        theme: PrivioTheme.dark(),
        localizationsDelegates: AppText.localizationsDelegates,
        supportedLocales: AppText.supportedLocales,
        home: const Scaffold(
          body: ChatListRow(
            chat: ChatSummary(
              id: 'acc-mara',
              title: 'Mara Lindqvist',
              preview: ChatPreview.empty,
              timestamp: ChatStamp.none,
              avatarSeed: 5,
            ),
          ),
        ),
      ));
      expect(tester.getSize(find.byType(PrivioAvatar)).width, greaterThanOrEqualTo(50));
    });
  });

  group('bubbles with a surface', () {
    test('white text can be read on the lit corner of every accent', () {
      for (final accent in AppAccent.values) {
        final accents = PrivioAccents.of(accent);
        expect(
          _contrast(accents.bubbleOutgoingLit, PrivioColors.textPrimary),
          greaterThanOrEqualTo(4.5),
          reason: '${accent.code}: the message itself',
        );
        expect(
          _contrast(
            accents.bubbleOutgoingLit,
            _over(MessageBubble.metaOnOutgoing, accents.bubbleOutgoingLit),
          ),
          greaterThanOrEqualTo(4.5),
          reason: '${accent.code}: the time and the ticks',
        );
        expect(
          _contrast(accents.bubbleOutgoingLit, PrivioColors.background),
          greaterThan(_contrast(accents.bubbleOutgoing, PrivioColors.background)),
          reason: '${accent.code}: lit means lighter than the rest of the bubble',
        );
      }
    });

    testWidgets('a run from one person is drawn as one thought', (tester) async {
      final state = await _account(tester);
      final day = DateTime(2026, 12, 6, 9);
      state.services.store
        ..upsertUser(const KnownUser(accountId: 'acc-mara', username: 'mara'))
        // Forty seconds apart, and on either side of midnight.
        ..append('acc-mara', _m('yesterday', DateTime(2026, 12, 5, 23, 59, 30), from: 'acc-mara'))
        ..append('acc-mara', _m('midnight', DateTime(2026, 12, 6, 0, 0, 10), from: 'acc-mara'))
        ..append('acc-mara', _m('first', day, from: 'acc-mara'))
        ..append('acc-mara', _m('second', day.add(const Duration(minutes: 1)), from: 'acc-mara'))
        ..append('acc-mara', _m('reply', day.add(const Duration(minutes: 2)), mine: true))
        ..append('acc-mara', _m('later', day.add(const Duration(minutes: 30)), mine: true));
      await _show(tester, state, const ChatScreen(accountId: 'acc-mara', title: 'mara'));

      MessageBubble bubble(String id) => tester.widget<MessageBubble>(
            find.ancestor(of: find.text(id), matching: find.byType(MessageBubble)),
          );

      expect(bubble('first').joinsNext, isTrue);
      expect(bubble('second').joinsPrevious, isTrue);
      expect(bubble('yesterday').joinsNext, isFalse, reason: 'midnight ends a run');
      expect(bubble('midnight').joinsPrevious, isFalse, reason: 'a day line stands between them');
      expect(bubble('first').joinsPrevious, isFalse);
      expect(bubble('second').joinsNext, isFalse, reason: 'the other side answered');
      expect(bubble('reply').joinsPrevious, isFalse);
      expect(bubble('reply').joinsNext, isFalse, reason: 'half an hour is a new thought');

      // The run sits closer together than the two sides do.
      double gap(String above, String below) =>
          tester.getTopLeft(find.text(below)).dy - tester.getBottomLeft(find.text(above)).dy;
      expect(gap('first', 'second'), lessThan(gap('second', 'reply')));
    });

    testWidgets('a conversation is written on something, and it stays quiet', (tester) async {
      final state = await _account(tester);
      state.services.store.upsertUser(const KnownUser(accountId: 'acc-mara', username: 'mara'));
      await _show(tester, state, const ChatScreen(accountId: 'acc-mara', title: 'mara'));
      expect(find.byType(ChatWallpaper), findsOneWidget);
      expect(ChatWallpaper.patternOpacity, lessThanOrEqualTo(0.12));
      // The drawing is in the bundle and is drawn in the accent.
      final drawing = tester.widget<Image>(
        find.descendant(of: find.byType(ChatWallpaper), matching: find.byType(Image)),
      );
      expect((drawing.image as AssetImage).assetName, ChatWallpaper.pattern);
      expect(drawing.color, PrivioAccents.privio.accent);
      expect(drawing.colorBlendMode, BlendMode.modulate);
      expect(File(ChatWallpaper.pattern).existsSync(), isTrue, reason: 'the file the app asks for');
    });
  });

  group('glass', () {
    test('what is written on it can be read whatever passes under it', () {
      // Pure white under the pane: the worst there is.
      final pane = _over(Glass.tint.withValues(alpha: Glass.opacity), const Color(0xFFFFFFFF));
      expect(_contrast(pane, PrivioColors.textPrimary), greaterThanOrEqualTo(4.5));
      expect(
        _contrast(pane, PrivioColors.textSecondary),
        greaterThanOrEqualTo(4.5),
        reason: 'the labels of the tabs that are not chosen',
      );
      expect(Glass.opacity, lessThan(1), reason: 'or it is not glass');
    });

    test('the light on the tabs is a tint, not a wash', () {
      expect(const AmbientGlow().strength, lessThan(0.1));
    });
  });

  group('the menu', () {
    Future<void> open(WidgetTester tester) async {
      await tester.tap(find.byKey(const Key('menu-open')).first);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets('lists everywhere there is to go under the account it belongs to', (tester) async {
      final haptics = <String?>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'HapticFeedback.vibrate') haptics.add(call.arguments as String?);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null));

      final state = await _account(tester);
      state.services.store
        ..upsertUser(const KnownUser(accountId: 'acc-mara', username: 'mara'))
        ..upsertUser(const KnownUser(accountId: 'acc-jonas', username: 'jonas'))
        ..append('acc-mara', _m('a', DateTime(2026, 12, 6, 9), from: 'acc-mara'))
        ..append('acc-mara', _m('b', DateTime(2026, 12, 6, 9, 1), from: 'acc-mara'))
        ..append('acc-jonas', _m('c', DateTime(2026, 12, 6, 9, 2), from: 'acc-jonas'));
      await _show(tester, state, const NavShell());

      // No row of tabs: the places are in the menu.
      expect(find.byType(BottomNavigationBar), findsNothing);
      expect(find.byType(PrivioMenu), findsNothing, reason: 'closed until asked for');
      await open(tester);

      final menu = find.byType(PrivioMenu);
      expect(menu, findsOneWidget);
      for (final place in ['Chats', 'Channels', 'Calls', 'Contacts', 'Settings']) {
        expect(find.descendant(of: menu, matching: find.text(place)), findsOneWidget, reason: place);
      }
      // The account at the top, above the first of them.
      expect(
        tester.getCenter(find.byKey(const Key('menu-profile'))).dy,
        lessThan(tester.getCenter(find.byKey(const Key('menu-entry-0'))).dy),
      );
      // Three messages waiting, said on the row they are waiting in.
      expect(
        find.descendant(of: find.byKey(const Key('menu-entry-0')), matching: find.text('3')),
        findsOneWidget,
      );

      expect(haptics, isEmpty);
      await tester.tap(find.descendant(of: menu, matching: find.text('Contacts')));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(haptics, ['HapticFeedbackType.selectionClick']);
      expect(find.byType(PrivioMenu), findsNothing, reason: 'choosing a place closes the menu');
      expect(find.widgetWithText(LargeTitle, 'Contacts'), findsOneWidget);

      // What the Contacts screen pins to its bottom edge is on the screen.
      final add = tester.getRect(find.byType(FloatingActionButton));
      expect(add.bottom, lessThanOrEqualTo(844 - 34));

      // Every place has the way back to the menu.
      expect(find.byKey(const Key('menu-open')).hitTestable(), findsOneWidget);
    });

    testWidgets('the account opens from the top of it, and settings from the bottom', (tester) async {
      final state = await _account(tester);
      await _show(tester, state, const NavShell());
      await open(tester);
      await tester.tap(find.byKey(const Key('menu-profile')));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.widgetWithText(LargeTitle, 'Account'), findsOneWidget);

      await open(tester);
      await tester.tap(find.byKey(const Key('menu-settings')));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(SettingsScreen), findsOneWidget);
    });

    testWidgets('locks the app from the menu, where there is a lock to put on', (tester) async {
      // Signed in, and with a code: a phone that has something to lock.
      final device = await tester.runAsync(armedDevice);
      final state = device!.state;
      addTearDown(() => state.conversations.stop());
      await tester.runAsync(() => state.unlockWithPasscode('1234'));
      expect(state.stage, AppStage.ready);
      await _show(tester, state, const NavShell());
      await open(tester);
      await tester.tap(find.byKey(const Key('menu-lock')));
      await tester.pump();
      expect(state.stage, AppStage.locked);
    });

    testWidgets('and offers no lock where no code is set', (tester) async {
      final state = await _account(tester);
      await _show(tester, state, const NavShell());
      await open(tester);
      expect(find.byType(PrivioMenu), findsOneWidget);
      expect(find.byKey(const Key('menu-lock')), findsNothing);
    });

    testWidgets('nothing waiting draws no count', (tester) async {
      final state = await _account(tester);
      await _show(tester, state, const NavShell());
      await open(tester);
      expect(find.descendant(of: find.byType(PrivioMenu), matching: find.text('0')), findsNothing);
    });

    testWidgets('a screen opened from somewhere else has a way back, not a menu', (tester) async {
      final state = await _account(tester);
      await _show(tester, state, const ChatScreen(accountId: 'acc-me', title: 'Saved'));
      expect(find.byKey(const Key('menu-open')), findsNothing);
    });
  });

  testWidgets('an empty list is lit rather than greyed out', (tester) async {
    final state = await _account(tester);
    await _show(tester, state, const NavShell());
    await tester.tap(find.byKey(const Key('menu-open')).first);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.descendant(of: find.byType(PrivioMenu), matching: find.text('Calls')));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.byType(EmptyGlyph), findsWidgets);
  });

  testWidgets('the first screen has its light, and comes to rest', (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: PrivioTheme.dark(),
      localizationsDelegates: AppText.localizationsDelegates,
      supportedLocales: AppText.supportedLocales,
      home: WelcomeScreen(onGetStarted: () {}, onSignIn: () {}, onImportBackup: () {}),
    ));
    expect(find.byType(Aurora), findsOneWidget);
    // Settles: a light that never stops is a GPU that never sleeps, and a
    // screen no test could ever be finished with.
    await tester.pumpAndSettle(const Duration(milliseconds: 100), EnginePhase.sendSemanticsUpdate, const Duration(seconds: 5));
    expect(tester.binding.hasScheduledFrame, isFalse);
  });
}

/// The proxy on the first screen: reachable before signing in, because on a
/// blocked network that is the only time it is of use — and not one of the
/// buttons, where it read as a third way into an account.
void proxyOnWelcome() {
  testWidgets('the proxy is at the top of the first screen, not among its buttons', (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: PrivioTheme.dark(),
      localizationsDelegates: AppText.localizationsDelegates,
      supportedLocales: AppText.supportedLocales,
      home: WelcomeScreen(onGetStarted: () {}, onSignIn: () {}, onImportBackup: () {}),
    ));
    await tester.pump(const Duration(seconds: 2));
    final proxy = find.byKey(const Key('welcome-proxy'));
    expect(proxy, findsOneWidget, reason: 'still reachable before there is an account');
    expect(find.text('SOCKS5 proxy'), findsNothing, reason: 'not a button with words on it');
    expect(
      tester.getCenter(proxy).dy,
      lessThan(tester.getTopLeft(find.text('Privio')).dy),
      reason: 'above the name, out of the way',
    );
    await tester.tap(proxy);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('SOCKS5 proxy'), findsWidgets, reason: 'and it opens the proxy settings');
  });
}
