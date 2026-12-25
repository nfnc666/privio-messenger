import 'package:flutter_test/flutter_test.dart';
import 'package:privio/calls/call.dart';
import 'package:privio/calls/call_peer.dart';
import 'package:privio/calls/call_security.dart';
import 'package:privio/calls/call_signal.dart';
import 'package:privio/calls/group_call.dart';
import 'package:privio/core/failure.dart';
import 'package:privio/core/secure_store.dart';
import 'package:privio/crypto/privio_crypto.dart';
import 'package:privio/crypto/safety_number.dart';
import 'package:privio/media/attachment.dart';
import 'package:privio/network/proxy_config.dart';
import 'package:privio/network/proxy_controller.dart';
import 'package:privio/services/call_service.dart';
import 'package:privio/services/group_call_service.dart';

import 'support/fake_group_media.dart';
import 'support/fake_sdp.dart';
import 'support/fake_server.dart';

const newsGroup = 'group-news';

/// One device in the room: real libsignal, a real pair of call services wired
/// the way [PrivioServices] wires them, and a microphone that is not one.
class End {
  End(this.who);

  final Participant who;
  final List<FakeGroupMedia> media = [];
  late final GroupCallService calls;
  late final CallService ordinary;
  int membershipAsked = 0;

  ActiveGroupCall? get call => calls.current;
  FakeGroupMedia get microphone => media.last;

  /// Who this device shows as connected.
  Set<String> get connectedTo => {
        for (final member in call?.members ?? const <GroupCallMember>[])
          if (member.state == GroupLinkState.connected) member.party.username,
      };

  GroupCallMember member(String username) =>
      call!.members.firstWhere((m) => m.party.username == username);
}

