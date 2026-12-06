import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:privio/core/app_state.dart';
import 'package:privio/core/secure_store.dart';
import 'package:privio/data/message_store.dart';
import 'package:privio/screens/group_info_screen.dart';
import 'package:privio/widgets/role_badge.dart';

import 'widget_test.dart' show quietServices, wrap;

/// What a group's page puts where.
///
/// The timer sat under the member list — in a large group, a long scroll
/// below the name — renaming shared a card with leaving, and who runs the
/// group was the tail of a grey line under each name.

http.Response _json(Object body) =>
    http.Response(jsonEncode(body), 200, headers: {'content-type': 'application/json'});

Future<AppState> _group({required bool amAdmin}) async {
  final services = await quietServices(
    client: MockClient((request) async {
      if (request.url.path == '/v1/groups/g1') {
        return _json({
          'id': 'g1',
          'role': amAdmin ? 'admin' : 'member',
          'members': [
            {'id': 'acc-ben', 'username': 'ben', 'role': 'member'},
            {'id': 'acc-me', 'username': 'anna', 'role': amAdmin ? 'admin' : 'member'},
            {'id': 'acc-cem', 'username': 'cem', 'role': 'member'},
            {'id': 'acc-dua', 'username': 'dua', 'role': 'admin'},
          ],
        });
      }
      return _json(const {'contacts': <Object>[], 'envelopes': <Object>[], 'more': false});
    }),
  );
  services.store.upsertGroup(
    GroupInfo(groupId: 'g1', name: 'PrivioNews', role: amAdmin ? 'admin' : 'member'),
  );
  final state = AppState(services: services, store: InMemorySecureStore());
  await state.initialise();
  state.conversations.accountId = 'acc-me';
  return state;
}

Future<void> _open(WidgetTester tester, AppState state) async {
  tester.view.physicalSize = const Size(390 * 3, 2000 * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  addTearDown(state.conversations.stop);
  await tester.pumpWidget(wrap(const GroupInfoScreen(groupId: 'g1'), state));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
  await tester.pumpAndSettle();
}

double _y(WidgetTester tester, String label) => tester.getTopLeft(find.text(label)).dy;

void main() {
  testWidgets('what can be set comes before who is here, and the ways out come last',
      (tester) async {
    await _open(tester, await _group(amAdmin: true));

    final settings = _y(tester, 'SETTINGS');
    final members = _y(tester, '4 MEMBERS');
    expect(settings, lessThan(members));
    for (final row in ['Disappearing messages', 'Rename group', 'Description']) {
      expect(_y(tester, row), inExclusiveRange(settings, members), reason: row);
    }
    final lastMember = _y(tester, 'cem');
    expect(_y(tester, 'Leave group'), greaterThan(lastMember));
    expect(_y(tester, 'Delete group for everyone'), greaterThan(lastMember));
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('admins are first, and wear the role beside their name', (tester) async {
    await _open(tester, await _group(amAdmin: true));

    // The server's order was ben, anna, cem, dua. Admins first, each part in
    // the order it came.
    final order = ['anna', 'dua', 'ben', 'cem'];
    for (var i = 1; i < order.length; i++) {
      expect(_y(tester, order[i - 1]), lessThan(_y(tester, order[i])),
          reason: '${order[i - 1]} before ${order[i]}');
    }

    expect(find.byType(RoleBadge), findsNWidgets(2));
    for (final admin in ['anna', 'dua']) {
      final tile = find.ancestor(of: find.text(admin), matching: find.byType(ListTile));
      expect(find.descendant(of: tile, matching: find.widgetWithText(RoleBadge, 'Admin')),
          findsOneWidget, reason: admin);
    }
    // And the line under the name is who it is, not who and what.
    expect(find.text('@anna'), findsOneWidget);
    expect(find.text('@dua'), findsOneWidget);
    expect(find.textContaining('·'), findsNothing);
    await tester.pump(const Duration(seconds: 1));
  });

  testWidgets('a member sees the timer and the way out, and nothing only an admin can do',
      (tester) async {
    await _open(tester, await _group(amAdmin: false));

    expect(_y(tester, 'Disappearing messages'), lessThan(_y(tester, '4 MEMBERS')));
    expect(find.text('Rename group'), findsNothing);
    expect(find.text('Delete group for everyone'), findsNothing);
    expect(find.text('Leave group'), findsOneWidget);
    expect(find.byType(RoleBadge), findsOneWidget, reason: 'dua, the one admin');
    await tester.pump(const Duration(seconds: 1));
  });
}
