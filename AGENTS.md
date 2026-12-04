# lairon

## Gleam, Wisp, and Cure

- Keep HTTP routes and OpenAPI 3.1.1 together in `src/transport/routes.gleam`; put the authenticated WebSocket protocol in `src/transport/socket.gleam`. Route through `src/application/` and Erlang `src/app_db.erl`; keep `domain/` pure.
- The five features are Bearer writer/reader authorization, fixture-only revocable sessions, single-send commit handling, authenticated ordered WebSocket messages, and monitored/deadlined database leases. WebSocket is outside OpenAPI; its dependency-free Erlang client is `scripts/ws_client.escript`.
- `POST /positives/{value}` requires an `Idempotency-Key` (session-scoped, live at least 24 h after COMMIT, expired keys purged 10 per write). Keep the key row and the positives row in one transaction in `app_db.erl`; update `spec/idempotency.qnt` and its checks in `check.sh` together with any change to that contract.
- PostgreSQL 18 is required. `app_db.erl` uses epgsql 4.8.0; `db/schema.sql` and `db/fixtures.sql` define the database and test-only sessions. There is no login API.
- `sh scripts/check-model.sh` typechecks `spec/features.qnt` and `spec/idempotency.qnt`, downloads the platform-pinned Quint Rust evaluator, runs positive/reject traces and bounded invariant simulations for both, then writes named-test ITF traces of `features.qnt` with fixed seed `0x98` to `.gleam-tools/quint-replay/` (Node.js/npm or Quint 0.35.0 required).
- On Darwin arm64 and Linux x86_64/aarch64, `sh scripts/gleam.sh fetch` gets pinned build inputs and `sh scripts/check.sh` checks formatting, runs offline `gleeunit` tests via `gleam test`, builds offline, validates served OpenAPI with jq and Redocly CLI 1.27.2 (Node.js/npm required), and exercises HTTP/WS/DB behavior while replaying mapped Quint states against the running shipment, including HTTP 500 outcomes for lost COMMIT acknowledgements and PostgreSQL outages plus recovery. Offline checks require `sandbox-exec` on macOS or `unshare` user/network namespaces on Linux. Public CI runs on `macos-latest`, `ubuntu-latest` (x86_64), and `ubuntu-24.04-arm` (aarch64) with PostgreSQL 18.
- Replay boundaries are explicit in `scripts/replay-model.sh`: fixture activation has no standalone output; `db_cases.erl` checks checkout leases and terminal outcomes but cannot observe an in-flight COMMIT; storage-unavailable writes and owner death after COMMIT dispatch are not independently replayed. The direct `db_cases.erl`/`ack_proxy.erl` harness checks observable transaction results. `check.sh` requires the ITF files from a prior `check-model.sh` run; rerun it after editing the spec.

## GitHub Actions

- Workflows live in `.github/workflows/`. Lint workflow changes with [`actionlint`](https://github.com/rhysd/actionlint) when it is installed. In private repositories, `.github/actionlint.yaml` declares the self-hosted ARC runner label (`arc-runner-*`) used by `runs-on`; keep the two in sync instead of switching `runs-on` to a hosted label.
- Follow the `github-actions-hardening` skill when writing or reviewing workflows: keep `permissions:` minimal and pass untrusted `${{ github.event.* }}` values through `env:` instead of interpolating them into `run:`.
- Inspect CI from the terminal with `gh pr checks`, or find a run with `gh run list` and read its failures with `gh run view <run-id> --log-failed` (the run ID is required outside an interactive terminal).
- GitHub docs index for agents: https://docs.github.com/llms.txt

## Agent skills

Pinned copies in `.claude/skills/` (read by Claude Code and OMP):

- `github-actions-hardening` (`github/awesome-copilot@227949a7542a55d2155c00e7cdb998d9a0fee4f3`)
