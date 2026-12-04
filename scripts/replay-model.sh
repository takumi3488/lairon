#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

[ "$#" -eq 4 ] || { echo 'Usage: replay-model.sh <base-url> <ws-port> <postgres-port> <check-dir>' >&2; exit 2; }
base=$1
ws_port=$2
pg_port=$3
check=$4
trace_dir=.gleam-tools/quint-replay
otp_bin=${OTP_BIN:-"$(pwd -P)/.gleam-tools/otp/bin"}
ship=$(pwd -P)/build/erlang-shipment
ws_pid=
fail() { printf '%s\n' "$*" >&2; exit 1; }
cleanup() { if [ -n "$ws_pid" ]; then kill "$ws_pid" 2>/dev/null || true; wait "$ws_pid" 2>/dev/null || true; fi; }
trap cleanup EXIT
trap 'exit 1' HUP INT TERM
otp() {
  /usr/bin/env -i PATH="$otp_bin:/usr/bin:/bin" HOME="$check" TMPDIR="$check" \
    ERL_FLAGS='+S 2:2' ERL_CRASH_DUMP="$check/erl_crash.dump" "$@"
}

trace_for() {
  name=$1
  set -- "$trace_dir/${name}_"*.json
  [ "$#" -eq 1 ] && [ -f "$1" ] || fail "Expected one Quint trace for $name in $trace_dir"
  printf '%s\n' "$1"
}
expect_trace_length() {
  name=$1
  expected=$2
  trace=$(trace_for "$name")
  actual=$(jq -er '.states | length' "$trace")
  [ "$actual" -eq "$expected" ] || fail "$name has $actual states; expected $expected. Update the replay mapping explicitly."
}
expect_state() {
  trace=$(trace_for "$1")
  index=$2
  field=$3
  expected=$4
  case "$field" in
    decision) filter='.states[$i].s.decision.tag' ;;
    session) filter='.states[$i].s.session.tag' ;;
    role) filter='.states[$i].s.session.value.tag' ;;
    socket) filter='.states[$i].s.socket.tag' ;;
    nextSeq) filter='.states[$i].s.nextSeq["#bigint"]' ;;
    writeReady) filter='.states[$i].s.writeReady | tostring' ;;
    tx) filter='.states[$i].s.tx.tag' ;;
    lease) filter='.states[$i].s.lease.tag' ;;
    terminalSends) filter='.states[$i].s.terminalSends["#bigint"]' ;;
    *) fail "Unknown Quint state field: $field" ;;
  esac
  actual=$(jq -er --argjson i "$index" "$filter" "$trace")
  [ "$actual" = "$expected" ] || fail "$1 state $index $field=$actual; expected $expected"
}
report() { printf 'REPLAY %s state %s: %s\n' "$1" "$2" "$3"; }
unmapped() { printf 'UNMAPPED %s state %s: %s\n' "$1" "$2" "$3"; }
repeat() { i=0; while [ "$i" -lt 64 ]; do printf '%s' "$1"; i=$((i + 1)); done; }
admin() { psql -X -v ON_ERROR_STOP=1 -h 127.0.0.1 -p "$pg_port" -U postgres -d sample_api "$@"; }

