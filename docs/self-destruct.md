# Self-destruction: five wrong codes and the account is gone

Off for every account until its owner turns it on. With it on, five wrong
codes in a row at **this device's lock screen** destroy the account: this
device first, then the server.

Settings → Privacy & security → Screen lock → *Delete the account after 5 wrong
codes*.

## Why the lock screen and not the sign-in password

Counting wrong *account passwords* would let anybody who knows a username
delete that account from anywhere, by typing five wrong passwords at the
sign-in screen. That is not a protection, it is a button for other people.

The lock screen is different: to type a code there, somebody has to be holding
the phone. Wrong passwords at sign-in are slowed instead — ten in fifteen
minutes per account, see `server/src/services/login_throttle.ts`.

## What happens at the fifth wrong code

Exactly what the duress code does, by the same code path
(`AppState._duressWipe`):

1. **This device, unconditionally and first.** History, keys, sessions, the
   security log, the stored code itself. With no network this still happens.
2. **The server, best effort.** Everything it holds about the account:
   devices and queued messages, contacts, groups and channels, the backup,
   uploaded media and sticker packs, the link to a phone number, the block
   list, the display name, status and settings. And the password: nobody signs
   in to it afterwards, with the right one either.
3. **Quietly.** The screen shows one more wrong code. The next entry leads to
   the welcome screen, where a fresh install starts.

What stays, as with a duress wipe: the username, so that nobody can register
it afterwards and be mistaken for its owner. Not the owner either.

Until December 2026 the account was only emptied. The right password went on
working, the display name and the phone number link stayed, and for an account
with a sticker pack of its own the server failed and removed nothing.

## How the count works

* A right code sets it back to zero.
* It is written to the keystore **before** the code is checked. Counted
  afterwards, closing the app between the check and the write would be a way to
  guess for ever. Restarting the app does not reset it.
* A code that is not yet the right length is not an attempt.
* From the first wrong code on, the lock screen says how many are left. That
  tells a guesser to stop, and tells the owner before a fifth typo.

## The credential

Nobody types anything right at the moment this fires, so the device needs
something of its own to show the server. When the protection is turned on:

* the device makes 32 random bytes and keeps them in the keystore — beside
  the keys, not behind the lock code, since the moment they are needed is the
  moment the code has just been got wrong;
* the server stores their **Argon2id digest** (`accounts.self_destruct_hash`,
  migration 046) and nothing else;
* `POST /v1/accounts/me/wipe` honours either the duress code or this secret.

Turning it on or off takes the **account password**, which the server checks.
A phone left unlocked on a table must not be something a passer-by can arm.

A session token alone destroys nothing: an account that never armed this has
no digest for a guess to match.

## What it cannot share a phone with

**The calculator disguise.** There the lock screen is a calculator, and every
sum whose answer is as long as the code is, to the app, a wrong code. Five sums
would delete the account. So the switch is unavailable while the disguise is
on, and putting the disguise on turns this off.

Turning the screen lock off turns this off too.

## What is verified

| | |
| --- | --- |
| Implemented | Server route and migration, app setting, counter, lock-screen warning, five languages |
| Tested automatically | `app/test/e2e` runs it against the real server. `server/test/erasure.test.ts` reads every table that names an account out of the schema and finds none left. `app/test/self_destruct_test.dart` (10), `server/test/self_destruct.test.ts` (7). Each rule was broken once and its test went red: fourteen of fourteen |
| Confirmed on a real device | **Not yet.** In particular: that the count survives the app being killed on iOS, and that the keystore entry is still readable while the phone is locked |

## Before turning it on

There is no undo and nothing asks "are you sure" at the fifth code — a
confirmation would be something an attacker could decline. A child with the
phone, or five typos in a row, has the same effect as an attacker.

The backup kept on the server is destroyed with the account, so it is no way
back. What is gone is gone; that is what the switch is for.
