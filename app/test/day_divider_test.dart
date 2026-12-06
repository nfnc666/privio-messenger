import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:privio/core/app_state.dart';
import 'package:privio/core/secure_store.dart';
import 'package:privio/data/message_store.dart';
import 'package:privio/l10n/app_localizations.dart';
import 'package:privio/l10n/chat_text.dart';
import 'package:privio/models/models.dart';
import 'package:privio/screens/chat_screen.dart';

import 'widget_test.dart' show quietServices, wrap;

/// Which day a message is from.
///
/// A bubble shows the time and nothing else, so "14:02" under "23:50" said
/// nothing about which day either was. A line now names the day wherever it
/// changes.
void main() {
  setUpAll(initializeDateFormatting);

  group('the words for a day', () {
    final now = DateTime(2026, 11, 4, 9, 30); // a Wednesday

    Future<String> said(String locale, DateTime day) async =>
        dayWords(await AppText.delegate.load(Locale(locale)), day, now: now);

    test('today and yesterday are said as words', () async {
      expect(await said('en', DateTime(2026, 11, 4, 0, 1)), 'Today');
      expect(await said('de', DateTime(2026, 11, 4, 23, 59)), 'Heute');
      expect(await said('en', DateTime(2026, 11, 3, 23, 59)), 'Yesterday');
      expect(await said('de', DateTime(2026, 11, 3, 0, 0)), 'Gestern');
    });

    test('yesterday is the calendar day before, not the last twenty-four hours', () async {
      // 09:31 two days ago is within 48 hours of now, and is not yesterday.
      expect(await said('en', DateTime(2026, 11, 2, 9, 31)), isNot('Yesterday'));
      // And 00:05 today is less than a day after 23:55, and is not the same day.
      final justAfterMidnight = DateTime(2026, 11, 4, 0, 5);
      final text = await AppText.delegate.load(const Locale('en'));
      expect(dayWords(text, DateTime(2026, 11, 3, 23, 55), now: justAfterMidnight), 'Yesterday');
    });

    test('earlier this year has its weekday, in the reader\'s language', () async {
      expect(await said('en', DateTime(2026, 11, 2)), 'Monday, November 2');
      expect(await said('de', DateTime(2026, 11, 2)), 'Montag, 2. November');
      expect(await said('fr', DateTime(2026, 11, 2)), 'lundi 2 novembre');
    });

    test('another year has its year', () async {
      expect(await said('en', DateTime(2025, 12, 31)), 'December 31, 2025');
      expect(await said('de', DateTime(2025, 12, 31)), '31. Dezember 2025');
    });
  });

  testWidgets('a chat names each day once, above its first message', (tester) async {
    tester.view.physicalSize = const Size(390 * 3, 1600 * 3);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);

    final now = clock.now();
    final today = DateTime(now.year, now.month, now.day, 12);
    Message at(String id, DateTime when, {bool mine = false}) =>
        Message(id: id, clientId: id, body: id, sentAt: when, isMine: mine);

    final services = await quietServices();
    services.store
      ..upsertUser(const KnownUser(accountId: 'account-bob', username: 'bob'))
      ..append('account-bob', at('vorgestern', today.subtract(const Duration(days: 40))))
      ..append('account-bob', at('gestern früh', today.subtract(const Duration(days: 1, hours: 3))))
      ..append('account-bob', at('gestern spät', today.subtract(const Duration(days: 1)), mine: true))
      ..append('account-bob', at('heute', today));
    final state = AppState(services: services, store: InMemorySecureStore());
    await state.initialise();
    addTearDown(state.conversations.stop);

    await tester.pumpWidget(wrap(const ChatScreen(accountId: 'account-bob', title: 'bob'), state));
    await tester.pumpAndSettle();

    double y(Finder finder) => tester.getTopLeft(finder).dy;
    expect(find.byKey(const Key('chat-day')), findsNWidgets(3), reason: 'three days, three lines');
    expect(find.text('Today'), findsOneWidget);
    expect(find.text('Yesterday'), findsOneWidget);

    // Each line sits above the first message of its day, and the second
    // message of yesterday has no line of its own.
    expect(y(find.text('Yesterday')), lessThan(y(find.text('gestern früh'))));
    expect(y(find.text('gestern früh')), lessThan(y(find.text('gestern spät'))));
    expect(y(find.text('gestern spät')), lessThan(y(find.text('Today'))));
    expect(y(find.text('Today')), lessThan(y(find.text('heute'))));
    // The list builds outwards from where it opens, so the lines are not
    // found top to bottom: the highest of the three is the one that counts.
    final days = find.byKey(const Key('chat-day'));
    final highest = [for (var i = 0; i < 3; i++) y(days.at(i))].reduce((a, b) => a < b ? a : b);
    expect(highest, lessThan(y(find.text('vorgestern'))),
        reason: 'the first message of all has its day too');
    await tester.pump(const Duration(seconds: 1));
  });
}
