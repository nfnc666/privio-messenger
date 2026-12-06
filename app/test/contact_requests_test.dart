import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:privio/core/app_state.dart';
import 'package:privio/core/conversation_controller.dart';
import 'package:privio/core/secure_store.dart';
import 'package:privio/data/message_store.dart';
import 'package:privio/media/attachment.dart';
import 'package:privio/models/models.dart';
import 'package:privio/screens/chat_screen.dart';
import 'package:privio/screens/chats_screen.dart';
import 'package:privio/services/messaging_service.dart';

import 'deletion_test.dart' show buildServices, storeWith, text;
import 'widget_test.dart' show quietServices, wrap;

/// A first message from somebody who is not a contact is a request.
///
/// Anybody who knows a username can write to it. Until this account accepts
/// or answers, its device tells that person nothing — not that the message
/// arrived, not that it was read, not that a reply is being typed — and the
/// chat list offers the two answers there are.

/// A server that knows who the contacts are, and can be told to add one.
class ContactsServer {
  ContactsServer([List<Map<String, Object?>>? contacts]) : contacts = contacts ?? [];

  final List<Map<String, Object?>> contacts;
  final List<Map<String, dynamic>> added = [];
  final List<String> blocked = [];

  static const bob = {'id': 'account-bob', 'username': 'bob'};

  http.Client get client => MockClient((request) async {
        http.Response json(Object body, [int status = 200]) => http.Response(
              jsonEncode(body),
              status,
              headers: {'content-type': 'application/json'},
            );
        final path = request.url.path;
        if (path == '/v1/contacts' && request.method == 'GET') {
          return json({'contacts': contacts});
        }
        if (path == '/v1/contacts' && request.method == 'POST') {
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          added.add(body);
          final contact = {'id': 'account-${body['username']}', 'username': body['username']};
          contacts.add(contact);
          return json(contact);
        }
        if (path == '/v1/blocks' && request.method == 'POST') {
          blocked.add((jsonDecode(request.body) as Map<String, dynamic>)['accountId'] as String);
          return json(const <String, Object?>{});
        }
        if (path == '/v1/blocks') return json(const {'blocks': <Object>[]});
        return json({'error': 'not_found', 'message': path}, 404);
      });
}

List<MessagePayload> receipts(List<MessagePayload> sent, [String? kind]) => [
      for (final payload in sent)
        if (payload.isReceipt && (kind == null || payload.receiptKind == kind)) payload,
    ];

IncomingMessage from(String account, String clientId) => IncomingMessage(
      envelopeId: clientId.hashCode,
      senderAccountId: account,
      payload: MessagePayload.text('hallo', clientId: clientId),
      receivedAt: DateTime(2026, 1, 1, 12),
    );

