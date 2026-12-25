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
* **Started again by itself.** After a failure the app tries again after two
  seconds, then less and less often, up to five minutes apart. Coming back to
  the front it asks whether the local port still answers, because a phone
  that suspends an app can take its ports away without saying so.
* **Catching up.** The app is running before Tor is ready, and what it fetches
  once per start is refused until then. So each time Tor has a circuit it
  fetches that again: the list of blocked accounts, the sealed sender
  certificate (without which every message would name its sender for the rest
  of that run), prekeys, contacts, and the realtime connection.
* Tor's consensus and guard state are kept in the app's support directory, so
  a second start is faster. Nothing in them is about the account. Privio
  creates the folder: the binding does not, and fails within milliseconds
  when it is missing.

## Costs

* The first start can take up to a minute; later ones a few seconds.
* Everything is slower, and large media most of all.
* The app is larger by the Tor library: 11.9 MB on iOS, before the App Store
  compresses it (libsignal, for comparison, is 2.1 MB). On Android it is in
  the package once for each processor.
* Some servers in front of Privio may slow down or challenge Tor traffic.
  A Cloudflare tunnel in particular can, depending on its security settings.

## What is verified

| | |
| --- | --- |
| Implemented | Vendored binding, build script and hook, CI builds it with libsignal, routing with closed failure, automatic restart, catching up, setting, privacy overview, five languages |
| Tested automatically | `app/test/tor_routing_test.dart` (15): nothing goes out while Tor starts or after it failed, only 127.0.0.1, only the choice stored, restarts, the folder. `app/test/tor_app_test.dart` (5): catching up, turning it on and off on its screen, coming back to the app. `app/test/tor_library_test.dart` (5): the real library loads beside libsignal and answers; the supply-chain rules. Each rule was broken once and its test went red: thirty of thirty |
| Tried with the real library | Started without any network: it creates its state, begins to connect, and stops cleanly when told to. An earlier version of this app pointed it at a folder that did not exist, and it failed at once on every start; the tests above had used a stand-in and did not see it |
| Compiled | Linux, iOS, and all three Android editions. CI opens each finished package and checks that both native libraries are inside, under the names the app opens them by |
| Not tested | A real connection to the Tor network, and anything on a real device. The development environment does not reach Tor |
