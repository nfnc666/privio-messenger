import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:privio/app.dart';
import 'package:privio/core/api_client.dart';
import 'package:privio/core/app_state.dart';
import 'package:privio/core/privio_services.dart';
import 'package:privio/core/secure_store.dart';
import 'package:privio/crypto/crypto_storage.dart';
import 'package:privio/crypto/privio_crypto.dart';
import 'package:privio/crypto/sealed_sender.dart';
import 'package:privio/data/message_store.dart';
import 'package:privio/l10n/app_localizations.dart';
import 'package:privio/network/proxy_config.dart';
import 'package:privio/network/proxy_controller.dart';
import 'package:privio/screens/proxy_screen.dart';
import 'package:privio/services/backup_service.dart';
import 'package:privio/services/channel_service.dart';
import 'package:privio/services/messaging_service.dart';
import 'package:privio/services/sealed_sender_service.dart';
import 'package:privio/theme/privio_theme.dart';

import 'crypto_test.dart' show TestDevice;
import 'proxy_test.dart' show FakeTransport;
import 'sealed_sender_crypto_test.dart' show FakeIssuer, aliceId;
import 'support/fake_voice.dart';
import 'tor_routing_test.dart' show FakeTor;

/// Tor in the running app: what it catches up on once Tor has a circuit, how
/// it is turned on and off on its screen, and what happens when the app comes
/// back to the front.

late FakeTor tor;
late List<String?> written;

/// The account's server, reachable only the way the app may reach it: not at
/// all while Tor is chosen and not ready.
class _Server {
  final issuer = FakeIssuer();
  late TestDevice device;
  int blocksRead = 0;
  int preKeysCounted = 0;
  int refused = 0;

  http.Client client() => MockClient((request) async {
        final controller = ProxyController.instance;
        if (controller.enabled && controller.torState != TorState.ready) {
          refused += 1;
          throw http.ClientException('Tor is not connected yet');
        }
        final path = request.url.path;
        if (request.method == 'POST' && (path == '/v1/accounts' || path == '/v1/sessions')) {
          return _json({
            'token': 'token',
            'accountId': aliceId,
            'username': 'alice',
            'deviceId': 'device-1',
          }, path == '/v1/accounts' ? 201 : 200);
        }
        if (path == '/v1/accounts/me') {
          return _json(const {
            'accountId': aliceId,
            'username': 'alice',
            'avatarMediaId': null,
            'twoFactorEnabled': false,
            'duressCodeSet': false,
            'privacy': <String, dynamic>{},
          });
        }
        if (path == '/v1/blocks') {
          blocksRead += 1;
          return _json(const {'blocked': []});
        }
        if (path == '/v1/keys/count') {
          preKeysCounted += 1;
          return _json(const {'remaining': 50});
        }
        if (path == '/v1/certificate/trust-root') {
          return _json({'trustRoot': base64Encode(issuer.trustRoot)});
        }
        if (path == '/v1/certificate/delivery') {
          return _json({'certificate': base64Encode(await issuer.issue(device))});
        }
        return _json(const {'contacts': [], 'envelopes': [], 'more': false, 'channels': []});
      });

  static http.Response _json(Object body, [int code = 200]) =>
      http.Response(jsonEncode(body), code, headers: {'content-type': 'application/json'});
}

Future<AppState> _signedIn(_Server server) async {
  final api = PrivioApiClient(baseUrl: Uri.parse('https://api.test'), client: server.client());
  final crypto = await PrivioCrypto.open(InMemoryCryptoStorage());
  server.device = TestDevice(aliceId, 'device-1', 1)..crypto = crypto;
  final messaging = MessagingService(api: api, crypto: crypto);
  final state = AppState(
    services: PrivioServices(
      api: api,
      crypto: crypto,
      messaging: messaging,
      channels: ChannelService(api: api, crypto: crypto, messaging: messaging),
      recorder: FakeVoiceRecorder(),
      player: FakeVoicePlayer(),
      backup: BackupService(
        api: api,
        store: InMemorySecureStore(),
        messages: InMemoryMessageStore(),
      ),
      store: InMemoryMessageStore(),
      secureStore: InMemorySecureStore(),
    ),
    store: InMemorySecureStore(),
  );
  await state.initialise();
  await state.signIn(username: 'alice', password: 'correct-horse');
  // What a sign-in starts in the background, finished before Tor is chosen:
  // a request caught in between would fail loudly, as it does offline.
  await Future<void>.delayed(const Duration(milliseconds: 200));
  return state;
}

Future<void> _realTime(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 80)));
  await tester.pump();
}

