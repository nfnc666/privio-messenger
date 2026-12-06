import 'dart:math';

/// A username that says nothing about whoever has it.
///
/// A name somebody thinks up is usually their own name, a nickname, a birth
/// year — the first thing anybody learns about them, given away before the
/// first message. Session and Zangi hand out an identifier instead, and that
/// part of what they do is right. Privio keeps names people can read out to
/// each other and offers one made of two plain words and four digits:
/// `quiet.harbor.4827`.
///
/// Around eleven million of them, which is not a secret and does not need to
/// be: a username is an address, not a password. What it is, is unrelated to
/// the person.
///
/// The digits are 2–9 and the words avoid "rn" and "vv", so a name made here
/// can never be refused as a look-alike of another (see `usernameSkeleton` on
/// the server), and "0" and "1" are never read aloud as "o" and "l".
abstract final class RandomUsername {
  static const List<String> _first = [
    'quiet', 'calm', 'amber', 'silver', 'north', 'south', 'east', 'west', 'early', 'late',
    'bright', 'soft', 'still', 'deep', 'clear', 'pale', 'swift', 'slow', 'wide', 'high',
    'blue', 'green', 'grey', 'red', 'gold', 'cool', 'mild', 'bold', 'kind', 'fair',
    'open', 'plain', 'solid', 'light', 'dusky', 'misty', 'sandy', 'stony', 'leafy', 'windy',
  ];

  static const List<String> _second = [
    'harbor', 'river', 'cedar', 'meadow', 'field', 'forest', 'stone', 'bridge', 'island', 'valley',
    'garden', 'beacon', 'anchor', 'compass', 'window', 'candle', 'pebble', 'willow', 'maple', 'aspen',
    'falcon', 'heron', 'otter', 'badger', 'finch', 'robin', 'salmon', 'beetle', 'cricket', 'spider',
    'canyon', 'summit', 'delta', 'glacier', 'lagoon', 'plateau', 'tundra', 'coast', 'ridge', 'hollow',
  ];

  /// How many different names there are to draw from.
  static int get space => _first.length * _second.length * 8 * 8 * 8 * 8;

  /// One of them. [random] is for tests; the default is the platform's
  /// cryptographic source, because a guessable "random" name is a name.
  static String next([Random? random]) {
    final source = random ?? Random.secure();
    final digits = [for (var i = 0; i < 4; i++) 2 + source.nextInt(8)].join();
    return '${_first[source.nextInt(_first.length)]}.'
        '${_second[source.nextInt(_second.length)]}.$digits';
  }
}
