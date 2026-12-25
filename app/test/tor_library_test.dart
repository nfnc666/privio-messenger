import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:privio/crypto/sealed_sender.dart';
import 'package:tor/tor.dart';

/// The Tor library Privio builds from source (app/scripts/build_tor.sh) loads
/// in the same process as libsignal. Both are flutter_rust_bridge crates, and
/// two of them share one runtime only when the generated code and the runtime
/// are the same version and each library is loaded on its own handle.
void main() {
  test('Tor and libsignal load side by side', () async {
    expect(await SealedSender.load(), isTrue, reason: 'libsignal');
    final tor = await Tor.init(enabled: false);
    // A call into the native side, which fails if the bindings and the
    // library disagree.
    tor.hello();
    expect(tor.port, -1, reason: 'not started, so no port is offered');
    expect(await SealedSender.load(), isTrue, reason: 'libsignal still works afterwards');
  });

  group('built from source, never downloaded', () {
    const root = 'third_party/tor_dart';

    test('the build hook has no way to reach the network', () {
      final hook = File('$root/hook/build.dart').readAsStringSync();
      for (final forbidden in ['package:http', 'HttpClient', 'Socket', 'Process.run', 'curl']) {
        expect(hook.contains(forbidden), isFalse, reason: forbidden);
      }
    });

    test('nothing upstream shipped to fetch or link a prebuilt library is left', () {
      for (final path in ['cargokit', 'ios', 'android', 'macos', 'linux', 'windows', 'rust/target/release/deps']) {
        if (path.startsWith('rust/target')) continue; // built here, ignored by git
        expect(Directory('$root/$path').existsSync(), isFalse, reason: path);
      }
      expect(File('$root/.gitignore').readAsStringSync(), contains('rust/target/'));
    });

    test('one flutter_rust_bridge for both native libraries', () {
      final tor = File('$root/rust/Cargo.toml').readAsStringSync();
      final signal = File('third_party/libsignal_dart/rust/Cargo.toml').readAsStringSync();
      final pin = RegExp(r'flutter_rust_bridge = "=([0-9.]+)"');
      expect(pin.firstMatch(tor)!.group(1), pin.firstMatch(signal)!.group(1));
    });

    test('every CI build that compiles libsignal compiles Tor too, with --locked', () {
      final action = File('../.github/actions/build-libsignal/action.yml').readAsStringSync();
      expect(action, contains('app/scripts/build_tor.sh'));
      final script = File('scripts/build_tor.sh').readAsStringSync();
      expect(RegExp(r'cargo build --release(?! --locked)').hasMatch(script), isFalse);
      expect(script, contains('third_party/tor_dart/rust'));
      // Without it OpenSSL does not build for Android, and Tor with it.
      expect(script, contains(r'"RANLIB_${lower}=$bin/llvm-ranlib"'));
    });
  });
}
