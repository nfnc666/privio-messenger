import 'dart:async';

import 'package:path_provider/path_provider.dart';
import 'package:tor/tor.dart';

import 'embedded_tor.dart';

EmbeddedTor create() => _ArtiTor();

/// Arti, the Tor Project's Tor in Rust, built from source by
/// app/scripts/build_tor.sh. See docs/tor.md.
class _ArtiTor implements EmbeddedTor {
  @override
  Future<int> start() async {
    final tor = await Tor.init();
    // The app's own support directory: the consensus and guard state are kept
    // between starts, which is what makes the second start fast, and nothing
    // in them is about the account or the people in it.
    final base = await getApplicationSupportDirectory();
    await tor.start(dataDirPath: '${base.path}/tor');
    final port = tor.port;
    if (port <= 0) throw StateError('Tor did not start');
    return port;
  }

  @override
  Future<void> stop() => Tor.instance.stop();

  @override
  Stream<void> get failures => Tor.instance.failures.stream.map((_) {});
}
