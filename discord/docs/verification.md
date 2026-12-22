# Verification — 11 November 2026

Verified locally with Rust 1.95.0, PostgreSQL 18.6 and Redis 8.10.3 on macOS/ARM64.
The server and terminal client were built in the debug profile.

| Check | Result |
|---|---|
| `cargo fmt --check` | Passed |
| `cargo clippy --locked --all-targets -- -D warnings` | Passed |
| `cargo test --locked --all-targets` | 3 unit tests passed; integration tests explicitly ignored by this command |
| Integration suite with `--ignored --test-threads=1` | All 14 passed using real PostgreSQL, Redis, HTTP and WebSockets |
| `python3 scripts/demo.py` | Passed registration, roles, nonce replay, history, mentions, search and read cursors |
| `python3 scripts/check_client.py` | Passed live delivery, offline recovery, terminal posting and clean client exit |
| `python3 scripts/load.py --writers 8 --messages 25` | 400 accepted messages across two scenarios; all committed sequences verified |
| `/metrics` after walkthroughs | No HTTP server errors; no pending outbox rows; no remaining client sockets |
| `git diff --check` | Passed |

The integration suite covers concurrency, membership isolation and revocation,
multi-session presence, idempotent retries, cursor recovery, Unicode validation,
transactional rollback, duplicate publication after a database failure, bounded
gateway buffering, offline mentions, full-text search, rate-limit races, metrics
and socket shutdown.

The [saved load result](local-load-result.json) is one short local smoke run,
including Python client overhead. It is not a sustained benchmark, production
capacity estimate or latency guarantee. Cache state, compiler profile, hardware
and other processes can materially change the numbers.

Docker was unavailable locally, so these checks used isolated native services.
The Compose configuration and GitHub Actions workflow were authored but were not
executed here. They specify PostgreSQL 18 and Redis 7; local testing used Redis 8.
No claim is made that the remote CI workflow has already run.

Existing changes to the Rails projects and their CI workflow were preserved.
No commit, push or deployment was performed.
