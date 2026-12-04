#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
package="app_lairon"
cache=$(pwd -P)/.gleam-tools
gleam=${1:?usage: sh scripts/types.sh /path/to/gleam}
work=$(mktemp -d "$cache/types.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM

mkdir -p "$work/tmp"
fail() { printf '%s\n' "$*" >&2; exit 1; }
PATH="$cache/otp/bin:$cache:/usr/bin:/bin:/usr/sbin:/sbin"
export PATH
case "$(uname -s):$(uname -m)" in
  Darwin:arm64)
    offline() {
      /usr/bin/env -i PATH="$PATH" HOME="$cache/home" TMPDIR="$work/tmp" \
        ERL_FLAGS='+S 2:2' ERL_CRASH_DUMP="$work/tmp/erl_crash.dump" \
        /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' \
        env HEX_OFFLINE=1 "$@"
    }
    ;;
  Linux:x86_64|Linux:aarch64)
    command -v unshare >/dev/null 2>&1 || fail 'Linux offline checks require util-linux unshare'
    if ! /usr/bin/env -i PATH="$PATH" unshare --user --map-root-user --net -- /usr/bin/true \
      >/dev/null 2>&1; then
      fail 'Cannot create Linux user/network namespace for offline checks; enable unprivileged user namespaces'
    fi
    offline() {
      /usr/bin/env -i PATH="$PATH" HOME="$cache/home" TMPDIR="$work/tmp" \
        ERL_FLAGS='+S 2:2' ERL_CRASH_DUMP="$work/tmp/erl_crash.dump" \
        unshare --user --map-root-user --net -- env HEX_OFFLINE=1 "$@"
    }
    ;;
  *) fail 'Cure build supports Darwin arm64, Linux x86_64, and Linux aarch64' ;;
esac

# Keep the verified dependency build; only the mutated source file changes.
project=$work/project
mkdir -p "$project"
cp gleam.toml manifest.toml "$project/"
cp -R src bridge domain "$project/"

expect_check_failure() {
  label=$1 path=$2 mutation=$3 diagnostic=$4
  sed "$mutation" "$path" > "$work/mutated.gleam"
  mv "$work/mutated.gleam" "$project/$path"
  if (cd "$project" && offline "$gleam" check) >"$work/$label.log" 2>&1; then
    printf '%s\n' "Expected Gleam check to reject $label mutation" >&2
    exit 1
  fi
  grep -Fq "$diagnostic" "$work/$label.log" || { cat "$work/$label.log" >&2; exit 1; }
  cp "$path" "$project/$path"
}

(cd "$project" && offline "$gleam" check)
printf 'Gleam positive control passed\n'

socket=src/transport/socket.gleam
routes=src/transport/routes.gleam
expect_check_failure token-int "$socket" \
  's/save_positive.role(token)/save_positive.role(1)/' 'Type mismatch'
expect_check_failure save-bool "$routes" \
  's/Ok(save_positive.Saved) -> json_reply(saved)/True -> json_reply(saved)/' 'Type mismatch'
expect_check_failure no-reader "$routes" \
  '/Ok(save_positive.Reader) ->/d' 'Inexhaustive patterns'
expect_check_failure no-session-unavailable "$routes" \
  '/Error(save_positive.SessionUnavailable) ->/d' 'Inexhaustive patterns'
expect_check_failure no-commit-unknown "$routes" \
  '/Error(save_positive.CommitUnknown) ->/d' 'Inexhaustive patterns'
expect_check_failure no-key-in-progress "$routes" \
  '/Error(save_positive.KeyInProgress) ->/d' 'Inexhaustive patterns'
expect_check_failure sequence-string "$socket" \
  's/Ready(token, 1, tick)/Ready(token, "1", tick)/' 'Type mismatch'

awk 'NR == 1 { print; print "import app_db"; next } { print }' "$socket" > "$project/$socket"
cp scripts/architecture.escript "$project/"
if (cd "$project" && offline escript architecture.escript source "$package") >"$work/layer.log" 2>&1; then
  printf '%s\n' 'Expected architecture check to reject transport importing app_db' >&2
  exit 1
fi
grep -Fq '<<"app_db">>' "$work/layer.log" || { cat "$work/layer.log" >&2; exit 1; }
printf 'Gleam type mutations and layer mutation rejected\n'
