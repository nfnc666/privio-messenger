import 'package:flutter_test/flutter_test.dart';
import 'package:privio/core/conversation_controller.dart';
import 'package:privio/data/message_store.dart';

import 'contact_requests_test.dart' show ContactsServer;
import 'deletion_test.dart' show buildServices, storeWith, text;

/// A stranger who writes under the name of one of your contacts.
///
/// A display name is free text, and the `@username` that cannot be forged is
/// the part nobody reads while the name above it is one they know. So a
/// request from somebody carrying a contact's name says so, in words.
const _mara = {'id': 'account-mara', 'username': 'mara.l', 'displayName': 'Mara Lindqvist'};

Future<ConversationController> _requestFrom(
  String? displayName, {
  bool answered = false,
  List<Map<String, Object?>> contacts = const [_mara],
}) async {
  final store = storeWith([text('t1'), if (answered) text('m1', isMine: true)])
    ..upsertUser(KnownUser(accountId: 'account-bob', username: 'bob', displayName: displayName));
  final (services, _) = await buildServices(store, client: ContactsServer([...contacts]).client);
  final controller = ConversationController(services)..accountId = 'account-alice';
  addTearDown(controller.stop);
  await controller.refreshContacts();
  return controller;
}

void main() {
  test('the same name as a contact is called out, with who it really is', () async {
    final controller = await _requestFrom('Mara Lindqvist');
    final clash = controller.lookalikeOf('account-bob');
    expect(clash?.contact, 'Mara Lindqvist');
    expect(clash?.username, 'bob');
    expect(controller.chats.single.lookalikeOf?.username, 'bob', reason: 'the list row says it too');
  });

  test('so is one that only reads the same', () async {
    for (final forged in ['mara  lindqvist', 'MARA LINDQVIST', 'Mara_Lindqvist', 'Mara L1ndqvist', 'Mara.L']) {
      final controller = await _requestFrom(forged);
      expect(controller.lookalikeOf('account-bob'), isNotNull, reason: forged);
    }
  });

  test('a stranger with a name of their own is just a stranger', () async {
    for (final own in ['Bob Brandt', 'Maria Lindqvist', null]) {
      final controller = await _requestFrom(own);
      expect(controller.isRequest('account-bob'), isTrue);
      expect(controller.lookalikeOf('account-bob'), isNull, reason: '$own');
    }
  });

  test('once answered it is no longer a request, and nothing is said', () async {
    final controller = await _requestFrom('Mara Lindqvist', answered: true);
    expect(controller.lookalikeOf('account-bob'), isNull);
  });

  test('the contact themselves is never their own look-alike', () async {
    final controller = await _requestFrom(
      'Bob',
      contacts: [
        {'id': 'account-bob', 'username': 'bob', 'displayName': 'Bob'},
      ],
    );
    expect(controller.lookalikeOf('account-bob'), isNull);
  });
}
