import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privio/core/app_state.dart';
import 'package:privio/core/conversation_controller.dart';
import 'package:privio/data/message_store.dart';
import 'package:privio/screens/chats_screen.dart';

import 'deletion_test.dart' show buildServices, storeWith, text;
import 'mark_unread_test.dart' show bobWrote;
import 'saved_test.dart' show signedInAs;
import 'widget_test.dart' show wrap;

/// Deleting a whole chat, on this device only.
///
/// There was no way to: a conversation could be blocked, made private or
/// emptied message by message, and that was all.
void main() {
  group('the controller', () {
    test('removes the chat and everything in it, and sends nothing', () async {
      final store = storeWith([text('t1'), text('m1', isMine: true)]);
      final (services, messaging) = await buildServices(store);
      final controller = ConversationController(services)..accountId = 'account-alice';
      addTearDown(controller.stop);

      expect(controller.deleteChat('account-bob'), isTrue);
      await pumpEventQueue();
      expect(store.conversationWith('account-bob'), isNull);
      expect(controller.chats, isEmpty);
      expect(messaging.sent, isEmpty, reason: 'the other side was told');
      expect(messaging.sentToGroup, isEmpty);
    });

    test('and it does not come back after a restart', () async {
      final store = storeWith([text('t1')]);
      final (services, _) = await buildServices(store);
      final controller = ConversationController(services)..accountId = 'account-alice';
      addTearDown(controller.stop);

      // In the archive first, as a chat that has been there a while is.
      await services.archive.save(store.conversations());
      expect((await services.archive.load()).conversations.map((c) => c.id), contains('account-bob'));

      controller.deleteChat('account-bob');
      await Future<void>.delayed(const Duration(milliseconds: 700));

      final restored = InMemoryMessageStore()..restore((await services.archive.load()).conversations);
      expect(restored.conversationWith('account-bob'), isNull);
    });

    test('Saved and groups are not deleted this way', () async {
      final store = InMemoryMessageStore()
        ..upsertUser(const KnownUser(accountId: 'account-alice', username: 'alice'))
        ..append('account-alice', text('n1', isMine: true))
        ..upsertGroup(const GroupInfo(groupId: 'group-1', name: 'PrivioNews', role: 'member'))
        ..append('group-1', text('g1'));
      final (services, _) = await buildServices(store);
      final controller = ConversationController(services)..accountId = 'account-alice';
      addTearDown(controller.stop);

      expect(controller.deleteChat('account-alice'), isFalse);
      expect(controller.deleteChat('group-1'), isFalse);
      expect(store.conversationWith('account-alice'), isNotNull);
      expect(store.conversationWith('group-1'), isNotNull);
    });
  });

  group('in the chat list', () {
    Future<void> open(WidgetTester tester, AppState state) async {
      await tester.pumpWidget(wrap(const ChatsScreen(), state));
      await tester.pump(const Duration(seconds: 1));
      await tester.longPress(find.text('bob'));
      await tester.pumpAndSettle();
    }

    testWidgets('asks first, says what it does and does not do, then deletes', (tester) async {
      final state = await signedInAs('acc-alice');
      addTearDown(state.conversations.stop);
      bobWrote(state);
      await open(tester, state);

      expect(find.text('Only on this device. They keep their copy and are not told.'), findsOneWidget);
      await tester.tap(find.text('Delete chat'));
      await tester.pumpAndSettle();
      expect(find.text('Delete the chat with bob?'), findsOneWidget);

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(state.services.store.conversationWith('acc-bob'), isNotNull, reason: 'cancel deleted it');

      await tester.longPress(find.text('bob'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete chat'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
      await tester.pumpAndSettle();

      expect(state.services.store.conversationWith('acc-bob'), isNull);
      expect(find.text('bob'), findsNothing);
      expect(find.text('Chat deleted.'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('Saved does not offer it', (tester) async {
      final state = await signedInAs('acc-alice');
      addTearDown(state.conversations.stop);
      await tester.pumpWidget(wrap(const ChatsScreen(), state));
      await tester.pump(const Duration(seconds: 1));
      await tester.longPress(find.text('Saved'));
      await tester.pumpAndSettle();
      expect(find.text('Delete chat'), findsNothing);
    });
  });
}
