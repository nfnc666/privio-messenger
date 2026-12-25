# Tor (Arti) Dart binding, vendored into Privio

**What:** the `tor` Flutter package 0.2.2 by Foundation Devices, a
flutter_rust_bridge binding over the Tor Project's **Arti** (Tor in Rust,
`arti-client` 0.44, `arti` 2.5). Privio uses it for one thing: a Tor client
inside the app that offers a SOCKS5 port on 127.0.0.1, which the existing
proxy path then uses. See `docs/tor.md`.

**Licence:** the binding is MIT (`LICENSE`, `LICENSES/MIT.txt`); Arti is
MIT/Apache-2.0. Both may be combined with Privio's AGPL-3.0. Nothing here
changes Privio's licence.

## Where it came from

| | |
| --- | --- |
| Package | `tor` 0.2.2 from pub.dev, <https://github.com/Foundation-Devices/tor> |
| Archive SHA-256 | `f97c9f4587515287a19473cdf1fd691df3721bbf54624383d48bf5b36ac3eba0`, matching pub.dev's published `archive_sha256` |
| Arti | `arti-client` 0.44.0 and its dependencies from crates.io, pinned in `rust/Cargo.lock` |
| flutter_rust_bridge | 2.13.0 exactly, the same as the libsignal binding (one runtime per app) |

## What was taken, and what was left out

Taken: `lib/`, `rust/src`, `rust/Cargo.toml`, `rust/Cargo.lock`, the licences,
README, changelog and security note.

Left out: `cargokit` and the `android`, `ios`, `linux`, `macos` and
`windows` plugin projects (cargokit builds through them and **can download
pre-built binaries**), the example app, the tests, `scripts`, the Nix files,
and a `rust/target` folder of build leftovers (no binaries in it).

## What was changed

1. **`hook/build.dart` is Privio's own**, the same as the libsignal one: it
   only ever registers a library compiled from `rust/` by
   `app/scripts/build_tor.sh`, and fails the build otherwise. It has no
   network code at all.
2. **flutter_rust_bridge 2.11.1 → 2.13.0** in `rust/Cargo.toml`,
   `rust/Cargo.lock` and `pubspec.yaml`, and the generated glue
   (`lib/src/rust/**`, `rust/src/frb_generated.rs`) regenerated with
   `flutter_rust_bridge_codegen` 2.13.0. Two versions cannot share one app.
3. **`lib/src/rust_lib_init.dart`** loads the hooked library instead of
   upstream's `tor.framework`.
4. `pubspec.yaml`: `publish_to: none`, the plugin section removed, `hooks`
   and `code_assets` added.
5. `rust/rust-toolchain.toml`: Rust 1.94.1, the toolchain libsignal is built
   with (upstream pinned 1.91.0).

Nothing in `rust/src/api/` or `lib/tor.dart` was changed.

## Its TLS

The connections between Tor relays are TLS. On iOS that is Apple's own
(Security.framework); on Android and Linux it is OpenSSL, compiled from the
source crate `openssl-src` pinned in `Cargo.lock`, statically, and never taken
from the system or downloaded as a binary. So the Android app carries an
OpenSSL, and an OpenSSL advisory is a reason to update this binding.

## What was reviewed

* `rust/src/api/tor.rs` (780 lines): starts an Arti client with the given
  state and cache directories, runs Arti's own SOCKS proxy on 127.0.0.1 on a
  port the system picks, and stops both. No file access outside those two
  directories, no other network listener.
* The SOCKS listener binds the loopback address only; nothing on the local
  network can use it.

## Updating it

Download the new version's archive into an empty directory, check its
SHA-256 against pub.dev, diff `lib/`, `rust/` and `pubspec.yaml` against this
copy, re-apply the changes above, regenerate the glue with the codegen
version libsignal uses, and run `app/scripts/build_tor.sh host` and the app's
tests.
