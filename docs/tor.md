# Tor, built into the app

Settings → Privacy & security → network (the SOCKS5 proxy screen, also reached
from the welcome screen) → **Connect through Tor (built in)**.

Off by default. On, Privio starts its own Tor client and sends everything it
sends to the server through it: sign-in, messages, the realtime connection,
uploads, downloads and backups. No other app is needed.

## What it hides, and what it does not

| | Direct | Through Tor |
| --- | --- | --- |
| The server sees your IP address | yes | **no**, it sees a Tor exit's |
| Your network provider sees that you use Privio | yes (the server's name, in DNS and TLS) | **no**, it sees that you use Tor |
| The server's name is looked up | by your provider's DNS | inside Tor, never on the device |
| Content | end-to-end encrypted, and TLS | the same, inside Tor |

It does not hide what the server knows anyway: which account is signed in,
and who is in which group. Calls are not available while it is on, because
Tor carries no UDP; this is the rule the proxy setting already has. Push
notifications go through Apple's and Google's services as before.

## How it works

* **Arti**, the Tor Project's Tor written in Rust, through Foundation
  Devices' Flutter binding, vendored in `app/third_party/tor_dart` and
  **built from source** by `app/scripts/build_tor.sh` in every build, never
  downloaded (`PRIVIO_VENDORING.md` there).
* Arti offers a SOCKS5 port on **127.0.0.1 only**, picked by the system at
  every start. The existing SOCKS5 path (`docs/custom-proxy.md`) uses it, and
  sends the server's name through SOCKS rather than looking it up.
* Only the choice is stored, never a port.
* **Closed while it is not ready.** From the moment Tor is chosen until it has
  a circuit, every connection is refused, and the same after Tor fails.
  Nothing is ever sent directly instead. The screen says which state it is
  in and offers to try again.
* Tor's consensus and guard state are kept in the app's support directory, so
  a second start is faster. Nothing in them is about the account.

## Costs

* The first start can take up to a minute; later ones a few seconds.
* Everything is slower, and large media most of all.
* The app is larger by the Tor library (the host build is 27 MB before
  stripping; the iOS size is to be measured).
* Some servers in front of Privio may slow down or challenge Tor traffic.
  A Cloudflare tunnel in particular can, depending on its security settings.

## What is verified

| | |
| --- | --- |
| Implemented | Vendored binding, build script and hook, CI builds it with libsignal, routing with closed failure, setting, privacy overview, five languages |
| Tested automatically | `app/test/tor_routing_test.dart` (9): nothing goes out while Tor starts or after it failed, only 127.0.0.1, only the choice stored, a late start does not take over. `app/test/tor_library_test.dart` (5): the real library, built here from source, loads beside libsignal and answers; the supply-chain rules. Each rule was broken once and its test went red: thirteen of thirteen |
| Compiled | The Rust library for Linux (host) in this environment |
| Not tested | A real connection to the Tor network: this environment cannot reach Tor relays. The iOS build of Arti. Anything on a real device |
