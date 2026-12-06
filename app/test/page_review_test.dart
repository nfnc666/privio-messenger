import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privio/core/app_state.dart';
import 'package:privio/core/secure_store.dart';
import 'package:privio/l10n/app_localizations.dart';
import 'package:privio/screens/account_screen.dart';
import 'package:privio/screens/auth_screen.dart';
import 'package:privio/screens/profile_edit_screen.dart';
import 'package:privio/theme/privio_theme.dart';

import 'widget_test.dart' show quietServices;

/// What a walk through every screen on a small phone found.
Future<void> _show(WidgetTester tester, Widget screen, {String locale = 'de', double scale = 1}) async {
  tester.view.physicalSize = const Size(360 * 2, 740 * 2);
  tester.view.devicePixelRatio = 2;
  addTearDown(tester.view.reset);
  final state = AppState(services: await quietServices(), store: InMemorySecureStore());
  await tester.runAsync(state.initialise);
  addTearDown(state.conversations.stop);
  await tester.pumpWidget(PrivioScope(
    notifier: state,
    child: MaterialApp(
      theme: PrivioTheme.dark(),
      locale: Locale(locale),
      localizationsDelegates: AppText.localizationsDelegates,
      supportedLocales: AppText.supportedLocales,
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)),
        child: child!,
      ),
      home: screen,
    ),
  ));
  await tester.pump(const Duration(seconds: 1));
}

void main() {
  testWidgets('the password field speaks the reader\'s language', (tester) async {
    await _show(tester, const AuthScreen(mode: AuthMode.signUp));
    expect(find.text('Passwort'), findsOneWidget);
    expect(find.text('password'), findsNothing, reason: 'an English word left in a German screen');
  });

  testWidgets('the address buttons stay on one line on a small phone with large text', (tester) async {
    await _show(tester, const AccountScreen(), scale: 1.35);
    for (final label in ['Link kopieren', 'QR-Code']) {
      final box = tester.getSize(find.text(label));
      final line = tester.widget<Text>(find.text(label)).style?.fontSize ?? 14;
      expect(box.height, lessThan(line * 1.35 * 2), reason: '$label wrapped onto two lines');
    }
  });

  testWidgets('the profile title is whole beside Cancel and Save on a small phone', (tester) async {
    await _show(tester, const ProfileEditScreen());
    final title = find.text('Profil bearbeiten');
    expect(title, findsOneWidget);
    final painter = TextPainter(
      text: TextSpan(text: 'Profil bearbeiten', style: tester.widget<Text>(title).style ?? DefaultTextStyle.of(tester.element(title)).style),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout(maxWidth: tester.getSize(title).width);
    expect(painter.didExceedMaxLines, isFalse, reason: 'the title was cut off');
    expect(find.text('Abbrechen'), findsOneWidget);
  });
}