set -- "$trace_dir"/*.json
[ -f "$1" ] && [ "$#" -eq 17 ] ||
  fail "Expected 17 named-test traces in $trace_dir, found $#; run sh scripts/check-model.sh first"
for item in \
  'routeDecisionTest 5' 'readerDeniedTest 5' 'wireAdmissionTest 8' \
  'domainRejectionTest 3' 'savedWriteTest 4' 'unknownWriteTest 4' \
  'unavailableWriteTest 4' 'expiredSocketTest 8' 'revokedSocketTest 5' \
  'deniedSocketTest 3' 'disconnectTest 3' 'commitTest 4' \
  'errorOrCooperativeCancelTest 3' 'rollbackFailureTest 3' \
  'hardCancelOrOwnerDeathTest 3' 'ownerDeathAfterSendTest 4' 'unknownCommitTest 4'; do
  set -- $item
  expect_trace_length "$1" "$2"
done

verify_http() {
  trace=$(trace_for "$1")
  index=$2
  method=$3
  path=$4
  token=$5
  decision=$(jq -er --argjson i "$index" '.states[$i].s.decision.tag' "$trace")
  case "$decision" in
    Allowed) if [ "$method" = GET ]; then code=200; outcome=positive; else code=201; outcome=saved; fi ;;
    Saved) code=201; outcome=saved ;;
    Unauthorized) code=401; outcome=unauthenticated ;;
    Forbidden) code=403; outcome=forbidden ;;
    NotFound) code=404; outcome= ;;
    BadPath) code=400; outcome=invalid_integer ;;
    Rejected) code=422; outcome=nonpositive ;;
    *) fail "$1 state $index has no HTTP mapping for $decision" ;;
  esac
  if [ -n "$token" ]; then
    # The model has no keys; a fresh Idempotency-Key per step keeps writes independent.
    actual=$(curl -qsS --noproxy '*' --max-time 7 -o "$check/replay-body" -w '%{http_code}' -X "$method" \
      -H "Authorization: Bearer $token" -H "Idempotency-Key: replay-$1-$index" "$base$path")
  else
    actual=$(curl -qsS --noproxy '*' --max-time 7 -o "$check/replay-body" -w '%{http_code}' -X "$method" "$base$path")
  fi
  [ "$actual" = "$code" ] || fail "$1 state $index ($decision) returned HTTP $actual; expected $code"
  if [ -n "$outcome" ]; then
    actual_outcome=$(jq -r '.outcome // empty' "$check/replay-body" 2>/dev/null || true)
    [ "$actual_outcome" = "$outcome" ] || fail "$1 state $index returned outcome '$actual_outcome'; expected '$outcome'"
  fi
  report "$1" "$index" "$decision matched HTTP $code${outcome:+ ($outcome)}"
}
assert_one_row() {
  count=$(admin -Atc "SELECT count(*) FROM positives WHERE value = $1")
  [ "$count" = 1 ] || fail "Expected one committed row for model replay value $1; found $count"
}
assert_log() {
  grep -Fq "$2" "$1" || { cat "$1" >&2; fail "Missing replay event: $2"; }
}

writer=$(repeat e)
writer_digest=$(printf '%s' "$writer" | shasum -a 256 | awk '{print $1}')
reader=$(repeat b)
bad=$(repeat f)

expect_state routeDecisionTest 1 decision Allowed
verify_http routeDecisionTest 1 GET /positive/7 ''
expect_state routeDecisionTest 2 decision Unauthorized
verify_http routeDecisionTest 2 POST /positives/8 ''
unmapped routeDecisionTest 3 'activate(Writer) is seeded fixture state with no standalone server response.'
expect_state routeDecisionTest 4 decision Allowed
verify_http routeDecisionTest 4 POST /positives/90000 "$writer"
assert_one_row 90000

expect_state readerDeniedTest 1 role Reader
unmapped readerDeniedTest 1 'activate(Reader) is seeded fixture state; the following HTTP and WebSocket probes observe its effects.'
expect_state readerDeniedTest 2 decision Forbidden
verify_http readerDeniedTest 2 POST /positives/9223372036854775808 "$reader"
expect_state readerDeniedTest 3 socket AwaitingAuth
expect_state readerDeniedTest 4 socket Closed
otp escript scripts/ws_client.escript trace-denied "$ws_port" "$reader" >"$check/replay-reader-ws.log" 2>&1 || { cat "$check/replay-reader-ws.log" >&2; fail 'Reader WebSocket replay failed'; }
assert_log "$check/replay-reader-ws.log" 'TRACE connect AwaitingAuth'
assert_log "$check/replay-reader-ws.log" 'TRACE authenticate Closed'
report readerDeniedTest 3-4 'reader WebSocket authentication closed as modeled'

expect_state wireAdmissionTest 1 decision Allowed
verify_http wireAdmissionTest 1 GET /positive/7 ''
expect_state wireAdmissionTest 2 decision NotFound
verify_http wireAdmissionTest 2 POST /unknown/7 ''
expect_state wireAdmissionTest 3 decision Unauthorized
verify_http wireAdmissionTest 3 POST /positives/9223372036854775808 ''
unmapped wireAdmissionTest 4 'activate(Writer) is seeded fixture state with no standalone server response.'
expect_state wireAdmissionTest 5 decision BadPath
verify_http wireAdmissionTest 5 POST /positives/9223372036854775808 "$writer"
expect_state wireAdmissionTest 6 decision Rejected
verify_http wireAdmissionTest 6 POST /positives/0 "$writer"
expect_state wireAdmissionTest 7 decision Allowed
expect_state wireAdmissionTest 7 writeReady true
verify_http wireAdmissionTest 7 POST /positives/90001 "$writer"
assert_one_row 90001

unmapped domainRejectionTest 1 'activate(Writer) is seeded fixture state with no standalone server response.'
expect_state domainRejectionTest 2 decision Rejected
verify_http domainRejectionTest 2 POST /positives/0 "$writer"

unmapped savedWriteTest 1 'activate(Writer) is seeded fixture state.'
expect_state savedWriteTest 2 decision Allowed
unmapped savedWriteTest 2 'requestWire is an internal pre-persistence gate; HTTP exposes its result together with persist.'
expect_state savedWriteTest 3 decision Saved
expect_state savedWriteTest 3 tx Committed
expect_state savedWriteTest 3 lease Returned
expect_state savedWriteTest 3 terminalSends 1
verify_http savedWriteTest 3 POST /positives/90003 "$writer"
assert_one_row 90003

expect_state deniedSocketTest 1 socket AwaitingAuth
expect_state deniedSocketTest 2 socket Closed
otp escript scripts/ws_client.escript trace-denied "$ws_port" "$bad" >"$check/replay-denied-ws.log" 2>&1 || { cat "$check/replay-denied-ws.log" >&2; fail 'Unauthenticated WebSocket replay failed'; }
assert_log "$check/replay-denied-ws.log" 'TRACE connect AwaitingAuth'
assert_log "$check/replay-denied-ws.log" 'TRACE authenticate Closed'
report deniedSocketTest 1-2 'handshake and rejected authentication matched the model'

expect_state disconnectTest 1 socket AwaitingAuth
expect_state disconnectTest 2 socket Closed
otp escript scripts/ws_client.escript trace-disconnect "$ws_port" >"$check/replay-disconnect-ws.log" 2>&1 || { cat "$check/replay-disconnect-ws.log" >&2; fail 'WebSocket disconnect replay failed'; }
assert_log "$check/replay-disconnect-ws.log" 'TRACE connect AwaitingAuth'
assert_log "$check/replay-disconnect-ws.log" 'TRACE disconnect Closed'
report disconnectTest 1-2 'handshake and client disconnect matched the model'

# The model's expiry input is represented by an admin-created short-lived fixture.
expired=$(repeat h)
expired_digest=$(printf '%s' "$expired" | shasum -a 256 | awk '{print $1}')
admin -c "INSERT INTO app_sessions (token_digest, role, expires_at) VALUES (decode('$expired_digest', 'hex'), 'writer', clock_timestamp() + interval '10 seconds')" >/dev/null
expect_state expiredSocketTest 1 socket AwaitingAuth
unmapped expiredSocketTest 2 'activate(Writer) is represented by inserting the short-lived test fixture.'
expect_state expiredSocketTest 3 socket Ready
expect_state expiredSocketTest 4 nextSeq 2
expect_state expiredSocketTest 5 nextSeq 3
expect_state expiredSocketTest 6 session Expired
expect_state expiredSocketTest 6 socket Closed
expect_state expiredSocketTest 7 decision Unauthorized
otp escript scripts/ws_client.escript trace-expire "$ws_port" "$expired" >"$check/replay-expired-ws.log" 2>&1 &
ws_pid=$!
wait "$ws_pid" || { cat "$check/replay-expired-ws.log" >&2; fail 'Expiry did not close the WebSocket'; }
ws_pid=
assert_log "$check/replay-expired-ws.log" 'TRACE message(1) nextSeq=2'
assert_log "$check/replay-expired-ws.log" 'TRACE message(2) nextSeq=3'
assert_log "$check/replay-expired-ws.log" 'TRACE invalidate(Expired) Closed'
report expiredSocketTest 1 'WebSocket handshake returned AwaitingAuth'
report expiredSocketTest 3-5 'writer authentication and ordered messages advanced nextSeq to 3'
report expiredSocketTest 6 'expiry closed the authenticated WebSocket'
expired_row=$(admin -Atc "SELECT expires_at <= clock_timestamp() AND revoked_at IS NULL FROM app_sessions WHERE token_digest = decode('$expired_digest', 'hex')")
[ "$expired_row" = t ] || fail 'The expiry replay socket closed before its model session expired'
verify_http expiredSocketTest 7 POST /positives/90004 "$expired"

expect_state revokedSocketTest 1 role Writer
unmapped revokedSocketTest 1 'activate(Writer) is the pre-existing writer fixture.'
expect_state revokedSocketTest 2 socket AwaitingAuth
expect_state revokedSocketTest 3 socket Ready
expect_state revokedSocketTest 4 session Revoked
expect_state revokedSocketTest 4 socket Closed
otp escript scripts/ws_client.escript trace-revoke "$ws_port" "$writer" >"$check/replay-revoked-ws.log" 2>&1 &
ws_pid=$!
# The authentication reply can take 2s under load.
for _ in $(seq 1 30); do
  grep -q '^READY$' "$check/replay-revoked-ws.log" 2>/dev/null && break
  kill -0 "$ws_pid" 2>/dev/null || { cat "$check/replay-revoked-ws.log" >&2; fail 'Revoked WebSocket did not authenticate'; }
  sleep 0.1
done
assert_log "$check/replay-revoked-ws.log" 'READY'
admin -c "UPDATE app_sessions SET revoked_at = clock_timestamp() WHERE token_digest = decode('$writer_digest', 'hex')" >/dev/null
wait "$ws_pid" || { cat "$check/replay-revoked-ws.log" >&2; fail 'Revocation did not close the WebSocket'; }
ws_pid=
assert_log "$check/replay-revoked-ws.log" 'TRACE invalidate(Revoked) Closed'
report revokedSocketTest 2-4 'writer authentication followed by revocation closed the socket'
status=$(curl -qsS --noproxy '*' --max-time 7 -o "$check/replay-revoked-body" -w '%{http_code}' -X POST -H "Authorization: Bearer $writer" "$base/positives/90005")
[ "$status" = 401 ] || fail "Revoked model session returned HTTP $status; expected 401"
outcome=$(jq -r '.outcome // empty' "$check/replay-revoked-body" 2>/dev/null || true)
[ "$outcome" = unauthenticated ] || fail "Revoked model session returned '$outcome'; expected unauthenticated"
report revokedSocketTest 4 'the revoked session also rejected the next protected HTTP request'

# The DB harness checks checkout leases and terminal outcomes, not in-flight COMMIT state.
for item in \
  'commitTest 1 Open Held 0' 'commitTest 2 Committing Held 1' \
  'errorOrCooperativeCancelTest 1 Open Held 0' \
  'rollbackFailureTest 1 Open Held 0' 'hardCancelOrOwnerDeathTest 1 Open Held 0' \
  'unknownCommitTest 1 Open Held 0' 'unknownCommitTest 2 Committing Held 1' \
  'ownerDeathAfterSendTest 1 Open Held 0' 'ownerDeathAfterSendTest 2 Committing Held 1'; do
  set -- $item
  expect_state "$1" "$2" tx "$3"
  expect_state "$1" "$2" lease "$4"
  expect_state "$1" "$2" terminalSends "$5"
  if [ "$2" = 2 ]; then
    unmapped "$1" "$2" 'sendCommit has no observation before the terminal reply.'
  fi
done
expect_state commitTest 3 tx Committed
expect_state commitTest 3 lease Returned
expect_state commitTest 3 terminalSends 1
expect_state errorOrCooperativeCancelTest 2 tx RolledBack
expect_state errorOrCooperativeCancelTest 2 lease Returned
expect_state errorOrCooperativeCancelTest 2 terminalSends 1
expect_state rollbackFailureTest 2 tx Abandoned
expect_state rollbackFailureTest 2 lease Discarded
expect_state rollbackFailureTest 2 terminalSends 1
expect_state hardCancelOrOwnerDeathTest 2 tx Abandoned
expect_state hardCancelOrOwnerDeathTest 2 lease Discarded
expect_state ownerDeathAfterSendTest 3 tx Unknown
expect_state ownerDeathAfterSendTest 3 lease Discarded
expect_state ownerDeathAfterSendTest 3 terminalSends 1
expect_state hardCancelOrOwnerDeathTest 2 terminalSends 0
expect_state unknownCommitTest 3 tx Unknown
expect_state unknownCommitTest 3 lease Discarded
expect_state unknownCommitTest 3 terminalSends 1
expect_state unknownWriteTest 1 session Active
expect_state unknownWriteTest 2 decision Allowed
expect_state unknownWriteTest 3 decision UnknownResult
expect_state unknownWriteTest 3 lease Discarded
expect_state unknownWriteTest 3 tx Unknown
unmapped unknownWriteTest 1 'activate(Writer) is an external fixture input.'
unmapped unknownWriteTest 2 'requestWire is an internal pre-persistence gate; the DB harness covers the terminal transaction.'
unmapped unavailableWriteTest 1 'activate(Writer) is an external fixture input.'
unmapped unavailableWriteTest 2 'requestWire is an internal pre-persistence gate.'
expect_state unavailableWriteTest 3 decision Unavailable
expect_state unavailableWriteTest 3 tx NotStarted
expect_state unavailableWriteTest 3 lease NoLease
expect_state unavailableWriteTest 3 terminalSends 0
unmapped unavailableWriteTest 3 'HTTP-level PostgreSQL outage is handled outside this replay assignment; no unavailable write is claimed as covered.'
unmapped ownerDeathAfterSendTest 3 'owner death after dispatch is not synchronized by ack_proxy; unknownCommitTest separately checks the same final state via a lost ACK.'
expect_state unknownWriteTest 3 terminalSends 1

otp erlc -Werror -o "$check" scripts/db_cases.erl scripts/ack_proxy.erl
otp env PGDATABASE=sample_api PGUSER=app PGPASSWORD= \
  erl -noshell -pa "$check" -pa "$ship"/*/ebin \
  -eval "ok = db_cases:run($pg_port), halt()." >"$check/replay-db.log" 2>&1 || {
    cat "$check/replay-db.log" >&2
    fail 'DB transaction replay failed'
  }
