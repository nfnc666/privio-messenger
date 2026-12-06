import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:privio/core/api_client.dart';
import 'package:privio/core/secure_store.dart';
import 'package:privio/crypto/sealed_sender.dart';
import 'package:privio/media/attachment.dart';
import 'package:privio/services/messaging_service.dart';
import 'package:privio/services/sealed_sender_service.dart';

import 'sealed_sender_crypto_test.dart' show aliceId, bobId;
import 'sealed_sender_service_test.dart' show Account, FakeServer;

/// Sealed sender in groups, end to end: three accounts in one group, against
/// a fake that behaves like `POST /v1/messages/sealed/group/:id` where it
/// matters. It takes no session, wants every member's access key combined,
/// wants a copy for every device of every member, the sender's own included,
/// and stores no sender.

const carolId = '5c3f1e7a-2b4d-4e8f-9a1c-7d6e5f4a3b2c';
const groupId = 'group-1';

class GroupServer {
  GroupServer(this.inner);

  final FakeServer inner;
  final List<Account> members = [];
  final List<Map<String, String>> sealedHeaders = [];
  int ordinaryGroupSends = 0;

  /// Accounts the server lists as members, which can differ from who holds
  /// the keys: a removed member still knows everybody's profile key.
  late Set<String> listedMembers;

  Account? _byToken(String? auth) => auth == null
      ? null
      : members.where((a) => 'Bearer ${a.username}' == auth).firstOrNull;

  http.Response _json(int status, Object body) =>
      http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

  http.Client clientFor(String token) {
    final fallback = inner.clientFor(token);
    return MockClient((request) async {
      final path = request.url.path;
      final auth = request.headers['authorization'];
      final me = _byToken(auth);

      if (request.method == 'POST' && path == '/v1/messages/sealed/group/$groupId') {
        if (auth != null) return _json(400, {'error': 'do_not_identify', 'message': ''});
        sealedHeaders.add(Map.of(request.headers));
        final listed = members.where((m) => listedMembers.contains(m.accountId)).toList();
        final keys = [for (final m in listed) inner.accessKeys[m.accountId]];
        if (keys.any((k) => k == null)) {
          return _json(401, {'error': 'unidentified_access_denied', 'message': ''});
        }
        final combined = Uint8List(16);
        for (final key in keys) {
          final bytes = base64Decode(key!);
          for (var i = 0; i < 16; i++) {
            combined[i] ^= bytes[i];
          }
        }
        if (base64Encode(combined) != request.headers['unidentified-access-key']) {
          return _json(401, {'error': 'unidentified_access_denied', 'message': ''});
        }
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        final copies = [for (final m in body['messages'] as List<dynamic>) m as Map<String, dynamic>];
        final expected = {for (final m in listed) m.device.deviceId};
        final provided = {for (final c in copies) c['deviceId'] as String};
        if (expected.length != provided.length || !expected.containsAll(provided)) {
          return _json(409, {
            'error': 'device_mismatch',
            'message': '',
            'missingDevices': expected.difference(provided).toList(),
            'extraDevices': provided.difference(expected).toList(),
          });
        }
        for (final copy in copies) {
          inner.enqueue(copy['deviceId'] as String, {
            'type': 'sealed',
            'content': copy['content'],
            'groupId': groupId,
          });
        }
        return _json(202, {'accepted': true, 'deliveredTo': copies.length});
      }
      if (me != null && request.method == 'POST' && path == '/v1/messages/group/$groupId') {
        ordinaryGroupSends += 1;
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        for (final raw in body['messages'] as List<dynamic>) {
          final copy = raw as Map<String, dynamic>;
          inner.enqueue(copy['deviceId'] as String, {
            'type': copy['type'],
            'content': copy['content'],
            'senderAccountId': me.accountId,
            'senderDeviceIndex': me.device.deviceIndex,
            'groupId': groupId,
          });
        }
        return _json(202, {'deliveredTo': (body['messages'] as List).length});
      }
      if (me != null && request.method == 'GET' && path == '/v1/groups/$groupId/devices') {
        return _json(200, {
          'devices': [
            for (final m in members)
              if (m != me && listedMembers.contains(m.accountId))
                {
                  'deviceId': m.device.deviceId,
                  'accountId': m.accountId,
                  'username': m.username,
                  'deviceIndex': m.device.deviceIndex,
                  'registrationId': inner.keys.bundleFor(m.accountId, 1)['registrationId'],
                },
          ],
        });
      }
      if (me != null && request.method == 'GET' && path == '/v1/groups/$groupId') {
        return _json(200, {
          'members': [for (final id in listedMembers) {'id': id}],
        });
      }
      if (me != null && request.method == 'GET' && path == '/v1/devices') {
        return _json(200, {
          'devices': [
            {'id': me.device.deviceId, 'current': true},
          ],
        });
      }
      final copy = http.Request(request.method, request.url)
        ..headers.addAll(request.headers)
        ..bodyBytes = request.bodyBytes;
      return fallback.send(copy).then(http.Response.fromStream);
    });
  }
}

class Member {
  Member(this.server, this.account) {
    api = PrivioApiClient(baseUrl: Uri.parse('https://api.test'), client: server.clientFor(account.username))
      ..useToken(account.username);
    messaging = MessagingService(api: api, crypto: account.device.crypto)..identifyAs(account.username);
    sealed = SealedSenderService(api: api, crypto: account.device.crypto, store: InMemorySecureStore());
    messaging.sealedSender = sealed;
  }

