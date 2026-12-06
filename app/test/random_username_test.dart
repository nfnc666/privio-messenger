import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:privio/core/random_username.dart';

/// A name that says nothing about whoever has it, and that the server will
/// take.
void main() {
  // The server's rule for a username, and the form it compares look-alikes by.
  final allowed = RegExp(r'^[a-z0-9_.]{3,32}$');
  String skeleton(String name) => name
      .replaceAll(RegExp('[._]'), '')
      .replaceAll('0', 'o')
      .replaceAll('1', 'l')
      .replaceAll('rn', 'm')
      .replaceAll('vv', 'w');

  test('every name is one the server accepts', () {
    final random = Random(7);
    for (var i = 0; i < 5000; i++) {
      final name = RandomUsername.next(random);
      expect(allowed.hasMatch(name), isTrue, reason: name);
    }
  });

  test('none can be mistaken for another: no 0, no 1, no rn, no vv', () {
    final random = Random(11);
    for (var i = 0; i < 5000; i++) {
      final name = RandomUsername.next(random);
      expect(name.contains(RegExp('[01]')), isFalse, reason: name);
      // Separators are all the look-alike rule takes out of one of these.
      expect(skeleton(name), name.replaceAll('.', ''), reason: name);
    }
  });

  test('there are millions of them, and two draws differ', () {
    expect(RandomUsername.space, greaterThan(5000000));
    final drawn = {for (var i = 0; i < 200; i++) RandomUsername.next()};
    expect(drawn.length, greaterThan(190), reason: 'the platform source is not repeating itself');
  });
}