assert_log "$check/replay-db.log" 'DB commit and rollback returned backend'
assert_log "$check/replay-db.log" 'DB timed-out query and dead owner discarded and replaced'
assert_log "$check/replay-db.log" 'DB lost COMMIT ACK is unknown with one committed row; lost ROLLBACK ACK discarded and recovered'
report commitTest 1 'db_cases checked out a lease and completed its transaction'
report errorOrCooperativeCancelTest 1 'db_cases checked out a lease before rollback'
report rollbackFailureTest 1 'ack_proxy case checked out a lease before the lost ROLLBACK ACK'
report hardCancelOrOwnerDeathTest 1 'owner-monitor case checked out a lease before owner death'
report unknownCommitTest 1 'ack_proxy case checked out a lease before the lost COMMIT ACK'
report ownerDeathAfterSendTest 1 'the ack_proxy case observes the modeled checkout; owner death after dispatch remains unmapped'
report commitTest 3 'COMMIT returned the lease and committed one row'
report errorOrCooperativeCancelTest 2 'ROLLBACK returned the lease without a row'
report rollbackFailureTest 2 'lost ROLLBACK ACK discarded the connection'
report hardCancelOrOwnerDeathTest 2 'owner death discarded the connection'
report unknownCommitTest 3 'lost COMMIT ACK yielded unknown, one committed row, and no retry'
report unknownWriteTest 3 'persist(CommitAckLost) matched the unknown transaction outcome'
