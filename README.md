# lairon

Gleam/OTP JSON API with Wisp and Mist. The GitHub repository and directory are named `lairon`; the Gleam package and OTP application are `app_lairon`.

## Run locally

The pinned Cure compiler build is verified on Darwin arm64 and Linux x86_64/aarch64. Generation itself does not need Gleam, Erlang, or network access apart from temple-t's standard repository registration. Install PostgreSQL 18 (`initdb`, `pg_ctl`, `psql`), Node.js/npm, `jq`, and `curl`. Model checks need Quint 0.35.0 or Node.js/npm; the script fetches a platform-pinned Rust evaluator into `.gleam-tools/quint`.

```sh
sh scripts/check-model.sh   # verify the model and write deterministic ITF traces (seed 0x98)
sh scripts/gleam.sh fetch   # public downloads into .gleam-tools/; no credentials inherited
sh scripts/check.sh        # offline unit tests, build, OpenAPI validation, runtime checks, and replay against a disposable PostgreSQL cluster
```

`check-model.sh` writes named-test traces to `.gleam-tools/quint-replay/`. `check.sh` replays observable HTTP and WebSocket states against the running shipment; `scripts/replay-model.sh` uses `db_cases.erl` and `ack_proxy.erl` for transaction outcomes. Session activation is fixture setup. The DB harness checks returned checkout leases and terminal outcomes, but not the in-flight COMMIT state. Storage-unavailable writes are not replayed, and owner death after COMMIT dispatch is not distinguishable from a lost ACK; the script reports these as unmapped. `check.sh` fails unless `check-model.sh` has written the traces; rerun `check-model.sh` after editing the spec.

The runtime test starts and removes its own PostgreSQL cluster. To run the app separately, create a database and an `app` login, apply `db/schema.sql` as the database owner, and load `db/fixtures.sql` **only** in a development database. Then:

```sh
PGHOST=127.0.0.1 PGPORT=5432 PGDATABASE=sample_api PGUSER=app PGPASSWORD=your-password \
  PATH="$PWD/.gleam-tools/otp/bin:$PATH" sh build/erlang-shipment/entrypoint.sh run
```

Use a fresh writable checkout and run these commands serially. The offline build uses `sandbox-exec` on Darwin and a Linux user/network namespace via `unshare`; it fails closed if the required sandbox is unavailable. On Ubuntu 24.04, AppArmor may require `sudo sysctl -w kernel.apparmor_restrict_unprivileged_userns=0`. The build also uses exact locks. The service requires `PGHOST`, `PGPORT`, `PGDATABASE`, and `PGUSER`; `PGPASSWORD` is optional. PostgreSQL transport is plaintext; use a trusted network, such as loopback. Generated public CI starts a disposable PostgreSQL 18 cluster on `macos-latest`, `ubuntu-latest` (x86_64), and `ubuntu-24.04-arm` (aarch64); private projects run the same checks with `bash scripts/local-checks.sh`.

`GET /positive/{value}` is public. `POST /positives/{value}` stores positive PostgreSQL `bigint` values and requires an active writer session. Values above `9223372036854775807` receive `400`. Reader tokens receive `403`; missing, invalid, expired, or revoked tokens receive `401`. `GET /openapi.json` serves OpenAPI 3.1.1. A write can return `500 {"outcome":"unknown"}` if its COMMIT acknowledgement is lost; the server never retries it.

Every `POST` needs an `Idempotency-Key` header of 1-64 `A-Z a-z 0-9 _ -` characters (checked after authentication and the value): missing → `400 missing_idempotency_key`, malformed → `400 invalid_idempotency_key`. Keys belong to the session token and stay live for at least 24 hours after their COMMIT. Repeating a key with the same value returns `201 saved` with `Idempotent-Replayed: true` and stores nothing; another value returns `422 idempotency_key_reused`. If the same key is still being written, the request waits up to 1 second and then returns `409 idempotency_key_in_progress`. After `500 unknown`, retry with the same key: a durable write is replayed, otherwise it is stored once. An expired key is stored as new; each write also deletes up to 10 expired keys. `spec/idempotency.qnt` models this contract.

`/ws` is outside OpenAPI. Send `auth <token>` within five seconds; an active writer receives `ready`. Send `seq 1`, then increment by one after each `accepted:<n>` response. Gaps and duplicates receive no acknowledgement. Expired or revoked sessions are rejected at the next check; idle sockets check every 100 ms.

There is no login/session-issuance endpoint. The sample bearer tokens are development fixtures in `db/fixtures.sql` (`a` repeated 64 times is the writer token, `b` repeated 64 times is a reader, and `g` repeated 64 times is reserved for HTTP failure/recovery checks); never use these tokens outside local checks. The OTP shipment does not need Gleam, Elixir, Mix, MDEx, or their build cache to run.

## Moving this starter into an application

| Path | Contract |
|---|---|
| `gleam.toml`, `manifest.toml`, `src/app_lairon.gleam` | Keep the package, main module and OTP entry point aligned. The package is `app_` plus the lowercase repository name with `-` and `.` mapped to `_`. |
| `src/transport/routes.gleam` | Keep HTTP matching and OpenAPI parameters, media types, status codes and response schemas in the same declaration. |
| `src/application/classify.gleam`, `src/application/save_positive.gleam`, `src/app_db.erl`, `bridge/cure_abi.erl`, `domain/positive.cure` | Transport calls application logic; application owns Cure/DB calls; the bridge is the narrow Cure ABI. Keep Cure pure and session/storage rules in PostgreSQL. |
| `db/schema.sql`, `db/fixtures.sql` | Session digests, one-way revocation, positive storage, and development-only session tokens. |
| `spec/features.qnt`, `scripts/check-model.sh` | Model tests and bounded simulation; not an exhaustive proof of the implementation. |
| `test/<package>_test.gleam` | Pure int64 path parsing, bearer parsing, and route-method decisions, run offline with `gleam test`. |
| `scripts/gleam.sh`, `scripts/cure.mix.lock`, `scripts/architecture.escript`, `scripts/check.sh`, `scripts/types.sh` | Keep the compiler and locks pinned. `gleam.sh build` formats and checks `src/` and `test/`, runs offline unit tests, and builds the shipment. `check.sh` checks served OpenAPI with jq and Redocly CLI 1.27.2 (Node.js/npm required), then exercises HTTP, session, WebSocket, and DB behavior. Update source inventory, BEAM import policy, compile-time mutations and runtime checks together when changing modules or wire behavior. |

The DB lease API commits or rolls back once per checkout, rejects foreign/double finishes, and discards uncertain connections rather than resending terminal commands. `scripts/check.sh` exercises the HTTP, session, WebSocket, and database behavior against a temporary PostgreSQL cluster, including HTTP `unknown` after a lost COMMIT acknowledgement and write recovery after a database restart.
