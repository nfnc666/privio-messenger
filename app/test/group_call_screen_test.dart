import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:privio/app.dart';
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
import 'package:privio/data/message_store.dart';
import 'package:privio/l10n/app_localizations.dart';
import 'package:privio/screens/call_screen.dart';
import 'package:privio/screens/chat_screen.dart';
import 'package:privio/screens/group_call_screen.dart';
import 'package:privio/services/backup_service.dart';
import 'package:privio/services/channel_service.dart';
import 'package:privio/services/messaging_service.dart';

import 'support/fake_call_peer.dart';
import 'support/fake_group_media.dart';
import 'support/fake_sdp.dart';
import 'support/fake_voice.dart';

const _group = 'group-news';

class _App {
  _App(this.state, this.microphones, this.peers, this.store);
  final AppState state;
  final List<FakeGroupMedia> microphones;
  final List<FakeCallPeer> peers;
  final InMemorySecureStore store;

  PrivioServices get services => state.services;

  /// Something somebody sent, as it reaches the service once it is opened.
  Future<void> hear(
    String from,
    GroupCallAction action, {
    String? sdp,
    PeerTrust trust = PeerTrust.pinned,
  }) =>
      services.groupCalls.handle(
        'acc-$from',
        GroupCallSignal(callId: 'round', groupId: _group, action: action, sdp: sdp),
        senderIdentityKey: 'key-$from',
        senderTrust: trust,
        senderDeviceIndex: 1,
      );
}

/// A signed-in app with one group in it: nina, who holds the phone, and rosa,
/// amal and otto.
Future<_App> _signedIn({int members = 4, bool withPasscode = false}) async {
  final names = ['nina', 'rosa', 'amal', 'otto', 'pia', 'quin', 'ruth'].take(members);
  final client = MockClient((request) async {
    final body = <String, Object?>{
      'contacts': <Object>[],
      'envelopes': <Object>[],
      'more': false,
      'remaining': 100,
      'accountId': 'acc-rosa',
      'devices': <Object>[],
      'deliveredTo': 0,
    };
    if (request.url.path == '/v1/groups/$_group') {
      body['members'] = [
        for (final name in names) {'id': 'acc-$name', 'username': name, 'role': 'member'},
      ];
    }
    return http.Response(
      jsonEncode(body),
      200,
      headers: {'content-type': 'application/json'},
    );
  });
  final api = PrivioApiClient(baseUrl: Uri.parse('https://api.test'), client: client);
  final crypto = await PrivioCrypto.open(InMemoryCryptoStorage());
  final messaging = MessagingService(api: api, crypto: crypto);
  final store = InMemorySecureStore();
  await store.writeSession(token: 'session', username: 'nina', accountId: 'acc-nina');
  if (withPasscode) {
    await store.setPasscode('1234', PasscodeKind.digits4);
    await store.setDuressCode('9119');
  }
  final messages = InMemoryMessageStore()
    ..upsertGroup(
      GroupInfo(groupId: _group, role: 'member', name: 'PrivioNews', memberCount: members),
    );
  final microphones = <FakeGroupMedia>[];
  final peers = <FakeCallPeer>[];
  final state = AppState(
    services: PrivioServices(
      api: api,
      crypto: crypto,
      messaging: messaging,
      channels: ChannelService(api: api, crypto: crypto, messaging: messaging),
      callPeers: (_) {
        final peer = FakeCallPeer();
        peers.add(peer);
        return peer;
      },
      groupCallMedia: () {
        final media = FakeGroupMedia();
        microphones.add(media);
        return media;
      },
      recorder: FakeVoiceRecorder(),
      player: FakeVoicePlayer(),
      backup: BackupService(api: api, store: store, messages: messages),
      store: messages,
      secureStore: store,
    ),
    store: store,
  );
  await state.initialise();
  if (withPasscode) await state.unlockWithPasscode('1234');
  return _App(state, microphones, peers, store);
}

Future<void> _open(WidgetTester tester, _App app) async {
  await tester.pumpWidget(PrivioApp(state: app.state));
  await tester.pump(const Duration(seconds: 1));
  expect(app.state.stage, AppStage.ready);
}

/// Closing a subscription finishes outside the test's own clock.
Future<void> _really(WidgetTester tester, Future<void> Function() work) async {
  await tester.runAsync(() async {
    await work();
    await Future<void>.delayed(const Duration(milliseconds: 20));
  });
  await _pump(tester);
}