void main() {
  late FakeServer server;
  late List<End> ends;
  late List<CallParty> members;
  late Map<String, VerificationState> verified;
  late DateTime Function() clock;

  String Function(String, String)? sdpOf;
  CallPeerException? microphoneFails;

  /// Signals as they arrive, for the tests that look at the traffic.
  late List<(String from, String to, GroupCallSignal signal)> seen;

  Future<End> join(
    String username, {
    int device = 1,
    bool member = true,
    Duration ring = const Duration(seconds: 45),
    Duration answer = const Duration(seconds: 20),
    Duration link = const Duration(seconds: 30),
  }) async {
    final id = 'account-$username';
    final end = End(Participant(username, id, device));
    await end.who.join(server);
    end.ordinary = CallService(
      messaging: end.who.messaging,
      peers: (_) => throw StateError('no call between two in this test'),
      lookUp: (id) async => members.where((p) => p.accountId == id).firstOrNull,
      store: InMemorySecureStore(),
    );
    end.calls = GroupCallService(
      send: (to, signal) => end.who.messaging.sendPayload(to, MessagePayload.callSignal(signal)),
      tellOwnDevices: (groupId, signal) => end.who.messaging.tellOwnDevices(
        conversationId: groupId,
        isGroup: true,
        payload: MessagePayload.callSignal(signal),
      ),
      media: () {
        final media = FakeGroupMedia(failsWith: microphoneFails, sdpOf: sdpOf);
        end.media.add(media);
        return media;
      },
      membersOf: (groupId) async {
        end.membershipAsked += 1;
        if (groupId != newsGroup) throw StateError('no such group');
        return [...members];
      },
      self: () async => id,
      nameOf: (_) => 'PrivioNews',
      verificationOf: (id) async => verified[id] ?? VerificationState.unverified,
      requireVerified: () => end.ordinary.requireVerified,
      busyElsewhere: () => end.ordinary.current?.isLive ?? false,
      record: end.ordinary.record,
      iceServers: () => const [
        {'urls': 'turn:relay.example'},
      ],
      ringTimeout: ring,
      answerTimeout: answer,
      linkTimeout: link,
      now: () => clock(),
    );
    end.ordinary.busyElsewhere = () => end.calls.isLive;
    ends.add(end);
    if (member && !members.any((p) => p.accountId == id)) {
      members.add(CallParty(accountId: id, username: username));
    }
    return end;
  }

  /// Hands everything that is queued to whoever it is for, until nothing is.
  Future<void> settle({bool connect = true}) async {
    var quiet = 0;
    for (var round = 0; round < 60 && quiet < 3; round++) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
      var moved = false;
      for (final end in [...ends]) {
        for (final incoming in (await end.who.messaging.receive()).messages) {
          final sync = incoming.payload.sync?.inner.call?.group;
          if (sync != null) {
            moved = true;
            await end.calls.handledElsewhere(sync);
            continue;
          }
          final signal = incoming.payload.call?.group;
          if (signal == null) continue;
          moved = true;
          seen.add((incoming.senderAccountId, end.who.accountId, signal));
          await end.calls.handle(
            incoming.senderAccountId,
            signal,
            sentAt: incoming.receivedAt,
            senderIdentityKey: incoming.senderIdentityKey,
            senderTrust: incoming.senderTrust,
            senderDeviceIndex: incoming.senderDeviceIndex,
          );
        }
      }
      if (connect) connectAll([for (final end in ends) ...end.media]);
      quiet = moved ? 0 : quiet + 1;
    }
  }

  /// Waits for something to happen rather than for a time to pass: how long
  /// real encryption takes is a matter of the machine this runs on.
  Future<void> until(bool Function() done, String what) async {
    for (var i = 0; i < 1500; i++) {
      if (done()) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    fail('timed out waiting until $what');
  }

  late End anna;
  late End ben;
  late End cora;

  setUp(() async {
    server = FakeServer();
    ends = [];
    members = [];
    verified = {};
    seen = [];
    sdpOf = null;
    microphoneFails = null;
    clock = DateTime.now;
    anna = await join('anna');
    ben = await join('ben');
    cora = await join('cora');
  });

  tearDown(() {
    for (final end in ends) {
      end.calls.dispose();
      end.ordinary.dispose();
    }
  });

  Future<void> threeInACall() async {
    await ben.calls.start(newsGroup);
    await settle();
    await anna.calls.accept();
    await cora.calls.accept();
    await settle();
  }

  group('three people', () {
    test('it rings with the name of the group and who is in it', () async {
      await ben.calls.start(newsGroup);
      expect(ben.call!.state, GroupCallState.waiting);
      await settle();
      for (final end in [anna, cora]) {
        expect(end.call!.state, GroupCallState.ringing);
        expect(end.call!.name, 'PrivioNews');
        expect(end.call!.members.map((m) => m.party.username), ['ben']);
        expect(end.media, isEmpty, reason: 'ringing does not open a microphone');
      }
    });

    test('everybody is connected to everybody, once', () async {
      await threeInACall();
      expect(anna.connectedTo, {'ben', 'cora'});
      expect(ben.connectedTo, {'anna', 'cora'});
      expect(cora.connectedTo, {'anna', 'ben'});
      for (final end in ends) {
        expect(end.call!.state, GroupCallState.connected);
        expect(end.media, hasLength(1), reason: 'one microphone, whoever it goes to');
        expect(end.microphone.up, hasLength(2));
        expect(end.microphone.peers.first.iceServers.single['urls'], 'turn:relay.example');
      }
      final offers = [
        for (final (from, to, signal) in seen)
          if (signal.action == GroupCallAction.offer) '$from>$to',
      ];
      expect(offers, hasLength(3), reason: 'one connection a pair');
      expect(
        offers.every((o) => o.split('>').first.compareTo(o.split('>').last) < 0),
        isTrue,
        reason: 'the one that sorts first starts it',
      );
    });

    test('nothing of it is readable on the way', () async {
      await ben.calls.start(newsGroup);
      await settle();
      await anna.calls.accept();
      final wire = server.envelopes.map((e) => '${e['content']}').join();
      expect(server.envelopes, isNotEmpty);
      for (final secret in ['g-join', newsGroup, 'fingerprint', ben.call!.id]) {
        expect(wire, isNot(contains(secret)));
      }
    });

    test('one leaves, the others go on, and the microphone stays open', () async {
      await threeInACall();
      await anna.calls.leave();
      await settle();
      expect(anna.call!.isLive, isFalse);
      expect(anna.microphone.closed, isTrue);
      expect(anna.microphone.up, isEmpty);
      expect(ben.connectedTo, {'cora'});
      expect(ben.microphone.isOpen, isTrue);
      expect(ben.call!.isLive, isTrue);
      await cora.calls.leave();
      await settle();
      expect(ben.call!.isLive, isFalse, reason: 'nobody left to talk to');
      expect(ben.microphone.closed, isTrue);
      expect(ben.ordinary.history.single.isGroup, isTrue);
      expect(ben.ordinary.history.single.accountId, newsGroup);
    });

    test('somebody who said no can still come in, and is met by everybody', () async {
      await ben.calls.start(newsGroup);
      await settle();
      await cora.calls.decline();
      await anna.calls.accept();
      await settle();
      expect(cora.call!.isLive, isFalse);
      expect(ben.connectedTo, {'anna'});
      expect(cora.calls.othersInCall(newsGroup), 2);

      await cora.calls.join(newsGroup);
      expect(cora.calls.othersInCall(newsGroup), 0, reason: 'nothing to join: it is in it');
      await settle();
      expect(cora.connectedTo, {'anna', 'ben'});
      expect(anna.connectedTo, {'ben', 'cora'});
    });

    test('starting one where one is on is coming into it', () async {
      await ben.calls.start(newsGroup);
      await settle();
      await cora.calls.decline();
      await cora.calls.start(newsGroup);
      expect(cora.call!.id, ben.call!.id);
    });

    test('leaving and coming back is a new connection, not half of an old one', () async {
      await threeInACall();
      await anna.calls.leave();
      await settle();
      await anna.calls.join(newsGroup);
      await settle();
      expect(anna.connectedTo, {'ben', 'cora'});
      expect(ben.connectedTo, {'anna', 'cora'});
      expect(ben.microphone.up, hasLength(2));
    });

    test('muting is one switch for everybody', () async {
      await threeInACall();
      await ben.calls.toggleMute();
      expect(ben.microphone.muted, isTrue);
      expect(ben.call!.muted, isTrue);
      await ben.calls.toggleSpeaker();
      expect(ben.microphone.speakerOn, isTrue);
    });
  });

  group('the paths', () {
    test('go out together, and only after the description they belong to', () async {
      await threeInACall();
      final peer = anna.microphone.up.first;
      seen.clear();
      // Found one after the other, as they are, and not all in one go.
      for (var i = 0; i < 10; i++) {
        peer.offerCandidate('path-$i');
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      List<List<String>> batches() => [
            for (final (_, _, signal) in seen)
              if (signal.action == GroupCallAction.ice) signal.candidates,
          ];
      for (var i = 0; i < 100 && batches().expand((b) => b).length < 10; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await settle();
      }
      expect(batches().expand((b) => b), [for (var i = 0; i < 10; i++) 'path-$i']);
      // One, unless the machine is so slow that the ten took longer to find
      // than a batch is held for.
      expect(batches().length, lessThan(5));
      final got = [
        for (final end in [ben, cora])
          for (final p in end.microphone.up) ...p.remoteCandidates,
      ];
      expect(got, batches().expand((b) => b));
    });

    test('are taken from the person at the other end and nobody else', () async {
      await threeInACall();
      await ben.calls.handle(
        'account-anna',
        GroupCallSignal(
          callId: ben.call!.id,
          groupId: newsGroup,
          action: GroupCallAction.ice,
          candidates: const ['somewhere-else'],
        ),
        senderIdentityKey: 'not-the-key-anna-has',
        senderDeviceIndex: 1,
      );
      expect(ben.microphone.up.expand((p) => p.remoteCandidates), isEmpty);
    });
  });

  group('who may be in it', () {
    test('somebody outside the group rings nobody', () async {
      final mallory = await join('mallory', member: false);
      for (final to in ['anna', 'ben', 'cora']) {
        await mallory.who.messaging.sendPayload(
          to,
          MessagePayload.callSignal(
            CallSignal.forGroup(
              const GroupCallSignal(callId: 'made-up', groupId: newsGroup, action: GroupCallAction.ring),
            ),
          ),
        );
      }
      await settle();
      for (final end in [anna, ben, cora]) {
        expect(end.call, isNull);
        expect(end.calls.othersInCall(newsGroup), 0);
        expect(end.ordinary.history, isEmpty);
      }
    });

    test('and cannot come into a call by knowing its id', () async {
      await threeInACall();
      final mallory = await join('mallory', member: false);
      await mallory.who.messaging.sendPayload(
        'ben',
        MessagePayload.callSignal(
          CallSignal.forGroup(
            GroupCallSignal(callId: ben.call!.id, groupId: newsGroup, action: GroupCallAction.join),
          ),
        ),
      );
      await mallory.who.messaging.sendPayload(
        'ben',
        MessagePayload.callSignal(
          CallSignal.forGroup(
            GroupCallSignal(
              callId: ben.call!.id,
              groupId: newsGroup,
              action: GroupCallAction.offer,
              sdp: fakeSdp(),
            ),
          ),
        ),
      );
      await settle();
      expect(ben.connectedTo, {'anna', 'cora'});
      expect(ben.call!.members, hasLength(2));
    });

    test('somebody taken out of the group does not get back in', () async {
      await threeInACall();
      await cora.calls.leave();
      await settle();
      members.removeWhere((p) => p.username == 'cora');
      final id = ben.call!.id;
      seen.clear();
      for (final to in ['anna', 'ben']) {
        await cora.who.messaging.sendPayload(
          to,
          MessagePayload.callSignal(
            CallSignal.forGroup(
              GroupCallSignal(callId: id, groupId: newsGroup, action: GroupCallAction.join),
            ),
          ),
        );
      }
      await settle();
      expect(ben.connectedTo, {'anna'});
      expect(anna.connectedTo, {'ben'});
      // Not met either: no answer, no offer, nothing that says who is in it.
      expect(seen.where((s) => s.$2 == 'account-cora'), isEmpty);
      expect(ben.call!.members.map((m) => m.party.username), isNot(contains('cora')));
    });

    test('the group is asked for when somebody comes in, not with every signal', () async {
      await threeInACall();
      final asked = ben.membershipAsked;
      expect(asked, lessThanOrEqualTo(3), reason: 'once to start, once for each arrival');
      for (final peer in anna.microphone.up) {
        peer.offerCandidate('path');
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await settle();
      expect(ben.membershipAsked, asked);
    });

    test('a key that was swapped is not connected, and the rest goes on', () async {
      await ben.calls.start(newsGroup);
      await settle();
      await cora.calls.accept();
      await settle();
      await ben.calls.handle(
        'account-anna',
        GroupCallSignal(callId: ben.call!.id, groupId: newsGroup, action: GroupCallAction.join),
        senderIdentityKey: 'a-key-that-took-its-place',
        senderTrust: PeerTrust.replaced,
        senderDeviceIndex: 1,
      );
      expect(ben.member('anna').state, GroupLinkState.lost);
      expect(ben.member('anna').refusal, CallRefusal.identityChanged);
      expect(ben.connectedTo, {'cora'});
      expect(ben.call!.isLive, isTrue);
      expect(ben.calls.failure, isNull, reason: 'it is said beside the person, not over the call');
    });

    test('another key for the same device in the middle of it is refused', () async {
      await threeInACall();
      await ben.calls.handle(
        'account-anna',
        GroupCallSignal(
          callId: ben.call!.id,
          groupId: newsGroup,
          action: GroupCallAction.offer,
          sdp: fakeSdp(fingerprint: 'sha-256 11:22'),
        ),
        senderIdentityKey: 'another-key',
        senderDeviceIndex: 1,
      );
      expect(ben.member('anna').refusal, CallRefusal.identityChanged);
      expect(ben.connectedTo, {'cora'});
    });

    test('a swapped key does not ring, and the phone says why', () async {
      await anna.calls.handle(
        'account-ben',
        const GroupCallSignal(callId: 'one', groupId: newsGroup, action: GroupCallAction.ring),
        senderIdentityKey: 'a-key-that-took-its-place',
        senderTrust: PeerTrust.replaced,
        senderDeviceIndex: 1,
      );
      expect(anna.call, isNull);
      expect(anna.calls.failure!.kind, FailureKind.callIdentityChanged);
      expect(anna.ordinary.history.single.ending, CallEnding.failed);
    });
  });

  group('only people somebody has checked', () {
    test('a call is not started with somebody who is not', () async {
      await ben.ordinary.setRequireVerified(true);
      verified = {'account-anna': VerificationState.verified};
      await ben.calls.start(newsGroup);
      expect(ben.call, isNull);
      expect(ben.media, isEmpty);
      expect(server.envelopes, isEmpty);
      expect(ben.calls.failure!.kind, FailureKind.callNotVerified);
      expect(ben.calls.failure!.detail, 'cora');
    });

    test('and does not ring from somebody who is not', () async {
      await anna.ordinary.setRequireVerified(true);
      await ben.calls.start(newsGroup);
      await settle();
      expect(anna.call, isNull);
      expect(anna.calls.failure!.kind, FailureKind.callNotVerified);
      expect(cora.call!.state, GroupCallState.ringing);
    });

    test('a number that no longer matches stops it, switch or no switch', () async {
      verified = {'account-cora': VerificationState.changed};
      await ben.calls.start(newsGroup);
      expect(ben.call, isNull);
      expect(ben.calls.failure!.kind, FailureKind.callIdentityChanged);
    });

    test('verified is said only when everybody is', () async {
      verified = {'account-anna': VerificationState.verified};
      await threeInACall();
      expect(ben.member('anna').security, CallSecurity.verified);
      expect(ben.member('cora').security, CallSecurity.encrypted);
      expect(ben.call!.allVerified, isFalse);
      await cora.calls.leave();
      await settle();
      expect(ben.call!.allVerified, isTrue);
    });
  });

  group('what a connection has to look like', () {
    test('plain sound is refused, whoever offers it', () async {
      await ben.calls.start(newsGroup);
      await settle();
      sdpOf = (kind, fingerprint) =>
          fakeSdp(kind: kind, fingerprint: fingerprint, proto: 'RTP/AVP');
      await anna.calls.accept();
      await settle();
      expect(anna.connectedTo, isEmpty);
      expect(ben.connectedTo, isEmpty);
      expect(
        seen.where((s) => s.$3.action == GroupCallAction.offer),
        isEmpty,
        reason: 'anna would offer it, and does not send what she would not take',
      );
    });

    test('an offer from the one who should be waiting for it is let go', () async {
      await threeInACall();
      final before = ben.microphone.peers.length;
      // Ben sorts before Cora, so between them the offer is his to make.
      await cora.who.messaging.sendPayload(
        'ben',
        MessagePayload.callSignal(
          CallSignal.forGroup(
            GroupCallSignal(
              callId: ben.call!.id,
              groupId: newsGroup,
              action: GroupCallAction.offer,
              sdp: fakeSdp(fingerprint: 'sha-256 ${List.filled(32, 'AB').join(':')}'),
            ),
          ),
        ),
      );
      await settle();
      expect(ben.microphone.peers, hasLength(before));
      expect(ben.connectedTo, {'anna', 'cora'});
    });

    test('and is refused when it arrives', () async {
      await threeInACall();
      final key = (await anna.who.crypto.safetyNumbers(
        localAccountId: 'account-anna',
        remoteAccountId: 'account-ben',
      ));
      expect(key, isNotNull);
      // From anna, over her own session, as a build that would do it.
      await anna.who.messaging.sendPayload(
        'ben',
        MessagePayload.callSignal(
          CallSignal.forGroup(
            GroupCallSignal(
              callId: ben.call!.id,
              groupId: newsGroup,
              action: GroupCallAction.offer,
              sdp: fakeSdp(proto: 'RTP/SAVPF', sdes: true),
            ),
          ),
        ),
      );
      await settle();
      expect(ben.member('anna').refusal, CallRefusal.mediaNotEncrypted);
      expect(ben.connectedTo, {'cora'});
    });
  });

  group('when it cannot be', () {
    test('a group with too many people says how many it takes', () async {
      for (final name in ['dora', 'emil', 'finn', 'gina']) {
        members.add(CallParty(accountId: 'account-$name', username: name));
      }
      expect(members.length, greaterThan(roomFor));
      await ben.calls.start(newsGroup);
      expect(ben.call, isNull);
      expect(ben.calls.failure!.kind, FailureKind.groupCallTooMany);
      expect(ben.media, isEmpty);
    });

    test('nor does such a group ring', () async {
      await ben.calls.start(newsGroup);
      for (final name in ['dora', 'emil', 'finn', 'gina']) {
        members.add(CallParty(accountId: 'account-$name', username: name));
      }
      await settle();
      expect(anna.call, isNull);
    });

    test('nobody else in the group', () async {
      members.removeWhere((p) => p.username != 'ben');
      await ben.calls.start(newsGroup);
      expect(ben.calls.failure!.kind, FailureKind.groupCallNobodyElse);
    });

    test('no microphone: said before anybody’s phone rings', () async {
      microphoneFails = const CallPeerException(
        CallPeerFailure.permissionDenied,
        Failure(FailureKind.callMicrophoneUnavailable),
      );
      await ben.calls.start(newsGroup);
      expect(ben.call!.isLive, isFalse);
      expect(ben.calls.failure!.kind, FailureKind.callMicrophoneUnavailable);
      await settle();
      expect(anna.call, isNull);
    });

    test('through a proxy or Tor there are no calls', () async {
      final before = ProxyController.instance;
      ProxyController.instance = ProxyController(read: () async => null, write: (_) async {});
      addTearDown(() => ProxyController.instance = before);
      await ProxyController.instance.save(
        const ProxyConfig(host: '127.0.0.1', port: 9050, enabled: true),
      );
      expect(ProxyController.instance.blocksCalls, isTrue);
      await ben.calls.start(newsGroup);
      expect(ben.call, isNull);
      expect(ben.media, isEmpty);
      expect(ben.calls.failure!.kind, FailureKind.proxyCallsBlocked);

      await anna.calls.handle(
        'account-ben',
        const GroupCallSignal(callId: 'one', groupId: newsGroup, action: GroupCallAction.ring),
        senderIdentityKey: 'key',
        senderDeviceIndex: 1,
      );
      expect(anna.call, isNull);
    });

    test('a second tap does not start a second call', () async {
      await Future.wait([ben.calls.start(newsGroup), ben.calls.start(newsGroup)]);
      expect(ben.media, hasLength(1));
      await settle();
      expect({for (final (_, _, s) in seen) s.callId}, hasLength(1));
    });
  });

  group('two kinds of call, one microphone', () {
    test('a group does not ring over a call between two', () async {
      await anna.ordinary.handleSignal(
        'account-cora',
        CallSignal(callId: 'pair', action: CallAction.offer, sdp: fakeSdp()),
        senderIdentityKey: 'key-cora',
      );
      expect(anna.ordinary.current!.state, CallState.ringing);
      await ben.calls.start(newsGroup);
      await settle();
      expect(anna.call, isNull);
      expect(anna.calls.othersInCall(newsGroup), 1, reason: 'the chat offers it for as long as it is on');
      expect(anna.ordinary.history.single.wasMissed, isTrue);
      await anna.calls.join(newsGroup);
      expect(anna.call, isNull, reason: 'one at a time');
    });

    test('and a call between two is told busy during one in a group', () async {
      await threeInACall();
      expect(ben.ordinary.isBusy, isTrue);
      await ben.ordinary.handleSignal(
        'account-cora',
        CallSignal(callId: 'pair', action: CallAction.offer, sdp: fakeSdp()),
        senderIdentityKey: 'key-cora',
      );
      expect(ben.ordinary.current, isNull);
      expect(ben.ordinary.history.single.ending, CallEnding.busy);
      expect(ben.connectedTo, {'anna', 'cora'});
    });

    test('a build that knows only calls between two is not disturbed', () async {
      // Such a build reads the action as the end of a call it does not have.
      await anna.ordinary.handleSignal(
        'account-cora',
        CallSignal(callId: 'pair', action: CallAction.offer, sdp: fakeSdp()),
        senderIdentityKey: 'key-cora',
      );
      for (final action in GroupCallAction.values) {
        expect(CallAction.parse(action.wireName), isNull);
        await anna.ordinary.handleSignal(
          'account-cora',
          CallSignal.forGroup(GroupCallSignal(callId: 'g', groupId: newsGroup, action: action)),
          senderIdentityKey: 'key-cora',
        );
      }
      expect(anna.ordinary.current!.state, CallState.ringing);
      expect(anna.ordinary.failure, isNull);
    });
  });

  group('time', () {
    test('nobody comes: it stops ringing everywhere', () async {
      for (final end in ends) {
        end.calls.dispose();
        end.ordinary.dispose();
      }
      ends.clear();
      members.clear();
      server = FakeServer();
      ben = await join('ben', ring: const Duration(milliseconds: 500));
      anna = await join('anna', ring: const Duration(seconds: 45));
      final shown = <GroupCallState?>[];
      anna.calls.addListener(() => shown.add(anna.call?.state));
      await ben.calls.start(newsGroup);
      await settle();
      await until(() => !ben.call!.isLive, 'ben gives up');
      await until(() => ben.ordinary.history.isNotEmpty, 'it is in the list');
      await settle();
      expect(shown.first, GroupCallState.ringing);
      expect(ben.call!.isLive, isFalse);
      expect(ben.call!.ending, CallEnding.unanswered);
      expect(ben.microphone.closed, isTrue);
      expect(anna.call!.isLive, isFalse);
      expect(anna.ordinary.history.single.wasMissed, isTrue);
      expect(anna.calls.othersInCall(newsGroup), 0);
    });

    test('a ring from last night is a missed call', () async {
      await ben.calls.start(newsGroup);
      clock = () => DateTime.now().add(const Duration(hours: 9));
      await settle();
      expect(anna.call, isNull);
      expect(anna.ordinary.history.single.wasMissed, isTrue);
      expect(anna.calls.othersInCall(newsGroup), 0);
    });

    test('coming into a call everybody has left says so', () async {
      for (final end in ends) {
        end.calls.dispose();
        end.ordinary.dispose();
      }
      ends.clear();
      members.clear();
      server = FakeServer();
      ben = await join('ben');
      anna = await join('anna', answer: const Duration(milliseconds: 60));
      await ben.calls.start(newsGroup);
      await settle();
      await anna.calls.decline();
      // Ben's phone dies: nobody ever says that he left.
      ends.remove(ben);
      await anna.calls.join(newsGroup);
      await until(() => !anna.call!.isLive, 'anna gives up');
      // The list is written after the screen is gone; the test is not over
      // before that.
      bool listed() => anna.ordinary.history.any((r) => r.ending == CallEnding.unanswered);
      await until(listed, 'it is in the list');
      await pumpEventQueue();
      expect(anna.calls.failure!.kind, FailureKind.groupCallOver);
      expect(anna.calls.othersInCall(newsGroup), 0);
      ends.add(ben);
    });
  });

  group('a connection that breaks', () {
    test('is tried once more, by the one who made it', () async {
      await threeInACall();
      final before = anna.microphone.peers.length;
      anna.microphone.up.first.fail();
      await settle();
      expect(anna.microphone.peers.length, before + 1);
      expect(anna.connectedTo, {'ben', 'cora'});
      expect(ben.connectedTo, contains('anna'));
      expect(cora.connectedTo, contains('anna'));
    });

    test('then is shown as not connected, and the call goes on', () async {
      await threeInACall();
      // Everything between anna and ben fails from here on.
      for (var i = 0; i < 2; i++) {
        final toBen = anna.microphone.up.where(
          (p) => ben.microphone.up.any((q) => q.remoteOffer == p.offers),
        );
        toBen.single.fail();
        await settle();
      }
      expect(anna.member('ben').state, GroupLinkState.lost);
      expect(anna.connectedTo, {'cora'});
      expect(anna.call!.isLive, isTrue);
    });
  });

  group('two devices of one person', () {
    late End tablet;

    setUp(() async => tablet = await join('anna', device: 2));

    test('picked up on one, the other stops ringing and calls nothing missed', () async {
      await ben.calls.start(newsGroup);
      await settle();
      expect(tablet.call!.state, GroupCallState.ringing);
      await anna.calls.accept();
      await settle();
      expect(tablet.call!.isLive, isFalse);
      expect(tablet.ordinary.history, isEmpty);
      expect(anna.connectedTo, {'ben'});
      expect(ben.connectedTo, {'anna'});
    });

    test('turned down on one is turned down on both', () async {
      await ben.calls.start(newsGroup);
      await settle();
      await tablet.calls.decline();
      await settle();
      expect(anna.call!.isLive, isFalse);
      expect(ben.call!.isLive, isTrue);
    });

    test('moving to the other device is not a changed safety number', () async {
      await threeInACall();
      await tablet.calls.join(newsGroup);
      await settle();
      expect(tablet.connectedTo, {'ben', 'cora'});
      expect(anna.microphone.closed, isTrue, reason: 'one microphone, where the person is');
      expect(anna.call!.isLive, isFalse);
      for (final end in [ben, cora]) {
        expect(end.member('anna').state, GroupLinkState.connected);
        expect(end.member('anna').refusal, isNull);
        expect(end.call!.members, hasLength(2));
      }
    });

    test('and what the second one says does not take the first one out', () async {
      await threeInACall();
      final id = ben.call!.id;
      await tablet.who.messaging.sendPayload(
        'ben',
        MessagePayload.callSignal(
          CallSignal.forGroup(
            GroupCallSignal(callId: id, groupId: newsGroup, action: GroupCallAction.leave),
          ),
        ),
      );
      await settle();
      expect(ben.connectedTo, {'anna', 'cora'});
      expect(ben.member('anna').refusal, isNull);
    });

    test('coming in with the second one takes its place, without an alarm', () async {
      await threeInACall();
      final id = ben.call!.id;
      await anna.calls.leave();
      await settle();
      await tablet.who.messaging.sendPayload(
        'ben',
        MessagePayload.callSignal(
          CallSignal.forGroup(
            GroupCallSignal(callId: id, groupId: newsGroup, action: GroupCallAction.join),
          ),
        ),
      );
      await settle();
      expect(ben.member('anna').refusal, isNull);
      expect(ben.member('anna').state, GroupLinkState.connecting);
    });
  });

  test('a list that is gone from the store is gone from the screen', () async {
    final store = InMemorySecureStore();
    final calls = CallService(
      messaging: ben.who.messaging,
      peers: (_) => throw StateError('no call in this test'),
      lookUp: (_) async => null,
      store: store,
    );
    addTearDown(calls.dispose);
    await calls.record(
      CallRecord(
        id: 'earlier',
        accountId: 'account-anna',
        username: 'anna',
        direction: CallDirection.incoming,
        media: CallMedia.audio,
        at: DateTime.now(),
        duration: Duration.zero,
        ending: CallEnding.unanswered,
      ),
    );
    expect(await store.readCallLog(), isNotNull);
    await store.writeCallLog(null);
    await calls.load();
    expect(calls.history, isEmpty);
  });

  test('leaving the device ends the call and takes the list with it', () async {
    await threeInACall();
    await ben.calls.forget(tell: false);
    await ben.ordinary.forget(tell: false);
    expect(ben.call, isNull);
    expect(ben.microphone.closed, isTrue);
    expect(ben.microphone.up, isEmpty);
    expect(ben.ordinary.history, isEmpty);
    await ben.ordinary.load();
    expect(ben.ordinary.history, isEmpty);
  });

  test('a signal survives the way there and back, and a newer one is let go', () {
    const signal = GroupCallSignal(
      callId: 'one',
      groupId: newsGroup,
      action: GroupCallAction.ice,
      candidates: ['a', 'b'],
    );
    final payload = MessagePayload.decode(
      MessagePayload.callSignal(CallSignal.forGroup(signal)).encode(),
    );
    expect(payload.call!.group!.action, GroupCallAction.ice);
    expect(payload.call!.group!.candidates, ['a', 'b']);
    expect(payload.call!.group!.groupId, newsGroup);
    expect(
      GroupCallSignal.fromJson({'id': 'one', 'g': newsGroup, 'a': 'g-something-later'}),
      isNull,
    );
    expect(CallSignal.fromJson({'id': 'x', 'a': 'ice', 'c': 'path'}).group, isNull);
  });
}



