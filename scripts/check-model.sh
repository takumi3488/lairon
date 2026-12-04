#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
umask 077
fail() { printf '%s\n' "$*" >&2; exit 1; }
verify() {
  printf '%s  %s\n' "$1" "$2" | shasum -a 256 -c --status || fail "SHA-256 mismatch: $2"
}

case "$(uname -s):$(uname -m)" in
  Darwin:arm64)
    evaluator_target=aarch64-apple-darwin
    evaluator_sha=cc016a73031f8717f7c7b9f2a54eb21b15d58b2a1f1ee7f1750a225e00a76672
    ;;
  Linux:x86_64)
    evaluator_target=x86_64-unknown-linux-gnu
    evaluator_sha=774020b648a887f511d040fd564a8223c62a996b80f8dc50ea24d8630235be51
    ;;
  Linux:aarch64)
    evaluator_target=aarch64-unknown-linux-gnu
    evaluator_sha=bba4edec6fc51a0491cc54add445b7204819cbcb013bd32222f5e97c00f126ef
    ;;
  *) fail 'Quint model checks support Darwin arm64, Linux x86_64, and Linux aarch64' ;;
esac
quint_home=${QUINT_HOME:-"$(pwd -P)/.gleam-tools/quint"}
export QUINT_HOME=$quint_home
evaluator_dir=$quint_home/rust-evaluator-v0.8.0
evaluator_archive=$evaluator_dir/quint_evaluator-$evaluator_target.tar.gz
mkdir -p "$evaluator_dir"
download=$(mktemp "$evaluator_dir/download.XXXXXXXX")
trap 'rm -f "$download"' EXIT
if [ ! -f "$evaluator_archive" ]; then
  /usr/bin/env -i PATH=/usr/bin:/bin curl -qfsSL --proto '=https' --proto-redir '=https' \
    --connect-timeout 20 --max-time 180 \
    -o "$download" "https://github.com/quint-co/quint/releases/download/evaluator/v0.8.0/quint_evaluator-$evaluator_target.tar.gz"
  verify "$evaluator_sha" "$download"
  mv "$download" "$evaluator_archive"
fi
verify "$evaluator_sha" "$evaluator_archive"
tar -xzf "$evaluator_archive" -C "$evaluator_dir"
chmod 700 "$evaluator_dir/quint_evaluator"

spec="spec/features.qnt"
idempotency_spec="spec/idempotency.qnt"
for model in "$spec" "$idempotency_spec"; do
  [ -f "$model" ] || fail "Missing Quint model: $model."
done

package='@informalsystems/quint@0.35.0'
if command -v quint >/dev/null 2>&1 && [ "$(quint --version 2>/dev/null)" = "0.35.0" ]; then
  set -- quint
elif command -v npx >/dev/null 2>&1; then
  set -- npx --yes "$package"
else
  echo "Install Node.js/npm for pinned Quint 0.35.0, or put quint 0.35.0 on PATH." >&2
  exit 1
fi

"$@" typecheck "$spec"
trace_dir=.gleam-tools/quint-replay
mkdir -p "$trace_dir"
for trace in "$trace_dir"/*.json; do
  if [ -f "$trace" ]; then rm -f "$trace"; fi
done
"$@" test "$spec" --match 'Test$' --seed=0x98 --max-samples=1 \
  --out-itf "$trace_dir/{test}_{seq}.json"

generated_tests=0
for trace in "$trace_dir"/*.json; do
  [ -f "$trace" ] || continue
  generated_tests=$((generated_tests + 1))
done
expected_tests=$(grep -Ec '^[[:space:]]*run [A-Za-z0-9_]*Test[[:space:]]*=' "$spec" || true)
if [ "$generated_tests" -ne "$expected_tests" ]; then
  echo "Generated $generated_tests Quint traces; expected $expected_tests named tests." >&2
  exit 1
fi

# Every reject trace of a model must fail with QNT511, and only those.
check_rejects() {
  model=$1
  shift
  expected_rejects=$(grep -Ec '^[[:space:]]*run reject[^=]*=' "$model" || true)
  [ "$expected_rejects" -gt 0 ] || fail "No reject traces found in $model."
  if reject_output=$("$@" test "$model" --match '^reject' 2>&1); then
    printf '%s\n' "$reject_output" >&2
    fail "Reject traces in $model unexpectedly passed."
  fi
  qnt511_count=$(printf '%s\n' "$reject_output" | grep -c 'QNT511' || true)
  if [ "$qnt511_count" -ne "$expected_rejects" ]; then
    printf '%s\n' "$reject_output" >&2
    fail "Found $qnt511_count QNT511 failures in $model; expected $expected_rejects reject traces."
  fi
  printf 'Verified %s reject traces in %s fail with QNT511.\n' "$qnt511_count" "$model"
}

check_rejects "$spec" "$@"
"$@" run "$spec" --invariant=wsSafety --seed=0x98 --max-steps=25 --max-samples=100 --verbosity=0
"$@" run "$spec" --invariant=txSafety --seed=0x98 --max-steps=25 --max-samples=100 --verbosity=0

# Idempotency-Key contract: session-scoped keys, >= 24 h after COMMIT, batched purge.
"$@" typecheck "$idempotency_spec"
"$@" test "$idempotency_spec" --match 'Test$'
check_rejects "$idempotency_spec" "$@"
for invariant in atomicKeyWrite onePositivePerLiveKey keyBindsOneValue noDoubleCommitSend keptAtLeastTtl; do
  "$@" run "$idempotency_spec" --invariant="$invariant" --seed=0x98 --max-steps=30 --max-samples=100 --verbosity=0
done