void main() {
  final original = ProxyController.instance;
  setUpAll(() async => expect(await SealedSender.load(), isTrue));

  setUp(() {
    tor = FakeTor();
    written = [];
    ProxyController.instance = ProxyController(
      read: () async => null,
      write: (value) async => written.add(value),
      factory: FakeTransport.new,
      tor: () => tor,
    );
  });
  tearDown(() => ProxyController.instance = original);

  test('what a start fetches is fetched once Tor is ready, sealed sender above all', () async {
    final server = _Server();
    final controller = ProxyController.instance;
    // Signed in the ordinary way, then Tor: from here on every request is
    // refused, which is also how a cold start with Tor begins.
    final state = await _signedIn(server);
    addTearDown(state.conversations.stop);
    await controller.save(const ProxyConfig.tor());
    await state.services.sealedSender.start(aliceId);
    expect(server.refused, greaterThan(0));
    expect(
      state.services.sealedSender.status,
      isNot(SealedSenderStatus.on),
      reason: 'the certificate could not be fetched yet',
    );

    final blocksBefore = server.blocksRead;
    final preKeysBefore = server.preKeysCounted;
    tor.starting.complete(41234);
    for (var i = 0; i < 40 && state.services.sealedSender.status != SealedSenderStatus.on; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }

    expect(
      state.services.sealedSender.status,
      SealedSenderStatus.on,
      reason: 'for the rest of this run every message would name its sender',
    );
    expect(server.blocksRead, greaterThan(blocksBefore));
    expect(
      server.preKeysCounted,
      greaterThan(preKeysBefore),
      reason: 'prekeys get one attempt per start, and Tor had refused it',
    );
    await controller.save(null);
  });

  group('the screen', () {
    Future<AppState> open(WidgetTester tester) async {
      final state = await tester.runAsync(() => _signedIn(_Server())) as AppState;
      addTearDown(state.conversations.stop);
      await tester.pumpWidget(PrivioScope(
        notifier: state,
        child: MaterialApp(
          theme: PrivioTheme.dark(),
          localizationsDelegates: AppText.localizationsDelegates,
          supportedLocales: AppText.supportedLocales,
          home: const ProxyScreen(),
        ),
      ),);
      await tester.pump();
      return state;
    }

    Future<void> tapText(WidgetTester tester, String label) async {
      await tester.scrollUntilVisible(find.text(label), 100,
          scrollable: find.byType(Scrollable).first,);
      await tester.tap(find.text(label));
      await _realTime(tester);
    }

    Future<void> toggleTor(WidgetTester tester) async {
      await tester.scrollUntilVisible(find.byKey(const Key('proxy-tor')), -100,
          scrollable: find.byType(Scrollable).first,);
      await tester.tap(find.byKey(const Key('proxy-tor')));
      await tester.pump();
    }

    testWidgets('on hides the SOCKS fields and says how far Tor is', (tester) async {
      final state = await open(tester);
      expect(find.text('Server (hostname or IP)'), findsOneWidget);
      await toggleTor(tester);
      expect(find.text('Server (hostname or IP)'), findsNothing);

      await tapText(tester, 'Save');
      expect(jsonDecode(written.single!), {'tor': true, 'enabled': true});
      expect(find.text('Connecting to the Tor network …'), findsOneWidget);

      tor.starting.complete(41234);
      await _realTime(tester);
      expect(find.text('Connected through Tor.'), findsOneWidget);

      // The app went back to work with Tor ready; its timers end with it.
      state.conversations.stop();
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 30));
    });

    testWidgets('off, and saved, connects directly instead of asking for a server',
        (tester) async {
      await tester.runAsync(() => ProxyController.instance.save(const ProxyConfig.tor()));
      await open(tester);
      await toggleTor(tester);
      await tapText(tester, 'Save');

      expect(written.last, isNull, reason: 'Tor stayed on');
      expect(ProxyController.instance.enabled, isFalse);
      expect(ProxyController.instance.torState, TorState.off);
      expect(tor.stops, 1);
      expect(find.textContaining('Enter a valid'), findsNothing);
    });

    testWidgets('leaving the fields empty is still an error where Tor was never on',
        (tester) async {
      await open(tester);
      await tapText(tester, 'Save');
      expect(written, isEmpty);
      expect(find.textContaining('Enter a valid'), findsOneWidget);
    });
  });

  testWidgets('coming back to the app starts a Tor that lost its port again', (tester) async {
    final state = await tester.runAsync(() => _signedIn(_Server())) as AppState;
    addTearDown(state.conversations.stop);
    await tester.runAsync(() => ProxyController.instance.save(const ProxyConfig.tor()));
    tor.starting.complete(41234);
    await _realTime(tester);
    await tester.pumpWidget(PrivioApp(state: state));
    await _realTime(tester);
    expect(tor.starts, 1);

    tor
      ..listening = false
      ..starting = Completer<int>();
    for (final step in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(step);
    }
    await _realTime(tester);
    expect(tor.starts, 2);
    expect(ProxyController.instance.torState, TorState.connecting);
    await tester.runAsync(() => ProxyController.instance.save(null));
    await tester.pumpWidget(const SizedBox());
  });
}