  final GroupServer server;
  final Account account;
  late final PrivioApiClient api;
  late final MessagingService messaging;
  late final SealedSenderService sealed;

  List<Map<String, dynamic>> get queue => server.inner.queues[account.device.deviceId]!;
}

void main() {
  late GroupServer server;
  late Member alice;
  late Member bob;
  late Member carol;

  setUpAll(() async => expect(await SealedSender.load(), isTrue));

  setUp(() async {
    final inner = FakeServer();
    server = GroupServer(inner);
    final accounts = [
      await inner.join('alice', aliceId),
      await inner.join('bob', bobId),
      await inner.join('carol', carolId),
    ];
    server.members.addAll(accounts);
    server.listedMembers = {aliceId, bobId, carolId};
    alice = Member(server, accounts[0]);
    bob = Member(server, accounts[1]);
    carol = Member(server, accounts[2]);
    for (final m in [alice, bob, carol]) {
      await m.sealed.start(m.account.accountId);
    }
  });

  /// [who] holds every other member's profile key, as after they have all
  /// written in the group.
  Future<void> knowsEveryone(Member who) async {
    final keys = {
      for (final m in [alice, bob, carol]) m.account.accountId: await m.account.device.crypto.profileKey(),
    };
    who.messaging.profileKeyOf = (id) => keys[id];
  }

  test('goes sealed, reaches everybody from the right person, and names nobody to the server',
      () async {
    await knowsEveryone(alice);
    await alice.messaging.sendPayloadToGroup(groupId, const MessagePayload.text('hallo alle', clientId: 'g1'));

    expect(server.ordinaryGroupSends, 0);
    expect(server.sealedHeaders.single.containsKey('authorization'), isFalse);
    for (final m in [bob, carol]) {
      final envelope = m.queue.single;
      expect(envelope['type'], 'sealed');
      expect(envelope.containsKey('senderAccountId'), isFalse, reason: 'the server learned the sender');

      final received = await m.messaging.receive();
      expect(received.failures, isEmpty);
      final message = received.messages.single;
      expect(message.senderAccountId, aliceId);
      expect(message.groupId, groupId);
      expect(message.payload.body, 'hallo alle');
    }
  });

  test('the sender’s own device gets a copy like everybody, and drops it unseen', () async {
    await knowsEveryone(alice);
    await alice.messaging.sendPayloadToGroup(groupId, const MessagePayload.text('hallo'));

    final own = alice.queue.single;
    final theirs = bob.queue.single;
    expect(own['type'], 'sealed');
    expect(
      base64Decode(own['content'] as String).length,
      base64Decode(theirs['content'] as String).length,
      reason: 'a copy of another length would tell the server whose it is',
    );

    final received = await alice.messaging.receive();
    expect(received.messages, isEmpty);
    expect(received.failures, isEmpty, reason: 'its own copy is not an error to show');
    expect(alice.queue, isEmpty, reason: 'it was not acknowledged');
  });

  test('another device’s random bytes are not mistaken for an own copy', () async {
    server.inner.enqueue(alice.account.device.deviceId, {
      'type': 'sealed',
      'groupId': groupId,
      'content': base64Encode(Uint8List.fromList(List.generate(300, (i) => i % 251))),
    });
    final received = await alice.messaging.receive();
    expect(received.failures, hasLength(1));
  });

  test('without every member’s profile key it goes the ordinary way', () async {
    final bobsKey = await bob.account.device.crypto.profileKey();
    alice.messaging.profileKeyOf = (id) => id == bobId ? bobsKey : null;
    await alice.messaging.sendPayloadToGroup(groupId, const MessagePayload.text('hallo'));

    expect(server.sealedHeaders, isEmpty);
    expect(server.ordinaryGroupSends, 1);
    expect(bob.queue.single['senderAccountId'], aliceId);
  });

  test('a refused key falls back, and is not tried again for a while', () async {
    await knowsEveryone(alice);
    server.inner.accessKeys.remove(carolId);
    await alice.messaging.sendPayloadToGroup(groupId, const MessagePayload.text('eins'));
    await alice.messaging.sendPayloadToGroup(groupId, const MessagePayload.text('zwei'));

    expect(server.sealedHeaders, hasLength(1));
    expect(server.ordinaryGroupSends, 2);
  });

  test('somebody removed from the group is dropped, though they still hold every key', () async {
    await knowsEveryone(carol);
    // The server already lists Carol as gone; her copy of the keys is old.
    server.listedMembers = {aliceId, bobId, carolId};
    await carol.messaging.sendPayloadToGroup(groupId, const MessagePayload.text('noch da?'));
    server.listedMembers = {aliceId, bobId};

    final received = await bob.messaging.receive();
    expect(received.messages, isEmpty);
    expect(received.failures, isEmpty);
    expect(bob.queue, isEmpty);
  });

  test('a timer change stays identified: the server checks the sender’s role', () async {
    await knowsEveryone(alice);
    await alice.messaging.sendPayloadToGroup(
      groupId,
      const MessagePayload.timerChange(3600),
    );
    expect(server.sealedHeaders, isEmpty);
    expect(server.ordinaryGroupSends, 1);
  });
}
