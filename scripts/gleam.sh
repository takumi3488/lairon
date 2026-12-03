#!/bin/sh
set -eu
umask 077
cd "$(dirname "$0")/.."
root=$(pwd -P)
cache=$root/.gleam-tools
package="app_lairon"

fail() { printf '%s\n' "$*" >&2; exit 1; }
case "${1-}" in fetch|build) mode=$1 ;; *) fail 'Usage: sh scripts/gleam.sh fetch|build' ;; esac
[ "$(uname -s):$(uname -m)" = Darwin:arm64 ] || fail 'Cure build validated only on Darwin arm64'
mkdir -p "$cache/downloads" "$cache/nif" "$cache/home" "$cache/hex"
work=$(mktemp -d "$cache/work.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM

verify() {
  printf '%s  %s\n' "$1" "$2" | shasum -a 256 -c --status || fail "SHA-256 mismatch: $2"
}

asset() {
  file=$1 hash=$2 url=$3
  if [ ! -f "$file" ]; then
    [ "$mode" = fetch ] || fail "Missing $file; run sh scripts/gleam.sh fetch first"
    /usr/bin/env -i PATH=/usr/bin:/bin curl -qfsSL --proto '=https' --proto-redir '=https' \
      --connect-timeout 20 --max-time 180 -o "$work/download" "$url"
    verify "$hash" "$work/download"
    mv "$work/download" "$file"
  fi
  verify "$hash" "$file"
}

bin=$cache/downloads
nif=libmdex_native_nif-v0.3.4-nif-2.15-aarch64-apple-darwin.so
revision=f7ba5f446a7d48ed22d2be6f1f89743637ab8a80
asset "$bin/gleam.tar.gz" fa7c6113e162ab1d979f72e7dde3e907b87e4b30c518af178768e577d180324d \
  https://github.com/gleam-lang/gleam/releases/download/v1.19.2/gleam-v1.19.2-aarch64-apple-darwin.tar.gz
asset "$bin/otp.tar.gz" fedfd0ef48f3290cf144a0a20d77fb840e95b934073d2378d60f1fad7c91a837 \
  https://github.com/erlef/otp_builds/releases/download/OTP-29.1.3/otp-aarch64-apple-darwin.tar.gz
asset "$bin/elixir.zip" f424d6f0bb710a1d4898f2645d8ad6cab3f5eab8d71848c0dda2579d3a8e8a06 \
  https://github.com/elixir-lang/elixir/releases/download/v1.20.5/elixir-otp-29.zip
asset "$bin/hex.tar.gz" a168d82925a8866948994f7daa54dd91476c3a4dabf19d445b254164857c1021 \
  https://codeload.github.com/hexpm/hex/tar.gz/92cb6a1b10c9b008ccb6fa229f5d9916840dc09d
asset "$bin/rebar3" 75ee40bd4b718ad95113a80ac65904020316fe653f62da0740c7e1cc8ca07b50 \
  https://github.com/erlang/rebar3/releases/download/3.27.2/rebar3
asset "$bin/cure.tar.gz" c96f90d6a7e99bbff4a00a6790c73786311cca389a5e68d47803f5e0e3d8bfe6 \
  "https://codeload.github.com/cure-lang/cure-lang/tar.gz/$revision"
asset "$cache/nif/$nif.tar.gz" 698b0bda371e4cbed16094a063f7974c43d4e24e7203a938bcfbe4dac64519d7 \
  "https://github.com/leandrocp/mdex_native/releases/download/v0.3.4/$nif.tar.gz"

# Stage executable inputs from verified archives rather than running cached build output.
mkdir "$work/otp" "$work/elixir" "$work/cure" "$work/host" "$work/hex" "$work/tmp"
cp gleam.toml manifest.toml "$work/host/"
cp -R src "$work/host/"
tar -xzf "$bin/gleam.tar.gz" -C "$work" gleam
install -m 700 "$work/gleam" "$cache/gleam"
tar -xzf "$bin/otp.tar.gz" -C "$work/otp"
unzip -q "$bin/elixir.zip" -d "$work/elixir"
tar -xzf "$bin/cure.tar.gz" -C "$work/cure" --strip-components 1
tar -xzf "$bin/hex.tar.gz" -C "$work/hex" --strip-components 1
install -m 700 "$bin/rebar3" "$work/rebar3"
install -m 700 "$work/rebar3" "$cache/rebar3"
awk '{ print } /\{:marcli, "~> 0\.3"\},/ {
  print "      {:mdex, \"0.15.0\"},\n      {:mdex_native, \"0.3.4\"},"
}' "$work/cure/mix.exs" > "$work/mix.exs"
verify 35062b23c7403596a701c212811b7bdbce5fa1be2b1cb489b4e324a79996b627 "$work/mix.exs"
verify 95ba9c92720b724dd5ae6f28b80a244546af347de05be4dbfbcd5f8d4778ec74 scripts/cure.mix.lock
mv "$work/mix.exs" "$work/cure/mix.exs"
cp scripts/cure.mix.lock "$work/cure/mix.lock"

