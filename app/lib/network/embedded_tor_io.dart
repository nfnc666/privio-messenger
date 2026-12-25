import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:tor/tor.dart';

import 'embedded_tor.dart';

EmbeddedTor create() => _ArtiTor();

/// Arti, the Tor Project's Tor in Rust, built from source by
/// app/scripts/build_tor.sh. See docs/tor.md.
class _ArtiTor implements EmbeddedTor {
  int _port = -1;

  @override
  Future<int> start() async {
    final tor = await Tor.init();
    // The app's own support directory: the consensus and guard state are kept
    // between starts, which is what makes the second start fast, and nothing
    // in them is about the account or the people in it.
    final directory = await prepareTorDirectory(await getApplicationSupportDirectory());
    await tor.start(dataDirPath: directory.path);
    final port = tor.port;
    if (port <= 0) throw StateError('Tor did not start');
    return _port = port;
  }

  @override
  Future<bool> isListening() async {
    if (_port <= 0) return false;
    try {
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        _port,
        timeout: const Duration(seconds: 2),
      );
      socket.destroy();
      return true;
    } on Object {
      return false;
    }
  }

  @override
  Future<void> stop() {
    _port = -1;
    return Tor.instance.stop();
  }

  @override
  Stream<void> get failures => Tor.instance.failures.stream.map((_) {});
}

/// The folder Tor keeps its state in, under [support], created if it is not
/// there yet.
///
/// The binding creates its two folders inside it without creating the folder
/// itself. Handed one that does not exist, it fails before Tor has started,
/// on every start of every device.
@visibleForTesting
Future<Directory> prepareTorDirectory(Directory support) =>
    Directory('${support.path}/tor').create(recursive: true);
