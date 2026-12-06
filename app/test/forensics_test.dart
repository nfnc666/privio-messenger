import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:privio/media/picked_file.dart';

/// What a phone that has been taken gives up.
///
/// Everything Privio writes to disk on purpose is sealed. These are the two
/// things it wrote, or caused to be written, without meaning to: the copy a
/// file picker makes of whatever is attached, and the words a keyboard learns
/// from whatever is typed.
class _CountingPicker extends FilePickerPlatform {
  int cleared = 0;

  @override
  Future<void> clearTemporaryFiles() async => cleared += 1;
}

final class _File extends PlatformFile {
  _File({this.fails = false});

  final bool fails;

  @override
  Future<Uint8List> readAsBytes() async {
    if (fails) throw const FileSystemException('gone');
    return Uint8List.fromList([1, 2, 3]);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Iterable<File> _sources() => Directory('lib')
    .listSync(recursive: true)
    .whereType<File>()
    .where((file) => file.path.endsWith('.dart') && !file.path.contains('/l10n/'));

void main() {
  group('the copy a file picker leaves behind', () {
    late _CountingPicker picker;
    late FilePickerPlatform before;

    setUp(() {
      before = FilePickerPlatform.instance;
      picker = _CountingPicker();
      FilePickerPlatform.instance = picker;
    });
    tearDown(() => FilePickerPlatform.instance = before);

    test('is removed as soon as the file has been read', () async {
      expect(await readPicked(_File()), [1, 2, 3]);
      expect(picker.cleared, 1);
    });

    test('is removed when the file could not be read, too', () async {
      await expectLater(readPicked(_File(fails: true)), throwsA(isA<FileSystemException>()));
      expect(picker.cleared, 1, reason: 'a failed read still left a copy');
    });

    test('clearing never fails the thing that asked for it', () async {
      FilePickerPlatform.instance = before; // No picker on this machine at all.
      await forgetPickedFiles();
    });

    test('no screen reads a picked file any other way', () {
      for (final file in _sources()) {
        final source = file.readAsStringSync();
        if (file.path.endsWith('picked_file.dart')) continue;
        if (!source.contains('FilePicker.pick')) continue;
        expect(
          RegExp(r'picked\w*\.readAsBytes\(\)|\.readAsByteStream\(\)').hasMatch(source),
          isFalse,
          reason: '${file.path} reads a picked file directly, and leaves the copy',
        );
        expect(source, contains('readPicked('), reason: '${file.path} picks a file and never reads it through readPicked');
      }
    });

    test('starting and signing out both clear what is left', () {
      final state = File('lib/core/app_state.dart').readAsStringSync();
      final start = state.substring(state.indexOf('Future<void> initialise()'));
      expect(start.substring(0, start.indexOf('_setProgress(0.15)')), contains('forgetPickedFiles()'));
      final out = state.substring(state.indexOf('Future<void> signOut()'));
      expect(out.substring(0, out.indexOf('services.api.logout()')), contains('forgetPickedFiles()'));
    });
  });

  test('no text field lets the keyboard learn from what is typed into it', () {
    // Android's keyboards keep the words they see, to suggest them later, in a
    // dictionary that belongs to the keyboard and outlives every message. The
    // flag asks them not to; iOS has no such flag and ignores it.
    final field = RegExp(r'\b(?:TextField|TextFormField)\(');
    var seen = 0;
    for (final file in _sources()) {
      final source = file.readAsStringSync();
      for (final match in field.allMatches(source)) {
        seen += 1;
        // The arguments of this one call: up to where its parenthesis closes.
        var depth = 0;
        var end = match.end - 1;
        for (; end < source.length; end++) {
          if (source[end] == '(') depth += 1;
          if (source[end] == ')' && --depth == 0) break;
        }
        expect(
          source.substring(match.start, end),
          contains('enableIMEPersonalizedLearning: false'),
          reason: '${file.path}: a field at offset ${match.start} lets the keyboard learn',
        );
      }
    }
    expect(seen, greaterThan(40), reason: 'the scan found no fields to check');
  });
}