Future<void> _pump(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

void main() {
  testWidgets('it rings over everything, with who is in it', (tester) async {
    final app = await _signedIn();
    addTearDown(app.state.conversations.stop);
    await _open(tester, app);

    await app.hear('rosa', GroupCallAction.ring);
    await _pump(tester);
    expect(find.byType(GroupCallScreen), findsOneWidget);
    expect(find.text('PrivioNews'), findsWidgets);
    expect(find.text('Group call'), findsOneWidget);
    expect(find.text('rosa'), findsOneWidget);
    expect(
      find.ancestor(of: find.byType(GroupCallScreen), matching: find.byType(Navigator)),
      findsNothing,
      reason: 'inside a Navigator is underneath everything it pushes',
    );

    await tester.tap(find.text('Decline'));
    await _pump(tester);
    expect(find.byType(GroupCallScreen), findsNothing);
  });

  testWidgets('everybody in it is on the screen, with what became of them', (tester) async {
    final app = await _signedIn();
    addTearDown(app.state.conversations.stop);
    await _open(tester, app);

    await app.hear('rosa', GroupCallAction.ring);
    await _pump(tester);
    await tester.tap(find.text('Accept'));
    await _pump(tester);
    expect(find.text('Waiting for the others …'), findsOneWidget);
    expect(app.microphones.single.isOpen, isTrue);

    await app.hear('rosa', GroupCallAction.here);
    await app.hear('otto', GroupCallAction.here);
    await app.hear('amal', GroupCallAction.join, trust: PeerTrust.replaced);
    await _pump(tester);
    expect(find.text('Connecting…'), findsNWidgets(2));

    app.microphones.single.peers.first.connect();
    await _pump(tester);
    expect(find.text('Connecting…'), findsOneWidget);
    expect(find.textContaining(RegExp(r'^00:0\d$')), findsOneWidget);
    // Beside the person it is about, naming them.
    expect(find.textContaining('amal is not connected: the security number'), findsOneWidget);
    expect(find.textContaining('was ended'), findsNothing, reason: 'it goes on with the others');
    expect(find.text('End-to-end encrypted'), findsOneWidget);

    await tester.tap(find.text('Mute'));
    await _pump(tester);
    expect(app.microphones.single.muted, isTrue);
    expect(find.text('Unmute'), findsOneWidget);
    expect(find.text('Camera'), findsNothing, reason: 'voice only');

    await _really(tester, () => tester.tap(find.text('End')));
    expect(find.byType(GroupCallScreen), findsNothing);
    expect(app.microphones.single.closed, isTrue);
  });

  testWidgets('the chat starts one, and offers the one that is on', (tester) async {
    final app = await _signedIn();
    addTearDown(app.state.conversations.stop);
    await _open(tester, app);
    tester.state<NavigatorState>(find.byType(Navigator).first).push(
          MaterialPageRoute<void>(
            builder: (_) =>
                const ChatScreen(accountId: _group, title: 'PrivioNews', isGroup: true),
          ),
        );
    await _pump(tester);
    await _pump(tester);
    expect(find.byKey(const Key('chat-group-call')), findsNothing);

    await app.hear('rosa', GroupCallAction.ring);
    await app.services.groupCalls.decline();
    await app.hear('otto', GroupCallAction.join);
    await _pump(tester);
    expect(find.text('A call is on, 2 people in it'), findsOneWidget);
    await tester.tap(find.text('Join'));
    await _pump(tester);
    expect(app.services.groupCalls.current!.id, 'round');
    expect(find.byType(GroupCallScreen), findsOneWidget);
    await _really(tester, () => tester.tap(find.text('End')));

    // Nobody is in it any more: the button starts a new one.
    await app.hear('rosa', GroupCallAction.leave);
    await app.hear('otto', GroupCallAction.leave);
    await _pump(tester);
    expect(find.byKey(const Key('chat-group-call')), findsNothing);
    await tester.tap(find.byTooltip('Voice call with the group'));
    await _pump(tester);
    expect(app.services.groupCalls.current!.id, isNot('round'));
    await _really(tester, app.services.groupCalls.leave);
  });

  testWidgets('a group too large for it is told so', (tester) async {
    final app = await _signedIn(members: 7);
    addTearDown(app.state.conversations.stop);
    await _open(tester, app);
    await app.services.groupCalls.start(_group);
    await _pump(tester);
    expect(find.byType(GroupCallScreen), findsNothing);
    expect(find.textContaining('up to 6 people'), findsOneWidget);
    await tester.tap(find.byIcon(Icons.close_rounded));
    await _pump(tester);
    expect(find.textContaining('up to 6 people'), findsNothing);
  });

  testWidgets('it does not show over the lock screen', (tester) async {
    final app = await _signedIn(withPasscode: true);
    app.state.lock();
    await tester.pumpWidget(PrivioApp(state: app.state));
    await tester.pump(const Duration(seconds: 1));
    await app.hear('rosa', GroupCallAction.ring);
    await _pump(tester);
    expect(find.byType(GroupCallScreen), findsNothing);
    await app.services.groupCalls.decline();
  });

  testWidgets('six people fit on a small phone, in every language', (tester) async {
    tester.view
      ..physicalSize = const Size(320, 568)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final app = await _signedIn(members: 6);
    addTearDown(app.state.conversations.stop);
    await app.hear('rosa', GroupCallAction.ring);
    await app.services.groupCalls.accept();
    for (final name in ['rosa', 'amal', 'otto', 'pia']) {
      await app.hear(name, GroupCallAction.here);
    }
    await app.hear('quin', GroupCallAction.join, trust: PeerTrust.replaced);
    for (final locale in AppText.supportedLocales) {
      await tester.pumpWidget(
        PrivioScope(
          notifier: app.state,
          child: MaterialApp(
            locale: locale,
            localizationsDelegates: AppText.localizationsDelegates,
            supportedLocales: AppText.supportedLocales,
            home: GroupCallScreen(
              key: ValueKey(locale),
              call: app.services.groupCalls.current!,
            ),
          ),
        ),
      );
      await _pump(tester);
      expect(tester.takeException(), isNull, reason: '$locale');
      expect(find.byKey(const ValueKey('group-call-acc-quin')), findsOneWidget);
    }
    await _really(tester, app.services.groupCalls.leave);
    app.state.conversations.stop();
  });

  testWidgets('the buttons of a video call fit on a small phone', (tester) async {
    tester.view
      ..physicalSize = const Size(320, 568)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Future<void> nothing() async {}
    for (final locale in AppText.supportedLocales) {
      await tester.pumpWidget(
        MaterialApp(
          locale: locale,
          localizationsDelegates: AppText.localizationsDelegates,
          supportedLocales: AppText.supportedLocales,
          home: Scaffold(
            body: InCallControls(
              muted: true,
              speakerOn: false,
              video: true,
              cameraOn: false,
              onMute: nothing,
              onSpeaker: nothing,
              onCamera: nothing,
              onHangUp: nothing,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: '$locale');
    }
  });

  group('an account that leaves this device', () {
    /// Rosa called and was answered; and there is a list of earlier calls.
    Future<_App> onACall({required bool inGroup}) async {
      final app = await _signedIn(withPasscode: true);
      await app.services.calls.record(
        CallRecord(
          id: 'earlier',
          accountId: 'acc-otto',
          username: 'otto',
          direction: CallDirection.outgoing,
          media: CallMedia.audio,
          at: DateTime.now(),
          duration: const Duration(minutes: 3),
          ending: CallEnding.hungUp,
        ),
      );
      if (inGroup) {
        await app.hear('rosa', GroupCallAction.ring);
        await app.services.groupCalls.accept();
        expect(app.microphones.single.isOpen, isTrue);
      } else {
        app.services.store.upsertUser(const KnownUser(accountId: 'acc-rosa', username: 'rosa'));
        await app.services.calls.handleSignal(
          'acc-rosa',
          CallSignal(callId: 'pair', action: CallAction.offer, sdp: fakeSdp()),
          senderIdentityKey: 'key-rosa',
        );
        await app.services.calls.accept();
        expect(app.peers.single.opened, isTrue);
        expect(app.peers.single.closed, isFalse);
      }
      return app;
    }

    void nothingLeft(_App app) {
      expect(app.microphones.where((m) => !m.closed), isEmpty, reason: 'a microphone is open');
      expect(app.peers.where((p) => !p.closed), isEmpty, reason: 'a microphone is open');
      expect(app.services.calls.history, isEmpty, reason: 'whom the last account spoke to');
      expect(app.services.calls.current, isNull);
      expect(app.services.groupCalls.current, isNull);
    }

    for (final inGroup in [true, false]) {
      final kind = inGroup ? 'in a group' : 'between two';
      test('by the duress code, during a call $kind', () async {
        final app = await onACall(inGroup: inGroup);
        app.state.lock();
        expect(await app.state.unlockWithPasscode('9119'), isFalse);
        await pumpEventQueue();
        nothingLeft(app);
        expect(await app.store.readCallLog(), isNull);
      });

      test('by signing out, during a call $kind', () async {
        final app = await onACall(inGroup: inGroup);
        await app.state.signOut();
        await pumpEventQueue();
        nothingLeft(app);
        expect(await app.store.readCallLog(), isNull);
      });

      test('by being deleted, during a call $kind', () async {
        final app = await onACall(inGroup: inGroup);
        expect(await app.state.deleteAccount('password'), isNull);
        await pumpEventQueue();
        nothingLeft(app);
        expect(await app.store.readCallLog(), isNull);
      });
    }
  });
}
