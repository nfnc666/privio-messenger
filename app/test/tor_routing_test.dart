import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:privio/network/embedded_tor.dart';
import 'package:privio/network/proxy_config.dart';
import 'package:privio/network/proxy_controller.dart';

import 'proxy_test.dart' show FakeTransport;

/// Tor as the way out of the device: nothing leaves outside Tor while it is
/// chosen, not while it starts, not after it failed.

class FakeTor implements EmbeddedTor {
  Completer<int> starting = Completer<int>();
  int starts = 0;
  int stops = 0;
  final _failures = StreamController<void>.broadcast();

  @override
  Future<int> start() {
    starts += 1;
    return starting.future;
  }

  @override
  Future<void> stop() async => stops += 1;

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
    await c.retryTor();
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
}
