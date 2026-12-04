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
hold_pid=
pgdata=$check/postgres
fail() { printf '%s\n' "$*" >&2; exit 1; }
# Background `otp ... &` is a subshell whose child is the BEAM; stop both.
stop() { pkill -P "$1" 2>/dev/null || :; kill "$1" 2>/dev/null || :; wait "$1" 2>/dev/null || :; }
cleanup() {
  for pid in "$server_pid" "$ack_server_pid" "$ack_proxy_pid" "$ws_pid" "$hold_pid"; do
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

for command in node npm npx; do
  command -v "$command" >/dev/null 2>&1 || fail 'OpenAPI validation requires Node.js and npm in PATH (public CI uses Node.js 22)'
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
a_digest=ffe054fe7ae0cb6dc65c3af9b61d5209f439851db43d0ba5997337df154668eb
key_n=0

[ "$(http -o "$check/openapi.json" -w '%{http_code} %{content_type}' "$base/openapi.json")" = '200 application/json; charset=utf-8' ]
jq -e '.openapi == "3.1.1" and
  (.paths | keys == ["/positive/{value}", "/positives/{value}"]) and
  .paths["/positive/{value}"].get.security == [] and
  (.paths["/positive/{value}"].get.responses | keys == ["200", "400", "405", "422", "500"]) and
  (.paths["/positives/{value}"].post.responses | keys == ["201", "400", "401", "403", "405", "409", "422", "500"]) and
  .paths["/positives/{value}"].post.security == [{bearer: []}] and
  .components.securitySchemes.bearer == {type: "http", scheme: "bearer"} and
  ([.paths[][] | .parameters[0]] | all(.name == "value" and .in == "path" and .required and .schema.type == "integer")) and
  (.paths["/positive/{value}"].get.parameters | length == 1) and
  (.paths["/positives/{value}"].post.parameters[0].schema.maximum == 9223372036854775807) and
  (.paths["/positives/{value}"].post.parameters[1] == {name: "Idempotency-Key", in: "header", required: true,
    schema: {type: "string", pattern: "^[A-Za-z0-9_-]{1,64}$"}}) and
  (.paths["/positives/{value}"].post.responses["201"].headers["Idempotent-Replayed"].schema.const == "true") and
  (.paths["/positives/{value}"].post.responses["400"].content["application/json"].schema.oneOf
    | map(.properties.outcome.const) | sort == ["invalid_idempotency_key", "invalid_integer", "missing_idempotency_key"]) and
  (.paths["/positives/{value}"].post.responses["422"].content["application/json"].schema.oneOf
    | map(.properties.outcome.const) | sort == ["idempotency_key_reused", "nonpositive"]) and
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

npx --yes @redocly/cli@1.27.2 lint --extends=spec "$check/openapi.json" \
  >"$check/openapi-validator.log" 2>&1 || {
  cat "$check/openapi-validator.log" >&2
  fail 'Served OpenAPI document failed Redocly specification validation'
}

check_reply() {
  method=$1 path=$2 operation=$3 status=$4 outcome=$5 auth=${6-} key=${7-}
  set -- -D "$check/headers" -o "$check/body" -w '%{http_code} %{content_type}' -X "$method"
  if [ -n "$auth" ]; then set -- "$@" -H "Authorization: $auth"; fi
  # POSTs get a fresh Idempotency-Key unless one is given; "-" sends none.
  if [ "$method" = POST ] && [ "$key" != - ]; then
    if [ -z "$key" ]; then key_n=$((key_n + 1)); key=check-$key_n; fi
    set -- "$@" -H "Idempotency-Key: $key"
  fi
  actual=$(http "$@" "$base$path")
  check_response "$method" "$path" "$operation" "$status" "$outcome" "$actual"
}
check_get() { check_reply GET "$1" '/positive/{value}' "$2" "$3"; }
check_post() { check_reply POST "$1" '/positives/{value}' "$2" "$3" "${4:+Bearer $4}" "${5-}"; }
expect_replayed() {
  if grep -qi '^idempotent-replayed: true' "$check/headers"; then replayed=true; else replayed=none; fi
  [ "$replayed" = "$1" ] || fail "Expected Idempotent-Replayed $1, got $replayed"
}
rows() { admin -d sample_api -Atc "SELECT count(*) FROM positives WHERE value = $1"; }
expired_keys() { admin -d sample_api -Atc 'SELECT count(*) FROM idempotency_keys WHERE expires_at <= clock_timestamp()'; }
# Another session holds an uncommitted key row of writer a for $4 seconds, then runs $3.
hold() {
  admin -d sample_api -c "SET application_name = 'idem-holder'" -c 'BEGIN' \
    -c "INSERT INTO idempotency_keys VALUES (decode('$a_digest', 'hex'), '$1', $2, clock_timestamp() + interval '1 day')" \
    -c "INSERT INTO positives (value) VALUES ($2)" -c "SELECT pg_sleep($4)" -c "$3" >"$check/hold.log" 2>&1 &
  hold_pid=$!
  for _ in $(seq 1 100); do
    [ "$(admin -d sample_api -Atc "SELECT count(*) FROM pg_stat_activity WHERE application_name = 'idem-holder' AND wait_event = 'PgSleep'")" = 1 ] && return
    kill -0 "$hold_pid" 2>/dev/null || { cat "$check/hold.log" >&2; fail 'Key holder ended early'; }
    sleep 0.05
  done
  fail 'Key holder did not start'
}
released() { wait "$hold_pid" || { cat "$check/hold.log" >&2; fail 'Key holder failed'; }; hold_pid=; }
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

# Idempotency-Key: checked after auth and value, scoped to the session, kept 24 h + lease.
check_post /positives/no 401 unauthenticated "" -
check_post /positives/0 422 nonpositive "$a" -
check_post /positives/21 400 missing_idempotency_key "$a" -
check_post /positives/21 400 invalid_idempotency_key "$a" 'bad key'
check_post /positives/21 400 invalid_idempotency_key "$a" "$(printf 'k%.0s' $(seq 1 65))"
check_post /positives/21 201 saved "$a" same-21
expect_replayed none
check_post /positives/21 201 saved "$a" same-21
expect_replayed true
check_post /positives/22 422 idempotency_key_reused "$a" same-21
check_post /positives/21 201 saved "$g" same-21
expect_replayed none
[ "$(rows 21)/$(rows 22)" = 2/0 ] || fail 'Idempotent replay or key reuse changed the stored rows'
test "$(admin -d sample_api -Atc "SELECT bool_and(expires_at >= clock_timestamp() + interval '24 hours') FROM idempotency_keys WHERE key = 'same-21'")" = t ||
  fail 'Idempotency keys must stay live for at least 24 hours after COMMIT'

# Same key in flight elsewhere: wait up to 1 s, then replay, reject, proceed, or 409.
hold conc-31 31 ROLLBACK 3
check_post /positives/31 409 idempotency_key_in_progress "$a" conc-31
released
hold conc-32 32 COMMIT 0.7
check_post /positives/32 201 saved "$a" conc-32
expect_replayed true
released
hold conc-33 33 COMMIT 0.7
check_post /positives/34 422 idempotency_key_reused "$a" conc-33
released
hold conc-35 35 ROLLBACK 0.7
check_post /positives/35 201 saved "$a" conc-35
expect_replayed none
released
[ "$(rows 31)/$(rows 32)/$(rows 33)/$(rows 34)/$(rows 35)" = 0/1/1/0/1 ] ||
  fail 'Concurrent requests with the same key changed the stored rows'

# An expired key is saved again; every write purges a bounded batch of expired keys.
admin -d sample_api \
  -c "INSERT INTO idempotency_keys SELECT decode('$a_digest', 'hex'), 'old-' || i, 40, clock_timestamp() - interval '1 day' FROM generate_series(1, 12) AS i" \
  -c "INSERT INTO idempotency_keys VALUES (decode('$a_digest', 'hex'), 'expired-41', 41, clock_timestamp() - interval '1 second')" >/dev/null
check_post /positives/42 201 saved "$a" expired-41
expect_replayed none
[ "$(rows 42)/$(expired_keys)" = 1/2 ] || fail 'Expired key was not saved again with a 10-key purge batch'
check_post /positives/43 201 saved "$a"
[ "$(expired_keys)" = 0 ] || fail 'Later writes did not purge the remaining expired keys'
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

# Replay deterministic Quint traces against this shipment; the script also runs
# the direct DB lease cases that cannot be observed through HTTP.
OTP_BIN="$cache/otp/bin" sh scripts/replay-model.sh "$base" "$ws_port" "$port" "$check"
# replay-model.sh compiled ack_proxy into $check.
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
check_post /positives/11 500 unknown "$g" ack-11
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
# The client retries with the same key: the durable write is replayed, not repeated.
check_post /positives/11 201 saved "$g" ack-11
expect_replayed true
test "$(admin -d sample_api -Atc 'SELECT count(*) FROM positives WHERE value = 11')" = 1 ||
  fail 'Retry after an unknown COMMIT wrote a second row'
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
    -X POST -H "Authorization: Bearer $g" -H 'Idempotency-Key: recover-12' "$base/positives/12")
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
printf 'PostgreSQL HTTP, session, WebSocket, model conformance, DB lease, and HTTP failure-recovery checks passed\n'
