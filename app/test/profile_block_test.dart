import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:privio/core/app_state.dart';
import 'package:privio/core/secure_store.dart';
import 'package:privio/crypto/sealed_sender.dart';
import 'package:privio/screens/contact_profile_screen.dart';

import 'sealed_sender_crypto_test.dart' show FakeIssuer, aliceId, bobId;
import 'widget_test.dart' show quietServices, wrap;

/// Blocking somebody from their profile. The server's list is half of it: what
/// a blocked account seals is dropped on this device, so the device has to
/// learn of it too, and the key that lets them in has to change.
void main() {
  setUpAll(() async => expect(await SealedSender.load(), isTrue));

  Future<AppState> open(WidgetTester tester, Set<String> blocked) async {
    final issuer = FakeIssuer();
    final state = await tester.runAsync(() async {
      final client = MockClient((request) async {
        final path = request.url.path;
        http.Response json(Object body) => http.Response(jsonEncode(body), 200,
            headers: {'content-type': 'application/json'},);
        if (path == '/v1/users/id/$bobId') {
          return json({
            'id': bobId, 'username': 'bob', 'displayName': 'Bob', 'avatarMediaId': null,
            'avatarUpdatedAt': null, 'lastSeenAt': null, 'status': null, 'isContact': true,
            'isBlocked': blocked.contains(bobId),
          });
        }
        if (path == '/v1/blocks' && request.method == 'POST') {
          blocked.add((jsonDecode(request.body) as Map)['accountId'] as String);
        } else if (path == '/v1/blocks') {
          return json({
            'blocked': [
              for (final id in blocked)
                {'id': id, 'username': 'bob', 'displayName': null, 'blockedAt': '2026-01-01T00:00:00Z'},
            ],
          });
        } else if (path == '/v1/blocks/$bobId') {
          blocked.remove(bobId);
        } else if (path == '/v1/certificate/trust-root') {
          return json({'trustRoot': base64Encode(issuer.trustRoot)});
        }
        return json(const {'contacts': [], 'envelopes': [], 'more': false, 'avatarMediaId': null});
      });
      final state = AppState(services: await quietServices(client: client), store: InMemorySecureStore());
      await state.initialise();
      await state.services.sealedSender.start(aliceId);
      await state.services.messaging.refreshBlocked();
      return state;
    }) as AppState;
    addTearDown(state.conversations.stop);
    await tester.pumpWidget(wrap(const ContactProfileScreen(accountId: bobId), state));
    await _settle(tester);
    return state;
  }

  testWidgets('blocking: dropped on this device, and the old key no longer opens the door',
      (tester) async {
    final state = await open(tester, {});
    final messaging = state.services.messaging;
    final before = await tester.runAsync(state.services.crypto.profileKey);
    expect(messaging.dropsSealedFrom(bobId), isFalse);

    await _choose(tester, 'Block');
    expect(messaging.dropsSealedFrom(bobId), isTrue);
    expect(await tester.runAsync(state.services.crypto.profileKey), isNot(before));
  });

  testWidgets('unblocking: heard again without a restart', (tester) async {
    final state = await open(tester, {bobId});
    expect(state.services.messaging.dropsSealedFrom(bobId), isTrue);
    await _choose(tester, 'Unblock');
    expect(state.services.messaging.dropsSealedFrom(bobId), isFalse);
  });
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 60)));
    await tester.pump(const Duration(milliseconds: 60));
  }
}

/// Taps the row, then the same word in the dialog it opens.
Future<void> _choose(WidgetTester tester, String label) async {
  await tester.scrollUntilVisible(find.text(label), 120, scrollable: find.byType(Scrollable).first);
  await tester.tap(find.text(label).last);
  await _settle(tester);
  await tester.tap(find.descendant(of: find.byType(AlertDialog), matching: find.widgetWithText(FilledButton, label)));
  await _settle(tester);
}
