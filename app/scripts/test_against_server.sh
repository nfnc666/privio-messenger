#!/usr/bin/env bash
# Runs the app's own code against the real server: app/test/e2e.
#
#   app/scripts/test_against_server.sh
#
# Starts the server from this checkout on a free local port, with throwaway
# sealed-sender keys and media in a temporary folder, runs the tests, and
# stops it again. Needs Postgres and `npm ci`; the database is
#
#   E2E_DATABASE_URL   default postgres://postgres:postgres@localhost:5432/privio_e2e
#
# It is created if it is missing and never emptied: every run registers new
# names. The database's name has to contain "e2e", so that this cannot be
# pointed at one that matters by mistake.
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
url="${E2E_DATABASE_URL:-postgres://postgres:postgres@localhost:5432/privio_e2e}"
name="${url##*/}"; name="${name%%\?*}"
case "$name" in
  *e2e*) ;;
  *) echo "The database is called \"$name\"; its name has to contain \"e2e\"." >&2; exit 2 ;;
esac

if ! psql "$url" -qc 'select 1' >/dev/null 2>&1; then
  psql "${url%/*}/postgres" -qc "create database \"$name\""
fi

port="$(node -e 's=require("net").createServer().listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')"
media="$(mktemp -d)"
log="$media/server.log"
cd "$root/server"
NODE_ENV=development HOST=127.0.0.1 PORT="$port" DATABASE_URL="$url" MEDIA_DIR="$media" \
  LICENSE_REQUIRED=false RATE_LIMIT_FACTOR=1000 \
  "$root/node_modules/.bin/tsx" src/index.ts >"$log" 2>&1 &
server=$!
trap 'kill "$server" 2>/dev/null || true; wait "$server" 2>/dev/null || true; rm -rf "$media"' EXIT

for _ in $(seq 1 60); do
  curl -sf -m 2 "http://127.0.0.1:$port/health" >/dev/null && break
  if ! kill -0 "$server" 2>/dev/null; then cat "$log" >&2; exit 1; fi
  sleep 1
done
curl -sf -m 2 "http://127.0.0.1:$port/health" >/dev/null || { cat "$log" >&2; exit 1; }

cd "$root/app"
PRIVIO_E2E_URL="http://127.0.0.1:$port" flutter test test/e2e "$@"
