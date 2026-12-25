import 'embedded_tor_web.dart' if (dart.library.io) 'embedded_tor_io.dart' as platform;

/// The Tor client inside the app, as the proxy layer sees it: start it and
/// learn the local SOCKS port, stop it, and hear when it fails.
///
/// An interface so that tests run without the native library and without the
/// Tor network. The real one is [EmbeddedTor.native].
abstract interface class EmbeddedTor {
  /// Starts Tor and waits until it has a circuit. The SOCKS port it listens
  /// on, on 127.0.0.1 only.
  Future<int> start();

  Future<void> stop();

  /// Whether the SOCKS port still answers. A phone that suspends the app can
  /// take its listening ports away without telling it.
  Future<bool> isListening();

  /// Says that Tor stopped working after it had started.
  Stream<void> get failures;

  static EmbeddedTor native() => platform.create();
}
