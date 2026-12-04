#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
umask 077
cache=$(pwd -P)/.gleam-tools
ship=$(pwd -P)/build/erlang-shipment
check=$(mktemp -d "$cache/check.XXXXXXXX")
server_pid=
ack_server_pid=
ack_proxy_pid=
ws_pid=
pgdata=$check/postgres
fail() { printf '%s\n' "$*" >&2; exit 1; }
# Background `otp ... &` is a subshell whose child is the BEAM; stop both.
stop() { pkill -P "$1" 2>/dev/null || :; kill "$1" 2>/dev/null || :; wait "$1" 2>/dev/null || :; }
cleanup() {
  for pid in "$server_pid" "$ack_server_pid" "$ack_proxy_pid" "$ws_pid"; do
    if [ -n "$pid" ]; then stop "$pid"; fi
  done
  if [ -d "$pgdata" ]; then pg_ctl -D "$pgdata" -m immediate -w stop >/dev/null 2>&1 || :; fi
  rm -rf "$check"
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

for command in initdb pg_ctl psql; do
  command -v "$command" >/dev/null 2>&1 || fail "PostgreSQL runtime checks require $command in PATH"
done

sh scripts/gleam.sh build
sh scripts/types.sh "$cache/gleam"

otp() {
  /usr/bin/env -i PATH="$cache/otp/bin:/usr/bin:/bin" HOME="$check" TMPDIR="$check" \
    ERL_FLAGS='+S 2:2' ERL_CRASH_DUMP="$check/erl_crash.dump" "$@"
}
otp erl -noshell -pa "$ship"/*/ebin -eval '
  non_existing = code:which('"'"'Elixir.Kernel'"'"'),
  non_existing = code:which('"'"'Elixir.MDEx'"'"'),
  non_existing = code:which('"'"'Elixir.Mix'"'"'),
  true = cure_abi:classify(1),
  false = cure_abi:classify(0),
  unavailable = cure_abi:classify(<<"1">>),
  halt().'

port=$(perl -MIO::Socket::INET -e '$s=IO::Socket::INET->new(LocalAddr=>"127.0.0.1",LocalPort=>0,Listen=>1) or die $!; print $s->sockport')
initdb -D "$pgdata" -A trust -U postgres --no-instructions >"$check/initdb.log" 2>&1 || { cat "$check/initdb.log" >&2; fail 'Could not initialize disposable PostgreSQL cluster'; }
pg_ctl -D "$pgdata" -l "$check/postgres.log" -o "-h 127.0.0.1 -p $port -c unix_socket_directories=" -w start ||
  { cat "$check/postgres.log" >&2; fail 'Could not start disposable PostgreSQL cluster'; }
admin() { psql -X -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$port" -U postgres "$@"; }
admin -d postgres -c 'CREATE ROLE app LOGIN' -c 'CREATE DATABASE sample_api' >/dev/null
admin -d sample_api -f db/schema.sql -f db/fixtures.sql \
  -c 'CREATE TABLE scoped_events (value bigint NOT NULL)' \
  -c 'GRANT SELECT, INSERT ON scoped_events TO app' >/dev/null

otp env PGHOST=127.0.0.1 PGPORT="$port" PGDATABASE=sample_api PGUSER=app PGPASSWORD= \
  sh "$ship/entrypoint.sh" run >"$check/server" 2>&1 &
server_pid=$!
base=
for _ in 1 2 3 4 5 6 7 8 9 10; do
  base=$(sed -n 's/^Listening on \(http:\/\/127\.0\.0\.1:[0-9][0-9]*\)$/\1/p' "$check/server")
  [ -z "$base" ] || break
  if ! kill -0 "$server_pid" 2>/dev/null; then break; fi
  sleep 1
done
if [ -z "$base" ]; then cat "$check/server" >&2; fail 'Application did not start with the disposable PostgreSQL cluster'; fi
ws_port=${base##*:}
http() { curl -qsS --noproxy '*' --max-time 7 "$@"; }

a=$(printf 'a%.0s' $(seq 1 64))
b=$(printf 'b%.0s' $(seq 1 64))
c=$(printf 'c%.0s' $(seq 1 64))
d=$(printf 'd%.0s' $(seq 1 64))
e=$(printf 'e%.0s' $(seq 1 64))
g=$(printf 'g%.0s' $(seq 1 64))

[ "$(http -o "$check/openapi.json" -w '%{http_code} %{content_type}' "$base/openapi.json")" = '200 application/json; charset=utf-8' ]
jq -e '.openapi == "3.1.1" and
  (.paths | keys == ["/positive/{value}", "/positives/{value}"]) and
  .paths["/positive/{value}"].get.security == [] and
  (.paths["/positive/{value}"].get.responses | keys == ["200", "400", "405", "422", "500"]) and
  (.paths["/positives/{value}"].post.responses | keys == ["201", "400", "401", "403", "405", "422", "500"]) and
  .paths["/positives/{value}"].post.security == [{bearer: []}] and
  .components.securitySchemes.bearer == {type: "http", scheme: "bearer"} and
  ([.paths[][] | .parameters[]] | all(.name == "value" and .in == "path" and .required and .schema.type == "integer")) and
  (.paths["/positives/{value}"].post.parameters[0].schema.maximum == 9223372036854775807) and
  (.paths["/positives/{value}"].post.responses["500"].content["application/json"].schema.oneOf
    | map(.properties.outcome.const) | sort == ["unavailable", "unknown"])
  ' "$check/openapi.json" >/dev/null || fail 'Generated OpenAPI does not match the HTTP contract'

check_response() {
  method=$1 path=$2 operation=$3 status=$4 outcome=$5 actual=$6
  [ "$actual" = "$status application/json; charset=utf-8" ] ||
    fail "$method $path: expected HTTP $status JSON, got $actual"
  jq -e --arg expected "$outcome" '. == {outcome: $expected}' "$check/body" >/dev/null ||
    fail "$method $path: expected outcome $outcome, got $(cat "$check/body")"
  jq -e --arg route "$operation" --arg status "$status" --arg outcome "$outcome" '
    .paths[$route][].responses[$status].content["application/json"].schema
    | (.oneOf // [.]) | any(.type == "object" and .required == ["outcome"] and .properties.outcome.const == $outcome)
    ' "$check/openapi.json" >/dev/null || fail "$method $path: outcome $outcome is not documented in OpenAPI"
  if [ "$status" = 401 ]; then grep -qi '^www-authenticate: Bearer' "$check/headers"; fi
}
check_reply() {
  method=$1 path=$2 operation=$3 status=$4 outcome=$5 auth=${6-}
  set -- -D "$check/headers" -o "$check/body" -w '%{http_code} %{content_type}' -X "$method"
  if [ -n "$auth" ]; then set -- "$@" -H "Authorization: $auth"; fi
  actual=$(http "$@" "$base$path")
  check_response "$method" "$path" "$operation" "$status" "$outcome" "$actual"
}
check_get() { check_reply GET "$1" '/positive/{value}' "$2" "$3"; }
check_post() { check_reply POST "$1" '/positives/{value}' "$2" "$3" "${4:+Bearer $4}"; }
check_get /positive/7 200 positive
check_get /positive/0 422 nonpositive
check_get /positive/-7 422 nonpositive
check_get /positive/no 400 invalid_integer
check_post /positives/7 201 saved "$a"
check_reply POST /positives/70 '/positives/{value}' 201 saved "bearer $a"
check_post /positives/9223372036854775807 201 saved "$a"
check_post /positives/9223372036854775808 400 invalid_integer "$a"
check_post /positives/18446744073709551617 400 invalid_integer "$a"
check_post /positives/no 401 unauthenticated
check_post /positives/no 400 invalid_integer "$a"
check_post /positives/0 422 nonpositive "$a"
check_post /positives/8 401 unauthenticated "$c"
check_post /positives/8 401 unauthenticated "$d"
check_post /positives/8 401 unauthenticated malformed
check_post /positives/8 401 unauthenticated "$(printf 'f%.0s' $(seq 1 64))"
check_post /positives/8 403 forbidden "$b"
check_reply POST /positive/7 '/positive/{value}' 405 method_not_allowed
grep -qi '^allow: GET' "$check/headers"
check_reply GET /positives/7 '/positives/{value}' 405 method_not_allowed
grep -qi '^allow: POST' "$check/headers"
[ "$(http -o /dev/null -w '%{http_code}' -X POST "$base/unknown/7")" = 404 ]
[ "$(http -D "$check/headers" -o /dev/null -w '%{http_code}' -X POST "$base/positives/8")" = 401 ]
grep -qi '^www-authenticate: Bearer' "$check/headers"

test "$(admin -d sample_api -Atc "SELECT string_agg(value::text, ',' ORDER BY value) FROM positives")" = '7,70,9223372036854775807'
otp escript scripts/ws_client.escript positive "$ws_port" "$a"
otp escript scripts/ws_client.escript denied "$ws_port" "$b"
otp escript scripts/ws_client.escript denied "$ws_port" "$c"
otp escript scripts/ws_client.escript unauthenticated "$ws_port"
otp escript scripts/ws_client.escript timeout "$ws_port"

# Fixture sessions cannot be reactivated, deleted, or duplicated.
if admin -d sample_api \
  -c "INSERT INTO app_sessions SELECT token_digest, role, expires_at, NULL FROM app_sessions WHERE token_digest = decode('ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb', 'hex')" >"$check/duplicate.log" 2>&1; then
  fail 'Duplicate session activation unexpectedly succeeded'
fi
admin -d sample_api \
  -c "UPDATE app_sessions SET revoked_at = clock_timestamp() WHERE token_digest = decode('ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb', 'hex')" >/dev/null
check_post /positives/9 401 unauthenticated "$a"
if admin -d sample_api \
  -c "UPDATE app_sessions SET revoked_at = NULL WHERE token_digest = decode('ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb', 'hex')" >"$check/reactivate.log" 2>&1; then
  fail 'Session un-revocation unexpectedly succeeded'
fi
if admin -d sample_api \
  -c "DELETE FROM app_sessions WHERE token_digest = decode('ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb', 'hex')" >"$check/delete-session.log" 2>&1; then
  fail 'Session deletion unexpectedly succeeded'
fi

# Revoke an authenticated socket while open; its auth response can take 2s.
otp escript scripts/ws_client.escript revoke "$ws_port" "$e" >"$check/ws-revoke.log" 2>&1 &
ws_pid=$!
for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
  grep -q '^READY$' "$check/ws-revoke.log" && break
  kill -0 "$ws_pid" 2>/dev/null || { cat "$check/ws-revoke.log" >&2; fail 'WebSocket did not authenticate before revocation'; }
  sleep 0.1
done
grep -q '^READY$' "$check/ws-revoke.log" || fail 'WebSocket authentication marker was not observed'
admin -d sample_api \
  -c "UPDATE app_sessions SET revoked_at = clock_timestamp() WHERE token_digest = decode('add5b41fc5a881fc87ef4640581ed5ff7fe5eab39640b3a3e6e8b90f0aa71730', 'hex')" >/dev/null
wait "$ws_pid"
ws_pid=
grep -q '^CLOSED$' "$check/ws-revoke.log"
check_post /positives/8 401 unauthenticated "$e"

otp erlc -Werror -o "$check" scripts/db_cases.erl scripts/ack_proxy.erl
otp env PGDATABASE=sample_api PGUSER=app PGPASSWORD= erl -noshell -pa "$check" -pa "$ship"/*/ebin \
  -eval "ok = db_cases:run($port), halt()."
# Skip the writer-auth transaction's COMMIT, then withhold the write's ACK.
ack_before=$(admin -d sample_api -Atc 'SELECT count(*) FROM positives')
test "$(admin -d sample_api -Atc 'SELECT count(*) FROM positives WHERE value = 11')" = 0 ||
  fail 'HTTP COMMIT ACK test value unexpectedly exists'
otp erl -noshell -pa "$check" -eval \
  "Proxy = ack_proxy:start($port, self(), {<<\"COMMIT\",0>>,1}), io:format(\"ACK_PROXY_PORT=~B~n\", [Proxy]), receive stop -> halt() end." \
  >"$check/ack-proxy.log" 2>&1 &
ack_proxy_pid=$!
ack_proxy_port=
for _ in $(seq 1 30); do
  ack_proxy_port=$(sed -n 's/^ACK_PROXY_PORT=\([0-9][0-9]*\)$/\1/p' "$check/ack-proxy.log")
  [ -z "$ack_proxy_port" ] || break
  kill -0 "$ack_proxy_pid" 2>/dev/null || { cat "$check/ack-proxy.log" >&2; fail 'COMMIT ACK proxy did not start'; }
  sleep 0.1
done
[ -n "$ack_proxy_port" ] || { cat "$check/ack-proxy.log" >&2; fail 'COMMIT ACK proxy did not report its port'; }
otp env PGHOST=127.0.0.1 PGPORT="$ack_proxy_port" PGDATABASE=sample_api PGUSER=app PGPASSWORD= \
  sh "$ship/entrypoint.sh" run >"$check/ack-server" 2>&1 &
ack_server_pid=$!
ack_base=
for _ in 1 2 3 4 5 6 7 8 9 10; do
  ack_base=$(sed -n 's/^Listening on \(http:\/\/127\.0\.0\.1:[0-9][0-9]*\)$/\1/p' "$check/ack-server")
  [ -z "$ack_base" ] || break
  kill -0 "$ack_server_pid" 2>/dev/null || { cat "$check/ack-server" >&2; fail 'ACK-loss application did not start'; }
  sleep 1
done
[ -n "$ack_base" ] || { cat "$check/ack-server" >&2; fail 'ACK-loss application did not report its address'; }
main_base=$base
base=$ack_base
check_post /positives/11 500 unknown "$g"
base=$main_base
ack_after=$(admin -d sample_api -Atc 'SELECT count(*) FROM positives')
[ "$ack_after" -eq "$((ack_before + 1))" ] || fail 'Lost COMMIT ACK did not commit exactly one new row'
test "$(admin -d sample_api -Atc 'SELECT count(*) FROM positives WHERE value = 11')" = 1 ||
  fail 'HTTP COMMIT ACK loss did not persist exactly one row'
sleep 5
test "$(admin -d sample_api -Atc 'SELECT count(*) FROM positives')" = "$ack_after" ||
  fail 'HTTP write was resent after the lost COMMIT ACK'
test "$(admin -d sample_api -Atc 'SELECT count(*) FROM positives WHERE value = 11')" = 1 ||
  fail 'HTTP write was resent after the lease deadline'
stop "$ack_server_pid"
ack_server_pid=
stop "$ack_proxy_pid"
ack_proxy_pid=

# A stopped database makes writes unavailable without taking down HTTP.
pg_ctl -D "$pgdata" -m immediate -w stop >/dev/null
check_post /positives/12 500 unavailable "$g"
kill -0 "$server_pid" 2>/dev/null || fail 'Application exited while PostgreSQL was stopped'
check_get /positive/7 200 positive
pg_ctl -D "$pgdata" -l "$check/postgres.log" \
  -o "-h 127.0.0.1 -p $port -c unix_socket_directories=" -w start ||
  { cat "$check/postgres.log" >&2; fail 'Could not restart disposable PostgreSQL cluster'; }
recovered=
for _ in 1 2 3 4 5 6 7 8 9 10; do
  actual=$(http -D "$check/headers" -o "$check/body" -w '%{http_code} %{content_type}' \
    -X POST -H "Authorization: Bearer $g" "$base/positives/12")
  if [ "$actual" = '201 application/json; charset=utf-8' ]; then
    check_response POST /positives/12 '/positives/{value}' 201 saved "$actual"
    recovered=yes
    break
  fi
  check_response POST /positives/12 '/positives/{value}' 500 unavailable "$actual"
  sleep 0.2
done
[ "$recovered" = yes ] || fail 'Application did not recover after PostgreSQL restarted'
test "$(admin -d sample_api -Atc 'SELECT count(*) FROM positives WHERE value = 12')" = 1 ||
  fail 'Recovered HTTP write was not persisted exactly once'
printf 'PostgreSQL HTTP, session, WebSocket, DB lease, and HTTP failure-recovery checks passed\n'
