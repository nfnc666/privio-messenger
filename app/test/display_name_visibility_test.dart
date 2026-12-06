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
import 'package:privio/data/message_store.dart';
import 'package:privio/l10n/app_localizations.dart';
import 'package:privio/screens/privacy_screen.dart';
import 'package:privio/security/screen_shield.dart';
import 'package:privio/services/backup_service.dart';
import 'package:privio/services/channel_service.dart';
import 'package:privio/services/messaging_service.dart';
import 'package:privio/theme/accent.dart';
import 'package:privio/theme/privio_theme.dart';

import 'screen_shield_test.dart' show FakeShield;
import 'support/fake_voice.dart';

/// What the app sent as privacy changes, in order.
final List<Map<String, dynamic>> _sent = [];
Map<String, dynamic> _stored = {};
bool _refuse = false;

http.Client _server() => MockClient((request) async {
      final path = request.url.path;
      if (request.method == 'PATCH' && path == '/v1/accounts/me') {
        if (_refuse) return http.Response('{"error":"nope","message":"no"}', 500);
        final privacy =
            (jsonDecode(request.body) as Map<String, dynamic>)['privacy'] as Map<String, dynamic>;
        _sent.add(privacy);
        _stored = {..._stored, ...privacy};
        return http.Response(jsonEncode({'privacy': _stored}), 200,
            headers: {'content-type': 'application/json'});
      }
      if (request.method == 'POST' && (path == '/v1/accounts' || path == '/v1/sessions')) {
        final username = (jsonDecode(request.body) as Map<String, dynamic>)['username'] as String;
        return http.Response(
          jsonEncode({
            'token': 'token-$username',
            'accountId': 'acc-$username',
            'username': username,
            'deviceId': 'device-1',
          }),
          path == '/v1/accounts' ? 201 : 200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path == '/v1/keys/count') {
        return http.Response(
          jsonEncode(const {'remaining': 50}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      if (path == '/v1/accounts/me') {
        return http.Response(
          jsonEncode({
            'accountId': 'acc',
            'username': 'x',
            'avatarMediaId': null,
            'privacy': _stored,
            'twoFactorEnabled': false,
            'duressCodeSet': false,
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      }
      return http.Response(
        jsonEncode(const {'contacts': [], 'envelopes': [], 'more': false, 'channels': []}),
        200,
        headers: {'content-type': 'application/json'},
      );
    });

Future<PrivioServices> _services() async {
  final api = PrivioApiClient(baseUrl: Uri.parse('https://api.test'), client: _server());
  final crypto = await PrivioCrypto.open(InMemoryCryptoStorage());
  final messaging = MessagingService(api: api, crypto: crypto);
  return PrivioServices(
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
  );
}

Future<AppState> _appOver(SecureStore store, FakeShield shield) async {
  final state = AppState(services: await _services(), store: store, screenShield: shield);
  await state.initialise();
  return state;
}

Widget _privacyOver(AppState state) => PrivioScope(
      notifier: state,
      child: ListenableBuilder(
        listenable: Listenable.merge([state, state.screenShield]),
        builder: (context, _) => MaterialApp(
          theme: PrivioTheme.dark(),
          localizationsDelegates: AppText.localizationsDelegates,
          supportedLocales: AppText.supportedLocales,
          home: const PrivacyScreen(),
        ),
      ),
    );

Future<void> _settle(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
}


Future<AppState> _signedIn(WidgetTester tester) async {
  final state = await tester.runAsync(
    () => _appOver(InMemorySecureStore(), FakeShield(ScreenShieldCapability.blocking)),
  ) as AppState;
  await tester.runAsync(() => state.signIn(username: 'alice', password: 'correct-horse'));
  addTearDown(state.conversations.stop);
  return state;
}

/// Who may read the display name: the incognito profile.
void main() {
  setUp(() {
    _sent.clear();
    _stored = {};
    _refuse = false;
  });

  testWidgets('everyone, until the account says otherwise', (tester) async {
    final state = await _signedIn(tester);
    await tester.runAsync(state.security.load);
    expect(state.security.displayNameVisibility, 'everyone');
  });

  testWidgets('what the server holds is what the screen says', (tester) async {
    _stored = {'displayName': 'nobody'};
    final state = await _signedIn(tester);
    await tester.pumpWidget(_privacyOver(state));
    await _settle(tester);

    final row = find.byKey(const Key('privacy-display-name'));
    expect(row, findsOneWidget);
    expect(find.descendant(of: row, matching: find.text('Nobody')), findsOneWidget);
  });

  testWidgets('choosing "My contacts" sends exactly that and nothing else', (tester) async {
    final state = await _signedIn(tester);
    await tester.pumpWidget(_privacyOver(state));
    await _settle(tester);

    await tester.tap(find.byKey(const Key('privacy-display-name')));
    await tester.pumpAndSettle();
    // Said before the choice, so nobody hides their name without knowing what
    // people see instead.
    expect(find.text('Hidden, people see only your @username.'), findsOneWidget);
    await tester.tap(find.byKey(const Key('display-name-contacts')));
    await tester.pumpAndSettle();
    await _settle(tester);

    expect(_sent, [
      {'displayName': 'contacts'},
    ]);
    expect(state.security.displayNameVisibility, 'contacts');
    // The status setting is its own decision and was not touched.
    expect(state.security.profileStatus, 'everyone');
  });

  testWidgets('a change the server refused is not shown as made', (tester) async {
    final state = await _signedIn(tester);
    await tester.runAsync(state.security.load);
    _refuse = true;
    await tester.runAsync(() => state.security.setDisplayNameVisibility('nobody'));
    expect(state.security.displayNameVisibility, 'everyone');
    expect(state.security.failure, isNotNull);
  });

  testWidgets('a value the server does not know is never sent', (tester) async {
    final state = await _signedIn(tester);
    await tester.runAsync(() => state.security.setDisplayNameVisibility('friends-of-friends'));
    expect(_sent, isEmpty);
  });
}
