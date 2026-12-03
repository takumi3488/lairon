#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

spec="spec/features.qnt"
if [ ! -f "$spec" ]; then
  echo "Missing Quint model: $spec." >&2
  exit 1
fi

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
"$@" test "$spec" --match 'Test$'

expected_rejects=$(grep -Ec '^[[:space:]]*run reject[^=]*=' "$spec" || true)
if [ "$expected_rejects" -eq 0 ]; then
  echo "No reject traces found in $spec." >&2
  exit 1
fi

if reject_output=$("$@" test "$spec" --match '^reject' 2>&1); then
  echo "Reject traces unexpectedly passed." >&2
  printf '%s\n' "$reject_output" >&2
  exit 1
fi
qnt511_count=$(printf '%s\n' "$reject_output" | grep -c 'QNT511' || true)
if [ "$qnt511_count" -ne "$expected_rejects" ]; then
  echo "Found $qnt511_count QNT511 failures; expected $expected_rejects reject traces." >&2
  printf '%s\n' "$reject_output" >&2
  exit 1
fi
printf 'Verified %s reject traces fail with QNT511.\n' "$qnt511_count"

"$@" run "$spec" --invariant=wsSafety --seed=0x98 --max-steps=25 --max-samples=100 --verbosity=0
"$@" run "$spec" --invariant=txSafety --seed=0x98 --max-steps=25 --max-samples=100 --verbosity=0
