import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;
import 'package:privio/calls/call.dart';
import 'package:privio/calls/call_signal.dart';
import 'package:privio/calls/group_call.dart';
import 'package:privio/core/api_client.dart';
import 'package:privio/core/app_state.dart';
import 'package:privio/core/passcode.dart';
import 'package:privio/core/privio_services.dart';
import 'package:privio/core/secure_store.dart';
import 'package:privio/crypto/crypto_storage.dart';
import 'package:privio/crypto/privio_crypto.dart';
import 'package:privio/crypto/sealed_sender.dart';
import 'package:privio/data/message_store.dart';
import 'package:privio/media/attachment.dart';
import 'package:privio/media/photo.dart';
import 'package:privio/models/models.dart';
import 'package:privio/services/backup_service.dart';
import 'package:privio/services/channel_service.dart';
import 'package:privio/services/messaging_service.dart';
import 'package:privio/services/sealed_sender_service.dart';

import '../support/fake_call_peer.dart';
import '../support/fake_group_media.dart';
import '../support/fake_voice.dart';

/// The app's own code against the real server, not against a stand-in for it.
///
/// Every other test here answers the app from a fake, and a fake says what its
/// author believed the server says. Twice that belief was wrong and nothing
/// went red: the blocked list calls an account `id`, both fakes called it
/// `accountId`, and blocking did nothing for sealed messages.
///
/// Needs a server with sealed sender configured (NODE_ENV=development makes
/// throwaway keys) and an empty database:
///
///     app/scripts/test_against_server.sh
///
/// which starts one and sets `PRIVIO_E2E_URL`. Without that variable there is
/// nothing to talk to, and these tests say so and are skipped.
final String? _url = Platform.environment['PRIVIO_E2E_URL'];

class Person {
  Person(this.name, this.state, this.secrets, this.microphones, this.connections);
  final String name;

  /// What calls were given instead of a microphone: the one thing about them
  /// that is not real in here.
  final List<FakeGroupMedia> microphones;
  final List<FakeCallPeer> connections;
  final AppState state;
  final InMemorySecureStore secrets;

  String get id => state.accountId!;
  MessageStore get store => state.services.store;

  static Future<Person> register(String name) => _start(name, isNew: true);

  /// The same account on another device.
  static Future<Person> signIn(String name) => _start(name, isNew: false);

  static Future<Person> _start(String name, {required bool isNew}) async {
    final microphones = <FakeGroupMedia>[];
    final connections = <FakeCallPeer>[];
    final api = PrivioApiClient(baseUrl: Uri.parse(_url!), client: http.Client());
    final crypto = await PrivioCrypto.open(InMemoryCryptoStorage());
    final messaging = MessagingService(api: api, crypto: crypto);
    final secrets = InMemorySecureStore();
    final store = InMemoryMessageStore();
    final state = AppState(
      services: PrivioServices(
        api: api,
        crypto: crypto,
        messaging: messaging,
        channels: ChannelService(api: api, crypto: crypto, messaging: messaging),
        recorder: FakeVoiceRecorder(),
        player: FakeVoicePlayer(),
        backup: BackupService(api: api, store: secrets, messages: store),
        store: store,
        secureStore: secrets,
        callPeers: (_) {
          final peer = FakeCallPeer();
          connections.add(peer);
          return peer;
        },
        groupCallMedia: () {
          final media = FakeGroupMedia();
          microphones.add(media);
          return media;
        },
      ),
      store: secrets,
    );
    await state.initialise();
    expect(
      isNew
          ? await state.register(username: name, password: 'correct-horse-battery', displayName: 'Name of $name')
          : await state.signIn(username: name, password: 'correct-horse-battery'),
      isTrue,
      reason: 'signing in as $name',
    );
    final person = Person(name, state, secrets, microphones, connections);
    await until(() => state.services.sealedSender.status == SealedSenderStatus.on,
        'sealed sender for $name',);
    // No socket and no poll: each test decides when somebody looks.
    state.conversations.stop();
    return person;
  }

