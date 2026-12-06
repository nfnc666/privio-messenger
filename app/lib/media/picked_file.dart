import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';

/// Reads a file the system picker handed over, and removes the copy the
/// picker made of it.
///
/// On a phone the picker does not give the app the file somebody chose. It
/// copies it into the app's own cache and gives it *that* — and leaves the
/// copy there. Privio then encrypts the bytes and sends them, and the
/// original, unencrypted, sat in the cache until the operating system got
/// round to clearing it: every document and picture ever attached, readable
/// by anybody who can read the app's files off the phone. Nothing else the app
/// writes to disk is in the clear, so this was the one place a seized phone
/// gave up content.
///
/// Every read of a picked file goes through here, and `picked_file_test.dart`
/// refuses a screen that reads one any other way.
Future<Uint8List> readPicked(PlatformFile picked) async {
  try {
    return await picked.readAsBytes();
  } finally {
    await forgetPickedFiles();
  }
}

/// Removes every copy the picker has left in the app's cache.
///
/// Also called when the app starts and when an account signs out: a copy can
/// be left by a pick that was abandoned, or by a version of the app from
/// before this existed.
///
/// Never throws. On a platform with no picker, or where the picker makes no
/// copies, there is nothing to remove and that is not an error.
Future<void> forgetPickedFiles() async {
  try {
    await FilePicker.clearTemporaryFiles();
  } on Object {
    // Nothing to clear here, or no way to.
  }
}