void main() {
  group('which chats are requests', () {
    test('somebody who is not a contact wrote, and nobody answered', () async {
      final store = storeWith([text('t1')]);
      final (services, _) = await buildServices(store, client: ContactsServer().client);
      final controller = ConversationController(services)..accountId = 'account-alice';
      addTearDown(controller.stop);
      await controller.refreshContacts();

      expect(controller.isRequest('account-bob'), isTrue);
      expect(controller.chats.single.isRequest, isTrue);
    });

    test('a contact is never one', () async {
      final store = storeWith([text('t1')]);
      final server = ContactsServer([ContactsServer.bob]);
      final (services, _) = await buildServices(store, client: server.client);
      final controller = ConversationController(services)..accountId = 'account-alice';
      addTearDown(controller.stop);
      await controller.refreshContacts();

      expect(controller.isRequest('account-bob'), isFalse);
    });

    test('a chat this account wrote in is not one — answering is an answer', () async {
      final store = storeWith([text('t1'), text('m1', isMine: true)]);
      final (services, _) = await buildServices(store, client: ContactsServer().client);
      final controller = ConversationController(services)..accountId = 'account-alice';
      addTearDown(controller.stop);
      await controller.refreshContacts();

      expect(controller.isRequest('account-bob'), isFalse);
    });

    test('nothing is called a request before the contact list has been read', () async {
      // A phone that started without a connection does not know who the
      // contacts are, and must not relabel every chat it holds.
      final store = storeWith([text('t1')]);
      final (services, _) = await buildServices(store);
      final controller = ConversationController(services)..accountId = 'account-alice';
      addTearDown(controller.stop);
      await controller.refreshContacts(); // refused: the default server answers 404

      expect(controller.isRequest('account-bob'), isFalse);
      expect(controller.chats.single.isRequest, isFalse);
    });

    test('Saved and groups are never requests', () async {
      final store = InMemoryMessageStore()
        ..upsertUser(const KnownUser(accountId: 'account-alice', username: 'alice'))
        ..append('account-alice', text('n1', author: 'account-alice'))
        ..upsertGroup(const GroupInfo(groupId: 'group-1', name: 'PrivioNews', role: 'member'))
        ..append('group-1', text('g1'));
      final (services, _) = await buildServices(store, client: ContactsServer().client);
      final controller = ConversationController(services)..accountId = 'account-alice';
      addTearDown(controller.stop);
      await controller.refreshContacts();

      expect(controller.isRequest('account-alice'), isFalse);
      expect(controller.isRequest('group-1'), isFalse);
    });
  });

  group('what the sender of a request is told', () {
    test('not that it was read, and not that a reply is being typed', () async {
      final store = storeWith([text('t1')]);
      final (services, messaging) = await buildServices(store, client: ContactsServer().client);
      final controller = ConversationController(services)..accountId = 'account-alice';
      addTearDown(controller.stop);
      await controller.refreshContacts();

      controller
        ..markRead('account-bob')
        ..typing('account-bob');
      await pumpEventQueue();

      expect(messaging.sent, isEmpty, reason: 'a stranger was told something');
      expect(store.unreadClientIds('account-bob'), isEmpty, reason: 'it is still read here');
    });

    test('not that it arrived', () async {
      final store = storeWith([]);
      final (services, messaging) = await buildServices(store, client: ContactsServer().client);
      final controller = ConversationController(services)..accountId = 'account-alice';
      addTearDown(controller.stop);
      await controller.refreshContacts();

      messaging.inbox.add(from('account-bob', 'x1'));
      await controller.drain();
      await pumpEventQueue();

      expect(store.conversationWith('account-bob')!.messages, hasLength(1));
      expect(receipts(messaging.sent), isEmpty);
    });

    test('and not before the contact list has been read, either', () async {
      // Stricter than the label: this device does not yet know that Bob is
      // not a contact, and a receipt sent to a stranger cannot be taken back.
      final store = storeWith([]);
      final (services, messaging) = await buildServices(store);
      final controller = ConversationController(services)..accountId = 'account-alice';
      addTearDown(controller.stop);

      messaging.inbox.add(from('account-bob', 'x1'));
      await controller.drain();
      controller.markRead('account-bob');
      await pumpEventQueue();

      expect(messaging.sent, isEmpty);
    });

    test('a contact is told both, as before', () async {
      // Without this the three above would also pass if receipts were broken.
      final store = storeWith([]);
      final server = ContactsServer([ContactsServer.bob]);
      final (services, messaging) = await buildServices(store, client: server.client);
      final controller = ConversationController(services)..accountId = 'account-alice';
      addTearDown(controller.stop);
      await controller.refreshContacts();

      messaging.inbox.add(from('account-bob', 'x1'));
      await controller.drain();
      await pumpEventQueue();
      expect(receipts(messaging.sent, 'delivered').single.receiptIds, ['x1']);

      controller
        ..markRead('account-bob')
        ..typing('account-bob');
      await pumpEventQueue();
      expect(receipts(messaging.sent, 'read').single.receiptIds, ['x1']);
      expect(messaging.sent.where((payload) => payload.typingAt != null), hasLength(1));
    });

    test('once this account has replied, it is an ordinary chat', () async {
      final store = storeWith([text('t1')]);
      final (services, messaging) = await buildServices(store, client: ContactsServer().client);
      final controller = ConversationController(services)..accountId = 'account-alice';
      addTearDown(controller.stop);
      await controller.refreshContacts();
      controller.markRead('account-bob');

      store
        ..append('account-bob', text('m1', isMine: true))
        ..append('account-bob', text('t2'));
      controller.markRead('account-bob');
      await pumpEventQueue();

      // The one read since, and not the one read while it was a request:
      // that was read without saying so, and stays that way.
      expect(receipts(messaging.sent, 'read').single.receiptIds, ['t2']);
    });
  });

  group('answering', () {
    test('accepting adds the sender to the contacts, by name', () async {
      final store = storeWith([text('t1')]);
      final server = ContactsServer();
      final (services, _) = await buildServices(store, client: server.client);
      final controller = ConversationController(services)..accountId = 'account-alice';
      addTearDown(controller.stop);
      await controller.refreshContacts();

      expect(await controller.acceptRequest('account-bob'), isTrue);
      expect(server.added, [
        {'username': 'bob'},
      ]);
      expect(controller.isRequest('account-bob'), isFalse);
      expect(controller.contacts.map((contact) => contact.id), ['account-bob']);
    });
  });

  group('on screen', () {
    Future<AppState> aliceWith(ContactsServer server) async {
      final state = AppState(
        services: await quietServices(client: server.client),
        store: InMemorySecureStore(),
      );
      await state.initialise();
      state.conversations
        ..accountId = 'account-alice'
        ..ensureSaved(username: 'alice');
      addTearDown(state.conversations.stop);
      return state;
    }

    void wrote(AppState state, String name, {bool mine = false}) {
      final id = 'account-$name';
      state.services.store
        ..upsertUser(KnownUser(accountId: id, username: name))
        ..append(
          id,
          Message(
            id: '$name-1',
            clientId: '$name-1',
            body: 'hallo von $name',
            sentAt: DateTime(2026, 9, 22, 18),
            isMine: mine,
            senderAccountId: mine ? null : id,
          ),
        );
    }

    double y(WidgetTester tester, String label) => tester.getTopLeft(find.text(label)).dy;

    testWidgets('the list puts requests under their own heading, with both answers',
        (tester) async {
      final server = ContactsServer([
        {'id': 'account-carol', 'username': 'carol'},
      ]);
      final state = await aliceWith(server);
      wrote(state, 'carol');
      wrote(state, 'bob');
      // Read, so Carol is an ordinary chat and not one with something new.
      state.services.store.markRead('account-carol');
      await tester.runAsync(state.conversations.refreshContacts);

      await tester.pumpWidget(wrap(const ChatsScreen(), state));
      await tester.pumpAndSettle();

      expect(y(tester, 'REQUESTS'), lessThan(y(tester, 'bob')));
      expect(y(tester, 'bob'), lessThan(y(tester, 'CHATS')));
      expect(y(tester, 'CHATS'), lessThan(y(tester, 'carol')));
      // One pair of answers: Bob's. Carol is a contact and has none.
      expect(find.text('Accept'), findsOneWidget);
      expect(find.text('Block'), findsOneWidget);

      await tester.tap(find.text('Accept'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();

      expect(server.added.single['username'], 'bob');
      expect(find.text('bob is now in your contacts.'), findsOneWidget);
      expect(find.text('Accept'), findsNothing);
      expect(find.text('REQUESTS'), findsNothing, reason: 'no heading over nothing');
    });

    testWidgets('with no request there are no headings', (tester) async {
      final server = ContactsServer([
        {'id': 'account-carol', 'username': 'carol'},
      ]);
      final state = await aliceWith(server);
      wrote(state, 'carol');
      await tester.runAsync(state.conversations.refreshContacts);

      await tester.pumpWidget(wrap(const ChatsScreen(), state));
      await tester.pumpAndSettle();

      expect(find.text('carol'), findsOneWidget);
      expect(find.text('REQUESTS'), findsNothing);
      expect(find.text('CHATS'), findsNothing);
      expect(find.text('Accept'), findsNothing);
    });

    testWidgets('blocking asks first, and takes the chat with it', (tester) async {
      final server = ContactsServer();
      final state = await aliceWith(server);
      wrote(state, 'bob');
      await tester.runAsync(state.conversations.refreshContacts);

      await tester.pumpWidget(wrap(const ChatsScreen(), state));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Block'));
      await tester.pumpAndSettle();
      expect(find.text('Block bob?'), findsOneWidget);
      expect(server.blocked, isEmpty, reason: 'nothing happens before the answer');

      await tester.tap(find.widgetWithText(FilledButton, 'Block'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();

      expect(server.blocked, ['account-bob']);
      expect(find.text('hallo von bob'), findsNothing);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('the chat says what the sender has not been told, until it is answered',
        (tester) async {
      final server = ContactsServer();
      final state = await aliceWith(server);
      wrote(state, 'bob');
      await tester.runAsync(state.conversations.refreshContacts);

      await tester.pumpWidget(
        wrap(const ChatScreen(accountId: 'account-bob', title: 'bob'), state),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('chat-contact-request')), findsOneWidget);
      expect(
        find.text(
          'bob is not in your contacts. Until you accept or reply, they are not told '
          'that this arrived or that you read it.',
        ),
        findsOneWidget,
      );

      await tester.tap(find.text('Accept'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pumpAndSettle();

      expect(server.added.single['username'], 'bob');
      expect(find.byKey(const Key('chat-contact-request')), findsNothing);
      await tester.pump(const Duration(seconds: 1));
    });

    testWidgets('a contact\'s chat has no such banner', (tester) async {
      final server = ContactsServer([ContactsServer.bob]);
      final state = await aliceWith(server);
      wrote(state, 'bob');
      await tester.runAsync(state.conversations.refreshContacts);

      await tester.pumpWidget(
        wrap(const ChatScreen(accountId: 'account-bob', title: 'bob'), state),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('chat-contact-request')), findsNothing);
      await tester.pump(const Duration(seconds: 1));
    });
  });
}
