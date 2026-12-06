// SPDX-FileCopyrightText: 2026 Foundation Devices Inc.
//
// SPDX-License-Identifier: MIT

import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';

import 'rust/frb_generated.dart';

/// Privio: loads the library the build hook registered (hook/build.dart),
/// exactly as the vendored libsignal binding does, instead of upstream's
/// `tor.framework`, which came from the cargokit plugin projects Privio does
/// not ship. Not ExternalLibrary.process(): FRB's unprefixed C symbols
/// collide across the two FRB crates in this app.
Future<void> ensureRustLibInit() async {
  if (!RustLib.instance.initialized) {
    await RustLib.init(externalLibrary: _hookedLibrary());
  }
}

ExternalLibrary? _hookedLibrary() {
  final name = Platform.isMacOS || Platform.isIOS
      ? 'librust_lib_tor.dylib'
      : Platform.isWindows
          ? 'rust_lib_tor.dll'
          : 'librust_lib_tor.so';
  final candidates = <String>[
    // `dart test` (JIT).
    '.dart_tool/lib/$name',
    // `flutter test`: flutter_tools installs hooked libraries here.
    'build/native_assets/${Platform.operatingSystem}/$name',
  ];
  for (final path in candidates) {
    final file = File(path);
    if (!file.existsSync()) continue;
    try {
      return ExternalLibrary.open(file.absolute.path);
    } on Object {
      // Keep probing; the default loader is the last resort.
    }
  }
  // A built app: FRB's default loader finds the bundled code asset.
  return null;
}
