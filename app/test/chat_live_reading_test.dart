import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privio/core/app_state.dart';
import 'package:privio/core/secure_store.dart';
import 'package:privio/data/message_store.dart';
import 'package:privio/media/attachment.dart';
import 'package:privio/models/models.dart';
import 'package:privio/screens/chat_screen.dart';
import 'package:privio/services/messaging_service.dart';

import 'deletion_test.dart' show ScriptedMessaging, buildServices;
import 'widget_test.dart' show wrap;

/// An open chat reads what arrives in front of somebody, stays with it, and
/// offers the way back down to somebody who scrolled away.
///
/// Reading used to happen only on a tap in the chat list. A reply that came
/// in while its chat was open stayed unread — no receipt until the chat was
/// left and opened again, a count in the list for messages already seen —
/// and landed below the fold with nothing to say it was there.

const bob = 'account-bob';

Future<(AppState, ScriptedMessaging)> chatWithBob({required int messages}) async {
  final store = InMemoryMessageStore()
    ..upsertUser(const KnownUser(accountId: bob, username: 'bob'));
  for (var i = 0; i < messages; i++) {
    store.append(
      bob,
      Message(
        id: 'old-$i',
        clientId: 'old-$i',
        body: 'Zeile $i',
        sentAt: DateTime(2026, 1, 1, 12, i),
        // Both sides have written, so this is an ordinary chat.
        isMine: i.isEven,
        senderAccountId: i.isEven ? null : bob,
      ),
    );
  }
  store.markRead(bob);
  final (services, messaging) = await buildServices(store);
  final state = AppState(services: services, store: InMemorySecureStore());
  await state.initialise();
  state.conversations.accountId = 'account-alice';
  return (state, messaging);
}

Future<void> arrives(WidgetTester tester, AppState state, ScriptedMessaging messaging, String body) async {
  messaging.inbox.add(
    IncomingMessage(
      envelopeId: body.hashCode,
      senderAccountId: bob,
      payload: MessagePayload.text(body, clientId: body),
      receivedAt: DateTime(2026, 1, 1, 13),
    ),
  );
  await tester.runAsync(state.conversations.drain);
  await tester.pump();
}

Future<void> open(WidgetTester tester, AppState state, {String? jumpTo}) async {
  addTearDown(state.conversations.stop);
  await tester.pumpWidget(
    wrap(ChatScreen(accountId: bob, title: 'bob', jumpTo: jumpTo), state),
  );
  await tester.pumpAndSettle();
}

final jump = find.byTooltip('Jump to the latest message');

void main() {
  testWidgets('what arrives while the end is on screen is followed, and read', (tester) async {
    final (state, messaging) = await chatWithBob(messages: 40);
    await open(tester, state);
    expect(find.text('Zeile 39'), findsOneWidget, reason: 'a chat opens at its end');
    expect(jump, findsNothing);

    await arrives(tester, state, messaging, 'gerade angekommen');
    await tester.pumpAndSettle();

    // On screen, above the composer — not merely built somewhere below it.
    expect(find.text('gerade angekommen'), findsOneWidget);
    expect(
      tester.getBottomLeft(find.text('gerade angekommen')).dy,
      lessThan(tester.getTopLeft(find.byType(TextField)).dy),
      reason: 'it landed below the fold',
    );
    expect(state.conversations.unreadCount(bob), 0, reason: 'seen, and still counted as unread');
    expect(jump, findsNothing);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('scrolled away, it stays unread and the way down says how many', (tester) async {
    final (state, messaging) = await chatWithBob(messages: 40);
    await open(tester, state);

    await tester.drag(find.text('Zeile 39'), const Offset(0, 900));
    await tester.pumpAndSettle();
    expect(find.text('Zeile 39'), findsNothing);
    expect(jump, findsOneWidget);
    expect(find.descendant(of: find.byKey(const ValueKey('jump-to-end')), matching: find.text('1')),
        findsNothing, reason: 'nothing has come in yet');

    await arrives(tester, state, messaging, 'neu eins');
    await arrives(tester, state, messaging, 'neu zwei');
    await tester.pumpAndSettle();

    expect(find.text('neu zwei'), findsNothing, reason: 'the chat moved under somebody reading');
    expect(state.conversations.unreadCount(bob), 2, reason: 'marked read without being seen');
    expect(find.descendant(of: find.byKey(const ValueKey('jump-to-end')), matching: find.text('2')),
        findsOneWidget);

    await tester.tap(jump);
    await tester.pumpAndSettle();

    expect(find.text('neu zwei'), findsOneWidget);
    expect(state.conversations.unreadCount(bob), 0);
    expect(jump, findsNothing);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('nothing is read while Privio is not what is in front', (tester) async {
    final (state, messaging) = await chatWithBob(messages: 6);
    await open(tester, state);

    // "Inactive": still drawn, and not in use — the app switcher, the
    // notification shade pulled over it, a system prompt. The case that
    // matters, because the screen is still being drawn then; further in the
    // background nothing is drawn at all.
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await arrives(tester, state, messaging, 'kam im Hintergrund');
    await tester.pumpAndSettle();
    expect(state.conversations.unreadCount(bob), 1, reason: 'read behind something else');

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(state.conversations.unreadCount(bob), 0, reason: 'back in front, with the end on screen');
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('nothing is read while another screen covers the chat', (tester) async {
    final (state, messaging) = await chatWithBob(messages: 6);
    await open(tester, state);

    final navigator = tester.state<NavigatorState>(find.byType(Navigator));
    navigator.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('davor'))));
    await tester.pumpAndSettle();
    await arrives(tester, state, messaging, 'kam verdeckt');
    await tester.pumpAndSettle();
    expect(state.conversations.unreadCount(bob), 1);

    navigator.pop();
    await tester.pumpAndSettle();
    expect(state.conversations.unreadCount(bob), 0, reason: 'the chat is in front again');
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('a chat opened any way is read, if it opens at its end', (tester) async {
    final (state, messaging) = await chatWithBob(messages: 6);
    // Not through the chat list: nothing but this screen marks it read.
    messaging.inbox.add(
      IncomingMessage(
        envelopeId: 1,
        senderAccountId: bob,
        payload: const MessagePayload.text('wartet', clientId: 'wartet'),
        receivedAt: DateTime(2026, 1, 1, 13),
      ),
    );
    await state.conversations.drain();
    expect(state.conversations.unreadCount(bob), 1);

    await open(tester, state);
    expect(state.conversations.unreadCount(bob), 0);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('opened on an old message a search found, the new ones stay unread', (tester) async {
    final (state, messaging) = await chatWithBob(messages: 60);
    messaging.inbox.add(
      IncomingMessage(
        envelopeId: 1,
        senderAccountId: bob,
        payload: const MessagePayload.text('wartet', clientId: 'wartet'),
        receivedAt: DateTime(2026, 1, 1, 13),
      ),
    );
    await state.conversations.drain();

    await open(tester, state, jumpTo: 'old-3');
    expect(find.text('Zeile 3'), findsOneWidget);
    expect(find.text('wartet'), findsNothing);
    expect(state.conversations.unreadCount(bob), 1);
    expect(jump, findsOneWidget);
    await tester.pump(const Duration(seconds: 1));
  });
}
