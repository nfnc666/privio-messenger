import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:privio/network/embedded_tor.dart';
import 'package:privio/network/embedded_tor_io.dart';
import 'package:privio/network/proxy_config.dart';
import 'package:privio/network/proxy_controller.dart';

import 'proxy_test.dart' show FakeTransport;

/// Tor as the way out of the device: nothing leaves outside Tor while it is
/// chosen, not while it starts, not after it failed.

class FakeTor implements EmbeddedTor {
  Completer<int> starting = Completer<int>();
  int starts = 0;
  int stops = 0;
  bool listening = true;
  final _failures = StreamController<void>.broadcast();

  @override
  Future<int> start() {
    starts += 1;
    return starting.future;
  }

  @override
  Future<void> stop() async => stops += 1;

  @override
  Future<bool> isListening() async => listening;

  @override
  Stream<void> get failures => _failures.stream;

  void fail() => _failures.add(null);
}

void main() {
  late FakeTor tor;
  late List<FakeTransport> transports;
  late List<String?> written;
  String? stored;

  ProxyController controller() => ProxyController(
        read: () async => stored,
        write: (value) async => written.add(value),
        factory: (config) {
          final transport = FakeTransport(config);
          transports.add(transport);
          return transport;
        },
        tor: () => tor,
      );

  Future<Object?> request(ProxyController c) async {
    try {
      await c.newClient().get(Uri.parse('https://api.privio.invalid/v1/server'));
      return null;
    } on Object catch (error) {
      return error;
    }
  }

  setUp(() {
    tor = FakeTor();
    transports = [];
    written = [];
    stored = null;
  });

  test('stores only the choice, never a port', () async {
    final c = controller();
    await c.save(const ProxyConfig.tor());
    expect(jsonDecode(written.single!), {'tor': true, 'enabled': true});
  });

  test('while Tor starts, nothing goes out at all, and nothing goes direct', () async {
    final c = controller();
    await c.save(const ProxyConfig.tor());
    expect(c.torState, TorState.connecting);
    expect(c.enabled, isTrue, reason: 'calls stay blocked too');

    expect(await request(c), isNotNull);
    expect(() => c.connect(Uri.parse('wss://api.privio.invalid/v1/ws')), throwsStateError);
    expect(transports, isEmpty, reason: 'a transport was made before Tor had a port');
  });

  test('once Tor is up, everything goes through its port on this device only', () async {
    final c = controller();
    await c.save(const ProxyConfig.tor());
    tor.starting.complete(41234);
    await pumpEventQueue();

    expect(c.torState, TorState.ready);
    final transport = transports.single;
    expect(transport.config!.host, '127.0.0.1');
    expect(transport.config!.port, 41234);
    expect(transport.config!.enabled, isTrue);
    expect(await request(c), isNull);
    expect(transport.requests, hasLength(1));
  });

  test('a Tor that does not start leaves everything refused, and says so', () async {
    final c = controller();
    await c.save(const ProxyConfig.tor());
    tor.starting.completeError(StateError('no network'));
    await pumpEventQueue();

    expect(c.torState, TorState.failed);
    expect(transports, isEmpty);
    expect(await request(c), isNotNull);
  });

  test('a Tor that fails later closes the way out again', () async {
    final c = controller();
    await c.save(const ProxyConfig.tor());
    tor.starting.complete(41234);
    await pumpEventQueue();
    tor.fail();
    await pumpEventQueue();

    expect(c.torState, TorState.failed);
    expect(transports.single.closed, isTrue);
    expect(await request(c), isNotNull);
  });

  test('trying again starts Tor again', () async {
    final c = controller();
    await c.save(const ProxyConfig.tor());
    tor.starting.completeError(StateError('no network'));
    await pumpEventQueue();
    tor.starting = Completer<int>();
    c.retryTor();
    await pumpEventQueue();
    expect(tor.starts, 2);
    tor.starting.complete(5555);
    await pumpEventQueue();
    expect(c.torState, TorState.ready);
  });

  test('turning Tor off stops it, and a start that finishes late does not take over', () async {
    final c = controller();
    await c.save(const ProxyConfig.tor());
    await c.save(null);
    await pumpEventQueue();
    expect(tor.stops, 1);
    expect(c.torState, TorState.off);

    tor.starting.complete(41234);
    await pumpEventQueue();
    expect(c.torState, TorState.off);
    expect(transports.where((t) => t.config?.port == 41234), isEmpty);
  });

  test('a restart with Tor stored starts Tor before anything is sent', () async {
    stored = jsonEncode(const ProxyConfig.tor().toJson());
    final c = controller();
    await c.load();
    await pumpEventQueue();
    expect(tor.starts, 1);
    expect(c.config!.tor, isTrue);
    expect(await request(c), isNotNull, reason: 'it went out before Tor was ready');
  });

  test('a test of the Tor route goes through Tor, and only when it is ready', () async {
    final c = controller();
    await c.save(const ProxyConfig.tor());
    await expectLater(
      c.test(const ProxyConfig.tor(), Uri.parse('https://api.privio.invalid')),
      throwsStateError,
    );
    tor.starting.complete(41234);
    await pumpEventQueue();
    await c.test(const ProxyConfig.tor(), Uri.parse('https://api.privio.invalid'));
    expect(transports.single.requests.single.url.path, '/v1/server');
  });

  group('started again without being asked', () {
    // `testWidgets` for its clock: the waits here are minutes long.
    Future<void> tick(WidgetTester tester, [Duration by = Duration.zero]) async {
      await tester.pump(by);
      // Cancelling a subscription answers outside this test's clock, so the
      // real event loop gets a turn before Tor is asked again.
      for (var i = 0; i < 3; i++) {
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await tester.pump();
      }
    }

    testWidgets('after a failure, and less often each time', (tester) async {
      tor = FakeTor(); // inside this test's own clock
      final c = controller();
      await c.save(const ProxyConfig.tor());
      await tick(tester);
      tor.starting.completeError(StateError('no network'));
      await tick(tester);
      expect(c.torState, TorState.failed);

      await tick(tester, ProxyController.minimumTorRetry);
      expect(tor.starts, 2);
      expect(c.torState, TorState.failed);
      await tick(tester, ProxyController.minimumTorRetry);
      expect(tor.starts, 2, reason: 'the second wait is longer than the first');
      await tick(tester, ProxyController.minimumTorRetry);
      expect(tor.starts, 3);
      expect(transports, isEmpty, reason: 'nothing went direct in between');

      // The network is back: the next turn succeeds, and the waits start over.
      tor.starting = Completer<int>()..complete(41234);
      await tick(tester, const Duration(seconds: 8));
      expect(c.torState, TorState.ready);
      tor.starting = Completer<int>();
      tor.fail();
      await tick(tester);
      final before = tor.starts;
      await tick(tester, ProxyController.minimumTorRetry);
      expect(tor.starts, before + 1);
      await c.save(null);
      await tick(tester);
    });

    testWidgets('and not once Tor has been turned off', (tester) async {
      tor = FakeTor(); // inside this test's own clock
      final c = controller();
      await c.save(const ProxyConfig.tor());
      await tick(tester);
      tor.starting.completeError(StateError('no network'));
      await tick(tester);
      await c.save(null);
      await tick(tester, ProxyController.maximumTorRetry * 2);
      expect(tor.starts, 1);
      expect(c.torState, TorState.off);
    });

    test('when the phone took the port away while the app was not on screen', () async {
      final c = controller();
      await c.save(const ProxyConfig.tor());
      tor.starting.complete(41234);
      await pumpEventQueue();

      tor
        ..listening = false
        ..starting = Completer<int>();
      await c.appResumed();
      await pumpEventQueue();
      expect(c.torState, TorState.connecting);
      expect(transports.single.closed, isTrue);
      expect(await request(c), isNotNull, reason: 'refused until Tor is back');
      // Stopped first: a client that thinks it is running hands back the port
      // that no longer answers.
      expect(tor.stops, 1);
      expect(tor.starts, 2);

      tor.starting.complete(5555);
      await pumpEventQueue();
      expect(transports.last.config!.port, 5555);
      expect(await request(c), isNull);
    });

    test('but a Tor that still answers is left alone', () async {
      final c = controller();
      await c.save(const ProxyConfig.tor());
      tor.starting.complete(41234);
      await pumpEventQueue();
      await c.appResumed();
      await pumpEventQueue();
      expect(tor.starts, 1);
      expect(c.torState, TorState.ready);
    });
  });

  test('says each time it is ready, so that what was refused can be fetched', () async {
    var ready = 0;
    final c = controller()..onTorReady = () => ready += 1;
    await c.save(const ProxyConfig.tor());
    await pumpEventQueue();
    expect(ready, 0);
    tor.starting.complete(41234);
    await pumpEventQueue();
    expect(ready, 1);
  });

  test('its folder is created: the binding does not, and fails without it', () async {
    final support = Directory.systemTemp.createTempSync('privio-tor-');
    addTearDown(() => support.deleteSync(recursive: true));
    final directory = await prepareTorDirectory(support);
    // Exactly what `third_party/tor_dart/lib/tor.dart` does next.
    await Directory('${directory.path}/tor_state').create();
    expect(Directory('${support.path}/tor/tor_state').existsSync(), isTrue);
    // And a second start finds it there already.
    await prepareTorDirectory(support);
  });
}
