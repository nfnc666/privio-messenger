import 'package:flutter_test/flutter_test.dart';
import 'package:privio/calls/call.dart';
import 'package:privio/core/secure_store.dart';
import 'package:privio/services/call_service.dart';

import 'support/fake_call_peer.dart';
import 'support/fake_server.dart';

/// Calls with somebody who uses Privio on two devices. Both ring; one is
/// picked up. Everything the other one says after that — that nobody
/// answered, that the call was declined there — is about its own ringing.
void main() {
  late FakeServer server;
  late Participant alice;
  late Participant phone;
  late Participant tablet;
  late Map<Participant, CallService> calls;
  late Map<Participant, List<FakeCallPeer>> peers;

  setUp(() async {
    server = FakeServer();
    alice = Participant('alice', 'account-alice', 1);
    phone = Participant('bob', 'account-bob', 1);
    tablet = Participant('bob', 'account-bob', 2);
    calls = {};
    peers = {};
    for (final who in [alice, phone, tablet]) {
      await who.join(server);
      peers[who] = [];
      calls[who] = CallService(
        messaging: who.messaging,
        peers: (_) {
          final peer = FakeCallPeer();
          peers[who]!.add(peer);
          return peer;
        },
        lookUp: (id) async => CallParty(
          accountId: id,
          username: id == 'account-alice' ? 'alice' : 'bob',
        ),
        store: InMemorySecureStore(),
      );
    }
  });

  tearDown(() {
    for (final service in calls.values) {
      service.dispose();
    }
  });

  Future<void> settle() async {
    var quiet = 0;
    for (var round = 0; round < 30 && quiet < 3; round++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
      var moved = false;
      for (final who in calls.keys) {
        for (final incoming in (await who.messaging.receive()).messages) {
          final signal = incoming.payload.call;
          if (signal == null) continue;
          moved = true;
          await calls[who]!.handleSignal(
            incoming.senderAccountId,
            signal,
            sentAt: incoming.receivedAt,
            senderIdentityKey: incoming.senderIdentityKey,
            senderTrust: incoming.senderTrust,
            senderDeviceIndex: incoming.senderDeviceIndex,
          );
        }
      }
      quiet = moved ? 0 : quiet + 1;
    }
  }

  Future<void> connected() async {
    await calls[alice]!.place(const CallParty(accountId: 'account-bob', username: 'bob'));
    await settle();
    expect(calls[phone]!.current?.state, CallState.ringing);
    expect(calls[tablet]!.current?.state, CallState.ringing);
    await calls[phone]!.accept();
    await settle();
    peers[alice]!.last.connect();
    peers[phone]!.last.connect();
    await settle();
    expect(calls[alice]!.current!.state, CallState.connected);
  }

  test('declining on the second device leaves the call on the first alone', () async {
    await connected();
    await calls[tablet]!.decline();
    await settle();
    expect(calls[alice]!.current!.state, CallState.connected);
    expect(calls[alice]!.failure, isNull);
    expect(calls[phone]!.current!.state, CallState.connected);
  });

  test('the second device giving up ringing does not end the call either', () async {
    await connected();
    await calls[tablet]!.hangUp();
    await settle();
    expect(calls[alice]!.current!.state, CallState.connected);
    expect(calls[alice]!.failure, isNull);
  });

  test('picking up on both is one call, with whoever was first', () async {
    await calls[alice]!.place(const CallParty(accountId: 'account-bob', username: 'bob'));
    await settle();
    await calls[phone]!.accept();
    await calls[tablet]!.accept();
    await settle();
    expect(calls[alice]!.current!.state, CallState.connecting);
    expect(calls[alice]!.failure, isNull);
  });
}
