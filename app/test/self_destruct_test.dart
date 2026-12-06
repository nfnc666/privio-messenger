import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:privio/core/app_state.dart';
import 'package:privio/core/failure.dart';
import 'package:privio/core/passcode.dart';
import 'package:privio/core/secure_store.dart';
import 'package:privio/data/message_store.dart';
import 'package:privio/disguise/skin.dart';
import 'package:privio/l10n/app_localizations.dart';
import 'package:privio/models/models.dart';
import 'package:privio/screens/pin_screen.dart';
import 'package:privio/theme/privio_theme.dart';

import 'duress_test.dart' show Device, FakeWipeServer, SocketFailure;

/// An account that destroys itself after five wrong codes at the lock screen
/// — when, and only when, its owner turned that on.
///
/// The server here answers the way the real one does: arming takes the account
/// password and stores what it was given, and a wipe is honoured for exactly
/// that and nothing else.
class SelfDestructServer extends FakeWipeServer {
  SelfDestructServer({super.reachable});

  static const password = 'correct-horse-battery';
  String? armedWith;

  @override
  http.Response call(http.Request request) {
    if (!reachable) throw const SocketFailure();
    if (request.url.path == '/v1/accounts/me/self-destruct') {
      final body = jsonDecode(request.body) as Map<String, dynamic>;
      if (body['currentPassword'] != password) {
        return http.Response(
          jsonEncode({'error': 'invalid_credentials', 'message': 'no'}),
          401,
          headers: {'content-type': 'application/json'},
        );
      }
      armedWith = body['secret'] as String?;
      return http.Response(
        jsonEncode({'armed': armedWith != null}),
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    // The wipe route takes the duress code or this device's own secret.
    duressCode = armedWith ?? 'nothing-opens-this';
    return super.call(request);
  }
}

Future<Device> lockedDevice({InMemorySecureStore? store, SelfDestructServer? server}) async {
  final fresh = store == null;
  store ??= InMemorySecureStore();
  if (fresh) {
    await store.writeSession(token: 'session', username: 'nina', accountId: 'acc-nina');
    await store.setPasscode('1234', PasscodeKind.digits4);
  }
  final archive = InMemoryMessageStore()
    ..upsertUser(const KnownUser(accountId: 'acc-alice', username: 'alice'))
    ..append(
      'acc-alice',
      Message(id: '1', body: 'what they want to read', sentAt: DateTime(2026), isMine: false),
    );
  final device = Device(server: server ?? SelfDestructServer(), store: store, archive: archive);
  await device.boot();
  return device;
}

Future<void> wrong(Device device, int times) async {
  for (var i = 0; i < times; i++) {
    expect(await device.state.unlockWithPasscode('000$i'), isFalse);
  }
}

bool intact(Device device) => device.archive.conversations().isNotEmpty;

void main() {
  test('it is off unless somebody turned it on: wrong codes cost nothing', () async {
    final device = await lockedDevice();
    expect(device.state.selfDestructArmed, isFalse);
    await wrong(device, 12);
    expect(intact(device), isTrue);
    expect(device.server.wipeAttempts, isEmpty);
    expect(device.state.unlocksLeft, isNull);
    expect(await device.state.unlockWithPasscode('1234'), isTrue);
  });

  test('turning it on takes the account password', () async {
    final device = await lockedDevice();
    final refused = await device.state.setSelfDestruct(armed: true, password: 'a guess');
    expect(refused?.kind, FailureKind.invalidPassword);
    expect(device.state.selfDestructArmed, isFalse);
    expect(await device.store.readSelfDestructSecret(), isNull);

    expect(await device.state.setSelfDestruct(armed: true, password: SelfDestructServer.password), isNull);
    expect(device.state.selfDestructArmed, isTrue);
    final secret = await device.store.readSelfDestructSecret();
    expect(base64Decode(secret!).length, 32, reason: 'a secret no person chose');
    expect((device.server as SelfDestructServer).armedWith, secret);
  });

  test('four wrong codes and then the right one: nothing is lost, and the count starts again', () async {
    final device = await lockedDevice();
    await device.state.setSelfDestruct(armed: true, password: SelfDestructServer.password);
    await wrong(device, 2);
    expect(device.state.unlocksLeft, 3);
    await wrong(device, 2);
    expect(device.state.unlocksLeft, 1);
    expect(await device.state.unlockWithPasscode('1234'), isTrue);
    expect(device.state.unlocksLeft, isNull);
    expect(await device.store.readFailedUnlocks(), 0);
    expect(intact(device), isTrue);

    device.state.lock();
    await wrong(device, 4);
    expect(intact(device), isTrue, reason: 'the earlier four were forgiven');
  });

  test('the fifth wrong code destroys the account, here and on the server', () async {
    final device = await lockedDevice();
    await device.state.setSelfDestruct(armed: true, password: SelfDestructServer.password);
    final secret = await device.store.readSelfDestructSecret();

    await wrong(device, 4);
    expect(intact(device), isTrue);
    expect(await device.state.unlockWithPasscode('0009'), isFalse, reason: 'it looks like one more wrong code');
    await Future<void>.delayed(Duration.zero);

    expect(intact(device), isFalse);
    expect(await device.store.readToken(), isNull);
    expect(await device.store.hasPasscode(), isFalse);
    expect(device.server.wipeAttempts, [secret]);
    expect(device.state.selfDestructArmed, isFalse);

    // The code that used to open it opens nothing: there is nothing behind it.
    expect(await device.state.unlockWithPasscode('1234'), isFalse);
    expect(device.state.stage, AppStage.welcome);
  });

  test('closing the app does not reset the count', () async {
    final first = await lockedDevice();
    await first.state.setSelfDestruct(armed: true, password: SelfDestructServer.password);
    await wrong(first, 3);

    // The same phone, started again.
    final again = await lockedDevice(store: first.store, server: first.server as SelfDestructServer);
    expect(again.state.selfDestructArmed, isTrue);
    expect(again.state.unlocksLeft, 2);
    await wrong(again, 2);
    expect(intact(again), isFalse);
  });

  test('with no network the phone is still emptied', () async {
    final device = await lockedDevice();
    await device.state.setSelfDestruct(armed: true, password: SelfDestructServer.password);
    device.server.reachable = false;
    await wrong(device, 5);
    expect(intact(device), isFalse);
    expect(await device.store.readToken(), isNull);
  });

  test('a code that is not yet the right length is not an attempt', () async {
    final device = await lockedDevice();
    await device.state.setSelfDestruct(armed: true, password: SelfDestructServer.password);
    for (var i = 0; i < 20; i++) {
      await device.state.unlockWithPasscode('12');
    }
    expect(device.state.unlocksLeft, isNull);
    expect(intact(device), isTrue);
  });

  test('it cannot share a phone with the calculator disguise', () async {
    final device = await lockedDevice();
    await device.state.setDisguise(CalculatorSkin.values.first);
    expect(device.state.selfDestructAvailable, isFalse);
    expect(await device.state.setSelfDestruct(armed: true, password: SelfDestructServer.password), isNotNull);
    expect(device.state.selfDestructArmed, isFalse);

    // And the other way round: putting the disguise on takes it off.
    await device.state.setDisguise(null);
    await device.state.setSelfDestruct(armed: true, password: SelfDestructServer.password);
    expect(device.state.selfDestructArmed, isTrue);
    await device.state.setDisguise(CalculatorSkin.values.first);
    expect(device.state.selfDestructArmed, isFalse);
    expect(await device.store.readSelfDestructSecret(), isNull);
    await wrong(device, 8);
    expect(intact(device), isTrue, reason: 'eight sums are not eight attacks');
  });

  test('turning the lock off, or the protection off, disarms it', () async {
    final device = await lockedDevice();
    await device.state.setSelfDestruct(armed: true, password: SelfDestructServer.password);
    expect(await device.state.setSelfDestruct(armed: false, password: SelfDestructServer.password), isNull);
    expect(device.state.selfDestructArmed, isFalse);
    expect((device.server as SelfDestructServer).armedWith, isNull);
    await wrong(device, 8);
    expect(intact(device), isTrue);

    await device.state.setSelfDestruct(armed: true, password: SelfDestructServer.password);
    await device.state.unlockWithPasscode('1234');
    await device.state.clearScreenLock();
    expect(device.state.selfDestructArmed, isFalse);
    expect(await device.store.readSelfDestructSecret(), isNull);
  });

  testWidgets('the lock screen says how many wrong codes are left, once one has been wrong',
      (tester) async {
    final device = await tester.runAsync(lockedDevice);
    await tester.runAsync(
      () => device!.state.setSelfDestruct(armed: true, password: SelfDestructServer.password),
    );
    await tester.pumpWidget(PrivioScope(
      notifier: device!.state,
      child: MaterialApp(
        theme: PrivioTheme.dark(),
        localizationsDelegates: AppText.localizationsDelegates,
        supportedLocales: AppText.supportedLocales,
        home: const PinScreen(),
      ),
    ));
    expect(find.byKey(const Key('pin-attempts-left')), findsNothing, reason: 'nothing wrong yet');

    await tester.runAsync(() => wrong(device, 3));
    await tester.pump();
    expect(find.text('2 more wrong codes delete the account.'), findsOneWidget);
    await tester.runAsync(() => wrong(device, 1));
    await tester.pump();
    expect(find.text('1 more wrong code deletes the account.'), findsOneWidget);
  });
}
