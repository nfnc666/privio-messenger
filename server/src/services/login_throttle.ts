/**
 * How many wrong passwords one *account name* may be tried with, whoever is
 * trying and from wherever.
 *
 * The limit on the login route counts by address. That stops one machine and
 * nothing else: a guesser with many addresses — or one who can simply say they
 * have many, to a server that believes a forwarding header it should not —
 * gets a fresh allowance with each. Measured in `pentest_round7`: twenty-five
 * wrong passwords for one account, each claiming a different address, and not
 * one was slowed.
 *
 * This counts by the name being guessed at instead, which is the one thing a
 * guesser cannot vary. Ten failures in fifteen minutes, then nothing more is
 * tried against that name until the window is over.
 *
 * What it costs: somebody who knows a username can keep its owner from
 * signing in on a *new* device for as long as they keep failing on purpose.
 * Devices already signed in are untouched — a session is not a login. That is
 * the trade every per-account limit makes, and it is the cheaper side of it.
 *
 * Kept in memory and nowhere else. A table of who failed to sign in when is
 * exactly the kind of record this server does not keep; a process restart
 * forgetting it costs a guesser nothing they could not have had by waiting.
 * With several API processes each keeps its own count, so the real ceiling is
 * ten per process — still a ceiling.
 *
 * Counted for names that do not exist as well, with the same answer, so the
 * limit says nothing about whether an account is there.
 */
const WINDOW_MS = 15 * 60 * 1000;
// Not multiplied by the test factor the address limits use. Those are loosened
// because a test suite is one address making thousands of requests; nothing
// legitimate fails to sign in to one account ten times in a quarter of an
// hour, in a test or anywhere else, so this one runs at its real value.
const MAX_FAILURES = 10;

/** Enough for a server's worth of mistyped passwords; a flood cannot grow it. */
const MAX_TRACKED = 50_000;

const failures = new Map<string, { count: number; resetAt: number }>();

function current(username: string, now: number) {
  const entry = failures.get(username);
  if (!entry) return null;
  if (entry.resetAt <= now) {
    failures.delete(username);
    return null;
  }
  return entry;
}

/** Whether this name has been failed against too often to try again yet. */
export function isLocked(username: string, now = Date.now()): boolean {
  return (current(username, now)?.count ?? 0) >= MAX_FAILURES;
}

/** One more wrong password for this name. */
export function recordFailure(username: string, now = Date.now()): void {
  const entry = current(username, now);
  if (entry) {
    entry.count += 1;
    return;
  }
  if (failures.size >= MAX_TRACKED) {
    // Drop what has run out, and failing that the oldest: a map insertion
    // order is the order they were first seen.
    for (const [name, old] of failures) {
      if (old.resetAt <= now) failures.delete(name);
    }
    while (failures.size >= MAX_TRACKED) {
      const oldest = failures.keys().next().value;
      if (oldest === undefined) break;
      failures.delete(oldest);
    }
  }
  failures.set(username, { count: 1, resetAt: now + WINDOW_MS });
}

/** The right password was given: whatever was counted is no longer of interest. */
export function recordSuccess(username: string): void {
  failures.delete(username);
}

/** For tests, which share one process. */
export function resetLoginThrottle(): void {
  failures.clear();
}

export const LOGIN_FAILURE_LIMIT = MAX_FAILURES;
