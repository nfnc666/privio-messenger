import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privio/core/app_state.dart';
import 'package:privio/data/message_store.dart';
import 'package:privio/models/models.dart';
import 'package:privio/screens/chats_screen.dart';
import 'package:privio/widgets/chat_list_row.dart';

import 'saved_test.dart' show signedInAs;
import 'widget_test.dart' show wrap;

/// The chat list in parts, each with its name.
///
/// It was one list, pinned first and then by time: a chat with something new
/// in it could sit below a screenful of chats that had nothing. Now what was
/// put on top, what has something new, and the rest each have a heading —
/// where there is more than one of them to tell apart.

/// Somebody wrote at [hour]; [read] says whether it has been seen here.
void wrote(AppState state, String name, {required int hour, bool read = true}) {
  final id = 'acc-$name';
  final store = state.services.store
    ..upsertUser(KnownUser(accountId: id, username: name))
    ..append(
      id,
      Message(
        id: '$name-1',
        clientId: '$name-1',
        body: 'hallo von $name',
        sentAt: DateTime(2026, 9, 22, hour),
        isMine: false,
        senderAccountId: id,
      ),
    );
  if (read) store.markRead(id);
}

/// What the list shows from top to bottom: headings as written, rows by name.
List<String> shown(WidgetTester tester) {
  final at = <double, String>{};
  for (final element in find.byType(ChatListRow).evaluate()) {
    final row = element.widget as ChatListRow;
    at[tester.getTopLeft(find.byWidget(row)).dy] = row.chat.isSaved ? 'Saved' : row.chat.title;
  }
  for (final heading in const ['REQUESTS', 'PINNED', 'UNREAD', 'CHATS']) {
    final found = find.text(heading);
    if (found.evaluate().isNotEmpty) at[tester.getTopLeft(found).dy] = heading;
  }
  return [for (final y in at.keys.toList()..sort()) at[y]!];
}

Future<void> open(WidgetTester tester, AppState state) async {
  tester.view.physicalSize = const Size(390 * 3, 1600 * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(wrap(const ChatsScreen(), state));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('pinned, then what has something new, then the rest — each under its name',
      (tester) async {
    final state = await signedInAs('acc-alice');
    addTearDown(state.conversations.stop);
    wrote(state, 'ann', hour: 9);
    wrote(state, 'ben', hour: 10, read: false);
    wrote(state, 'cem', hour: 11);
    wrote(state, 'dua', hour: 8);
    await state.conversations.togglePin('acc-dua');
    await open(tester, state);

    expect(shown(tester), [
      'Saved',
      'PINNED',
      'dua',
      'UNREAD',
      'ben',
      'CHATS',
      'cem',
      'ann',
    ]);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('a pinned chat with something new stays where it was pinned, once',
      (tester) async {
    final state = await signedInAs('acc-alice');
    addTearDown(state.conversations.stop);
    wrote(state, 'ann', hour: 9);
    wrote(state, 'ben', hour: 10, read: false);
    await state.conversations.togglePin('acc-ben');
    await open(tester, state);

    expect(shown(tester), ['Saved', 'PINNED', 'ben', 'CHATS', 'ann']);
    expect(find.text('UNREAD'), findsNothing, reason: 'a heading over nothing');
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('a list that is all one part has no heading', (tester) async {
    final state = await signedInAs('acc-alice');
    addTearDown(state.conversations.stop);
    wrote(state, 'ann', hour: 9);
    wrote(state, 'ben', hour: 10);
    await open(tester, state);

    expect(shown(tester), ['Saved', 'ben', 'ann']);
  });

  testWidgets('reading a chat moves it out of Unread, and the heading goes with the last one',
      (tester) async {
    final state = await signedInAs('acc-alice');
    addTearDown(state.conversations.stop);
    wrote(state, 'ann', hour: 9);
    wrote(state, 'ben', hour: 8, read: false);
    await open(tester, state);
    expect(shown(tester), ['Saved', 'UNREAD', 'ben', 'CHATS', 'ann']);

    state.conversations.markRead('acc-ben');
    await tester.pumpAndSettle();
    expect(shown(tester), ['Saved', 'ann', 'ben']);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('a filter shows one plain list', (tester) async {
    final state = await signedInAs('acc-alice');
    addTearDown(state.conversations.stop);
    wrote(state, 'ann', hour: 9);
    wrote(state, 'ben', hour: 10, read: false);
    wrote(state, 'cem', hour: 11, read: false);
    await state.conversations.togglePin('acc-cem');
    await open(tester, state);
    expect(shown(tester), contains('PINNED'));

    await tester.tap(find.text('Unread'));
    await tester.pumpAndSettle();
    // Which chats match is the whole question here, and the answer has no
    // parts: pinned first and then by time, as the list always was.
    expect(shown(tester), ['cem', 'ben']);
    await tester.pump(const Duration(seconds: 1));
  });
}