# Only the fetch branch has network; neither branch inherits credentials or proxy settings.
tool() {
  /usr/bin/env -i PATH="$work:$work/elixir/bin:$work/otp/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
    HOME="$cache/home" TMPDIR="$work/tmp" MIX_HOME="$work/mix" HEX_HOME="$cache/hex" \
    MIX_ENV=dev MIX_REBAR3="$work/rebar3" RUSTLER_PRECOMPILED_GLOBAL_CACHE_PATH="$cache/nif" \
    ERL_FLAGS='+S 4:4' ERL_CRASH_DUMP="$work/tmp/erl_crash.dump" LANG=en_US.UTF-8 "$@"
}
offline() {
  tool /usr/bin/sandbox-exec -p '(version 1)(allow default)(deny network*)' \
    env HEX_OFFLINE=1 MIX_OS_CONCURRENCY_LOCK=0 "$@"
}

lock_hash=08442271d0c9d0c448dc8dc5a46b64dc27e978d2734752be8203aab2b6ab4110
verify "$lock_hash" manifest.toml
# Build Hex with OTP 29 rather than loading a release archive compiled for an older OTP.
(cd "$work/hex" && offline mix install)
if [ "$mode" = fetch ]; then
  (cd "$work/cure" && tool mix deps.get --check-locked)
  (cd "$work/host" && tool gleam deps download)
  verify "$lock_hash" "$work/host/manifest.toml"
  exit
fi

# Allow for slower hosted macOS runners when compiling the pinned Cure standard library.
# shellcheck disable=SC3045
ulimit -t 1800
# Local builds are serial; the lock bypass is needed only inside the network sandbox.
(cd "$work/host" && offline gleam format --check src)
offline escript scripts/architecture.escript source "$package"
(cd "$work/host" && offline gleam check)
(cd "$work/cure" && offline mix deps.get --check-locked && offline mix compile && offline mix escript.build)
verify fceb0838657f224030294d5caecdbde0af13284f9a29669579265a24ac6b7d0b \
  "$work/cure/_build/dev/lib/mdex_native/priv/native/$nif"
offline env CURE_HOME="$work/cure" "$work/cure/cure" compile domain/positive.cure --output-dir "$work/domain"
generation=$(cat "$work/domain/current")
case "$generation" in ''|*[!0-9a-f]*) fail 'Invalid Cure generation ID' ;; esac
(cd "$work/host" && offline gleam export erlang-shipment)
verify "$lock_hash" "$work/host/manifest.toml"
ship=$work/host/build/erlang-shipment
ebin=$ship/$package/ebin
cp "$work/domain/.cure_generations/$generation/Cure.Domain.Positive.beam" "$ebin/"
offline erlc -Werror -o "$ebin" bridge/cure_abi.erl
[ -z "$(find "$ship" -type l -print -quit)" ] || fail 'Unexpected shipment symlink'
offline escript scripts/architecture.escript beam "$package" "$ship"

# Publish only the OTP extracted from the archive verified by this build.
rm -rf "$cache/otp"
mv "$work/otp" "$cache/otp"
mkdir -p build
rm -rf build/erlang-shipment
mv "$ship" build/erlang-shipment
printf 'Shipment: build/erlang-shipment/entrypoint.sh run\n'