  /// What is waiting on the server for this person, read past the app.
  Future<List<Map<String, dynamic>>> queue() async {
    final response = await http.get(
      Uri.parse('$_url/v1/messages'),
      headers: {'authorization': 'Bearer ${await secrets.readToken()}'},
    );
    expect(response.statusCode, 200, reason: response.body);
    return [
      for (final e in (jsonDecode(response.body) as Map)['envelopes'] as List) e as Map<String, dynamic>,
    ];
  }

  List<String> textsIn(String conversationId) => [
        for (final m in store.conversationWith(conversationId)?.messages ?? const []) m.body,
      ];

  Future<void> look() async {
    await state.conversations.refreshGroups();
    await state.conversations.drain();
  }

  Future<void> say(String conversationId, String text) =>
      state.conversations.send(conversationId, text);
}

Future<void> until(bool Function() done, String what) async {
  for (var i = 0; i < 200; i++) {
    if (done()) return;
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  fail('Timed out waiting for $what');
}

/// Let what a send or a drain started in the background finish.
Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 400));

/// A small valid PNG, since the app reads a picture before it seals it.
final Uint8List _png = base64Decode(
  'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==',
);

void main() {
  final skip = _url == null ? 'PRIVIO_E2E_URL is not set; see the top of this file' : null;
  final run = Random().nextInt(1 << 30).toRadixString(36);

  setUpAll(() async {
    // The app asks the platform a few things while it starts. The test binding
    // that answers also swaps in an HTTP client that refuses everything, and
    // these tests exist for the real one.
    TestWidgetsFlutterBinding.ensureInitialized();
    HttpOverrides.global = null;
    if (_url != null) expect(await SealedSender.load(), isTrue);
  });

  /// Both have written once, so each holds the other's profile key.
  Future<void> acquaint(Person a, Person b) async {
    await a.state.conversations.openConversation(b.name);
    await a.say(b.id, 'hello from ${a.name}');
    await settle();
    await b.look();
    await b.say(a.id, 'hello from ${b.name}');
    await settle();
    await a.look();
    await settle();
    await b.look();
  }

  test('one to one: the first message names its sender, the next ones do not', () async {
    final a = await Person.register('a.one.$run');
    final b = await Person.register('b.one.$run');
    await a.state.conversations.openConversation(b.name);
    await a.say(b.id, 'first');
    await settle();
    expect((await b.queue()).map((e) => e['type']), everyElement(isNot('sealed')));
    await b.look();
    expect(b.textsIn(a.id), ['first']);

    await b.say(a.id, 'second');
    await settle();
    final queued = await a.queue();
    expect(queued, isNotEmpty);
    expect(queued.map((e) => e['type']), everyElement('sealed'));
    expect(queued.map((e) => e['senderAccountId']), everyElement(isNull));
    await a.look();
    expect(a.textsIn(b.id), ['first', 'second']);
  }, skip: skip,);

  test('a blocked account is not heard, not even sealed', () async {
    final a = await Person.register('a.block.$run');
    final b = await Person.register('b.block.$run');
    await acquaint(a, b);

    // Sealed by B while A's old key still opens the door, and waiting on the
    // server when A blocks. Nobody but A's own device can drop it.
    await b.say(a.id, 'sealed before the block');
    await settle();
    expect((await a.queue()).map((e) => e['type']), contains('sealed'));
    expect(await a.state.conversations.block(b.id), isTrue);
    await settle();
    await a.look();
    expect(a.textsIn(b.id), isEmpty);

    await b.say(a.id, 'after the block');
    await settle();
    await a.look();
    expect(a.textsIn(b.id), isEmpty);
  }, skip: skip,);

  test('a group message goes sealed, reaches everybody, and names nobody', () async {
    final a = await Person.register('a.group.$run');
    final b = await Person.register('b.group.$run');
    final c = await Person.register('c.group.$run');
    await acquaint(a, b);
    await acquaint(a, c);
    await acquaint(b, c);
    final group = (await a.state.conversations.createGroup('Walks', [b.id, c.id]))!;
    await settle();
    await b.look();
    await c.look();
    await settle();
    for (final p in [a, b, c]) {
      await p.look();
    }

    await a.say(group, 'who is coming?');
    await settle();
    for (final p in [b, c]) {
      final queued = [for (final e in await p.queue()) if (e['groupId'] == group) e];
      expect(queued.map((e) => e['type']), ['sealed'], reason: p.name);
      expect(queued.single['senderAccountId'], isNull);
    }
    // A's own phone has a copy too, which it drops without a word.
    expect([for (final e in await a.queue()) if (e['groupId'] == group) e['type']], ['sealed']);
    for (final p in [a, b, c]) {
      await p.look();
    }
    expect(b.textsIn(group), contains('who is coming?'));
    expect(c.textsIn(group), contains('who is coming?'));
    expect(a.textsIn(group).where((t) => t == 'who is coming?'), hasLength(1));
    // Receipts for it have come back since; the copy itself is gone, and
    // opening it is not something the chat complains about.
    expect([for (final e in await a.queue()) if (e['groupId'] == group) e], isEmpty);
    expect(a.state.conversations.failure, isNull);

    // C is removed and still holds everybody's profile key.
    await a.state.services.api.leaveGroup(group, c.id);
    await a.say(group, 'without C');
    await settle();
    expect([for (final e in await c.queue()) if (e['groupId'] == group) e], isEmpty);
    await b.look();
    expect(b.textsIn(group), contains('without C'));

    // And B, blocked by A, is not heard in the group either.
    expect(await a.state.conversations.block(b.id), isTrue);
    await settle();
    await b.say(group, 'can A hear this?');
    await settle();
    await a.look();
    expect(a.textsIn(group), isNot(contains('can A hear this?')));
  }, skip: skip,);

  test('a profile picture is seen by somebody who was only written to', () async {
    final a = await Person.register('a.pic.$run');
    final b = await Person.register('b.pic.$run');
    expect(await a.state.conversations.setOwnAvatar(_png), isTrue);
    await a.state.conversations.addContact(b.name);
    await a.state.conversations.openConversation(b.name);
    await a.say(b.id, 'see my picture?');
    await settle();
    // B never adds A.
    await b.look();
    await b.state.conversations.openConversation(a.name);
    await until(() => b.state.conversations.avatarFor(a.id) != null, "A's picture at B");
  }, skip: skip,);

  test('a hidden display name stays hidden from somebody who added its owner', () async {
    final a = await Person.register('a.name.$run');
    final b = await Person.register('b.name.$run');
    await a.state.security.load();
    await a.state.security.setDisplayNameVisibility('contacts');
    await b.state.conversations.addContact(a.name);
    expect((await b.state.services.api.lookup(a.name))['displayName'], isNull);
    await a.state.conversations.addContact(b.name);
    expect((await b.state.services.api.lookup(a.name))['displayName'], 'Name of ${a.name}');
  }, skip: skip,);

  group('pictures', () {
    Future<PreparedPhoto> photo(int shade) async => (await PhotoImage.prepare(_picture(shade)))!;

    Message only(Person p, String conversationId) => p.store
        .conversationWith(conversationId)!
        .messages
        .lastWhere((m) => !m.isMine && m.attachment != null);

    test('sent to one person, and to a group, and opened there', () async {
      final a = await Person.register('a.photo.$run');
      final b = await Person.register('b.photo.$run');
      await acquaint(a, b);

      final direct = await photo(40);
      await a.state.conversations.sendPhotos(b.id, [direct], caption: 'look');
      await settle();
      await settle();
      await b.look();
      final received = only(b, a.id);
      expect(received.body, 'look');
      expect(await b.state.conversations.attachmentBytes(received.attachment!), direct.bytes);

      final group = (await a.state.conversations.createGroup('Pictures', [b.id]))!;
      await b.look();
      final shared = await photo(90);
      await a.state.conversations.sendPhotos(group, [shared]);
      await settle();
      await settle();
      await b.look();
      expect(
        await b.state.conversations.attachmentBytes(only(b, group).attachment!),
        shared.bytes,
      );
    }, skip: skip,);

    test('to be viewed once: opened once, and gone', () async {
      final a = await Person.register('a.once.$run');
      final b = await Person.register('b.once.$run');
      await acquaint(a, b);
      final prepared = await photo(120);
      await a.state.conversations
          .sendPhotos(b.id, [prepared], viewOnce: true, olderBuildsText: 'A photo to view once');
      await settle();
      await settle();
      await b.look();
      final received = only(b, a.id);
      expect(received.canOpenOnce, isTrue);
      expect(await b.state.conversations.openViewOnce(a.id, received.id), prepared.bytes);
      expect(await b.state.conversations.openViewOnce(a.id, received.id), isNull);
    }, skip: skip,);
  });

  test('five wrong codes: the account is gone from the server too', () async {
    final a = await Person.register('a.wipe.$run');
    final b = await Person.register('b.wipe.$run');
    await acquaint(a, b);
    await a.state.setScreenLock('1234', PasscodeKind.digits4);
    expect(
      await a.state.setSelfDestruct(armed: true, password: 'wrong-password-here'),
      isNotNull,
      reason: 'arming takes the account password',
    );
    expect(await a.state.setSelfDestruct(armed: true, password: 'correct-horse-battery'), isNull);
    a.state.lock();
    for (var i = 0; i < AppState.selfDestructLimit; i++) {
      expect(await a.state.unlockWithPasscode('0000'), isFalse);
    }
    await settle();
    await settle();
    final login = await http.post(
      Uri.parse('$_url/v1/sessions'),
      headers: {'content-type': 'application/json'},
      body: jsonEncode({
        'username': a.name,
        'password': 'correct-horse-battery',
        'device': await b.state.services.crypto
            .buildRegistration(name: 'Another phone', platform: 'ios'),
      }),
    );
    expect(login.statusCode, 401, reason: login.body);
  }, skip: skip,);

  /// Lets everybody read what is waiting for them, until nothing is.
  Future<void> talk(List<Person> people) async {
    for (var round = 0; round < 8; round++) {
      await settle();
      for (final person in people) {
        await person.state.conversations.drain();
      }
      connectAll([for (final person in people) ...person.microphones]);
    }
  }

  test('a call in a group: everybody with everybody, and nobody else', () async {
    final a = await Person.register('a.round.$run');
    final b = await Person.register('b.round.$run');
    final c = await Person.register('c.round.$run');
    final d = await Person.register('d.round.$run');
    await acquaint(a, b);
    await acquaint(a, c);
    await acquaint(b, c);
    await acquaint(b, d);
    final group = (await a.state.conversations.createGroup('Walks', [b.id, c.id]))!;
    await settle();
    for (final p in [b, c]) {
      await p.look();
    }

    // The group's name is sealed, and the key to it comes with a message.
    await a.say(group, 'shall we talk?');
    await talk([b, c, a]);
    await a.state.services.groupCalls.start(group);
    expect(a.state.services.groupCalls.failure, isNull);
    await settle();
    // What the server holds of it: a sealed envelope like any other, and not
    // that it belongs to a group.
    for (final p in [b, c]) {
      final waiting = await p.queue();
      expect(waiting, isNotEmpty);
      expect(waiting.map((e) => e['type']).toSet(), {'sealed'}, reason: p.name);
      expect(waiting.where((e) => e['groupId'] != null || e['senderAccountId'] != null), isEmpty);
    }
    await talk([b, c]);
    for (final p in [b, c]) {
      expect(p.state.services.groupCalls.current?.state, GroupCallState.ringing, reason: p.name);
      expect(p.state.services.groupCalls.current!.name, 'Walks');
      await p.state.services.groupCalls.accept();
    }
    await talk([a, b, c]);
    Set<String> with_(Person p) => {
          for (final m in p.state.services.groupCalls.current!.members)
            if (m.state == GroupLinkState.connected) m.party.accountId,
        };
    expect(with_(a), {b.id, c.id});
    expect(with_(b), {a.id, c.id});
    expect(with_(c), {a.id, b.id});

    // D knows B, and is not in the group. Knowing the call's id is not a way in.
    await d.state.services.messaging.sendPayload(
      b.name,
      MessagePayload.callSignal(
        CallSignal.forGroup(
          GroupCallSignal(
            callId: a.state.services.groupCalls.current!.id,
            groupId: group,
            action: GroupCallAction.join,
          ),
        ),
      ),
    );
    await talk([a, b, c, d]);
    expect(b.state.services.groupCalls.current!.members, hasLength(2));

    await c.state.services.groupCalls.leave();
    await talk([a, b, c]);
    expect(with_(a), {b.id});
    expect(c.microphones.single.closed, isTrue);
    expect(a.microphones.single.isOpen, isTrue);
    await a.state.services.groupCalls.leave();
    await talk([a, b, c]);
    expect(b.state.services.groupCalls.current!.isLive, isFalse);
    expect(b.state.services.calls.history.single.isGroup, isTrue);
    // None of it is a message in anybody's chat.
    for (final p in [a, b, c]) {
      expect(p.textsIn(group), ['shall we talk?'], reason: p.name);
    }
  }, skip: skip,);

  test('a call to somebody with two devices is with the one that was picked up', () async {
    final a = await Person.register('a.two.$run');
    final phone = await Person.register('b.two.$run');
    // Before anything is written: "I have no other device" is believed for
    // ten minutes; see MessagingService.noOtherDevicesFor.
    final tablet = await Person.signIn('b.two.$run');
    await acquaint(a, phone);
    final calls = a.state.services.calls;

    await calls.place(CallParty(accountId: phone.id, username: phone.name));
    expect(calls.failure, isNull);
    await talk([phone, tablet]);
    expect(phone.state.services.calls.current?.state, CallState.ringing);
    expect(tablet.state.services.calls.current?.state, CallState.ringing);

    await phone.state.services.calls.accept();
    await talk([a, phone, tablet]);
    a.connections.single.connect();
    phone.connections.single.connect();
    await talk([a, phone, tablet]);
    expect(tablet.state.services.calls.current!.isLive, isFalse, reason: 'it stops ringing');
    expect(tablet.state.services.calls.history, isEmpty, reason: 'and nobody missed anything');
    expect(calls.current!.state, CallState.connected);
    expect(calls.failure, isNull);

    await phone.state.services.calls.hangUp();
    await talk([a, phone, tablet]);
    expect(calls.current!.isLive, isFalse);
    expect(calls.failure, isNull);
  }, skip: skip,);

  test('where a call finds its relay is read as the server says it', () async {
    final a = await Person.register('a.call.$run');
    final ice = await a.state.services.ice.ensure();
    // None on a server that names none; with ICE_SERVERS set, each with the
    // credentials the server signed.
    final expected = Platform.environment['PRIVIO_E2E_ICE'];
    if (expected == null) {
      expect(ice.servers, isEmpty);
    } else {
      expect([for (final s in ice.servers) s['urls']].join(), contains(expected));
      expect(ice.servers.first['username'], isNotEmpty);
      expect(ice.servers.first['credential'], isNotEmpty);
    }
  }, skip: skip,);
}

/// A picture large enough to be one, in a shade of its own.
Uint8List _picture(int shade) {
  final image = img.Image(width: 64, height: 48);
  img.fill(image, color: img.ColorRgb8(shade, 80, 160));
  return Uint8List.fromList(img.encodeJpg(image));
}
