# Discord in Rust — design a real-time messaging system

A runnable, backend-only learning project: servers (called **guilds**), channels,
roles, ordered messages, WebSockets, presence, typing, unread counts, search,
and offline @mention inboxes. Rust + Axum + PostgreSQL + Redis. Default port **8099**.

**Start with [the design](docs/design.md)**: requirements, estimates, diagrams, the data model,
failures, trade-offs and interview questions. The endpoints and the reconnect protocol are
in [api.md](docs/api.md). This page is about running it and finding your way in the code.

The interesting question is not how to accept a WebSocket. It is how to reconcile
durable history with a live connection that can disappear at any moment.

## Run

Requires Rust (tested with 1.95.0), Docker Compose, and Python 3 for the demo.
You can also use locally installed PostgreSQL and Redis by changing the URLs.

```bash
cd discord
docker compose up -d --wait
cp .env.example .env
cargo run --locked
```

Migrations run automatically before the server starts. In another terminal:

```bash
cd discord
python3 scripts/demo.py
```

The demo creates two users, a guild and a channel; sends a message twice with the
same nonce; verifies there is one message; reads Bob's offline mention; searches
history; and advances Bob's read cursor. It prints IDs for further exploration.
It uses a fresh handle suffix each time, so rerunning does not need a database reset.

To try live chat, run `SHOW_DEMO_TOKENS=1 python3 scripts/demo.py`, then copy the
printed demo credentials into two terminals, one using each user's token:

```bash
CHAT_TOKEN=<alice-or-bob-token> CHANNEL_ID=<channel-id> cargo run --locked --example chat
```

The terminal client catches up from history, prints new messages, acknowledges
displayed messages, responds to heartbeats, and reconnects on transport failure.
Type `/quit` to exit. It prints an `AFTER_SEQ` value you can use on the next run.
Its intentionally simple recovery strategy reads canonical history on live
notifications; a production client would merge buffered events to reduce reads.

Health check: `curl http://127.0.0.1:8099/health`.
Prometheus metrics: `curl http://127.0.0.1:8099/metrics` (local/internal scraping).
Stop the application with Ctrl-C and dependencies with `docker compose stop`.
On Unix, SIGTERM also drains HTTP requests and closes sockets with a resync hint.
`docker compose down` retains the named PostgreSQL volume.

## Learn in this order

| Question | Implementation |
|---|---|
| How do concurrent posts agree on order? | [`messages::send`](src/messages.rs): lock the channel row, allocate `seq`, insert message. |
| What happens if the HTTP response is lost? | Unique `(channel_id, author_id, client_nonce)`; same request returns the original message. A changed body with the same nonce gets 409. |
| What if the process dies between saving and publishing? | Message + notifications + [`outbox`](migrations/0001_initial.sql) commit together. [`publish_batch`](src/realtime.rs) retries unpublished rows. |
| Why isn't Pub/Sub enough? | Redis does not retain events for disconnected sockets. PostgreSQL history repairs gaps. See [the reconnect protocol](docs/api.md#websocket-protocol). |
| What does "ordered delivery" really mean? | Sequences define canonical per-channel order. Live delivery can duplicate after worker failure; clients deduplicate and repair gaps. No global order is promised. |
| How do two app instances share events? | Every gateway subscribes to Redis; a PostgreSQL advisory lock elects one outbox publisher per batch. |
| How do slow clients avoid exhausting memory? | A bounded 512-event process queue and five-second socket write timeout; lagging clients reconnect and fetch history. |
| How are permissions enforced during races? | [`guilds::role`](src/guilds.rs) takes a shared membership lock for write transactions; role changes wait. Sockets recheck access before event delivery and on heartbeat. |
| How does presence survive multiple devices? | Redis sorted sets keyed by user, with one timestamp per session. A disconnect removes only that session. |
| How are unread counts cheap? | One monotonic cursor per user/channel; `last_seq - last_read_seq`. Messages are immutable in this version. |
| How does an offline user find a mention? | [`notifications`](src/notifications.rs) are durable and unique per recipient/message, with at most 20 explicit recipients. |
| How does search avoid a full application-side scan? | A generated `tsvector` and GIN index; permission-scoped, parameterized PostgreSQL queries. |

The documents describe this teaching implementation; they do not claim to reproduce Discord's private architecture.

## Tests

```bash
cargo fmt --check
cargo clippy --locked --all-targets -- -D warnings
cargo test --locked

# Requires the dependencies above; the PostgreSQL role must have CREATEDB.
TEST_DATABASE_URL=postgres://discord:discord@127.0.0.1:5549/discord \
TEST_REDIS_URL=redis://127.0.0.1:6399/0 \
cargo test --locked --test api -- --ignored --test-threads=1

# With the application running, verify the actual terminal client as well:
cargo build --locked --examples
python3 scripts/check_client.py
```

Integration tests are explicitly marked ignored so unit tests work without
services. Run the second command to exercise real HTTP, PostgreSQL, Redis, and
WebSockets. Each integration test creates a UUID-named database and drops it
after success. A failed test can leave its `discord_test_*` database for inspection.
Tests never flush Redis or modify existing application tables. Short-lived Redis
keys use fresh user UUIDs. Use a dedicated Redis instance: Pub/Sub is shared across
Redis logical database numbers.

Coverage includes permission isolation, concurrent nonce retries, channel
ordering, cursor pagination, Unicode limits, monotonic acknowledgements,
cross-gateway delivery, presence, socket revocation, outbox restart, transactional
failure injection, concurrent rate limiting, gateway overflow, offline mentions,
search, metrics, and graceful socket shutdown.
The separate [Rust CI workflow](../.github/workflows/discord-rust.yml) runs both suites.
See [verification notes](docs/verification.md) for the checks actually run and
the difference between the local and configured CI environments.

For a small load exercise against the running server:

```bash
python3 scripts/load.py --writers 8 --messages 25
```

This compares concurrent writes to one hot channel with one channel per writer,
reports HTTP latency and accepted throughput, and verifies every committed
sequence afterward. It creates fresh users/guilds and stays within the rate
quota. It includes client overhead and is not a capacity benchmark.
An example [local debug-build run](docs/local-load-result.json) is included as a
reproducibility note, not an SLO or a production sizing recommendation.

## Implemented scope and limits

This is a single-region modular service that can run multiple gateway instances
against the same PostgreSQL and Redis. It is intended to be small enough to read.

- All channels inherit guild membership; admins manage membership/channels,
  members post, viewers read. The owner's membership cannot be changed.
- Messages are immutable, limited to 2,000 Unicode scalar values. No edits,
  deletes, attachments, threads, DMs, reactions, or voice/video yet.
- Offline notifications mean a durable @mention inbox. Email, mobile push and
  background device delivery are not implemented.
- Registration mints a bearer token once and stores its SHA-256 digest. There is
  no password login, account recovery, token rotation, or public-registration
  abuse defense. Bind locally for the learning demo.
- WebSockets require an Authorization header. Use a native client such as
  `websocat`; the browser WebSocket API cannot supply this header. A browser UI
  should add short-lived one-use socket tickets or secure cookie authentication.
- Redis is required for posting (rate limiter), presence and live delivery;
  durable history/search/inbox reads still work if Redis is unavailable.
- One elected publisher, global event broadcasting, and per-event membership
  reads are deliberate scale limits, detailed in the design guide. Member lists
  use keyset pagination and pipeline presence lookups into one Redis round trip.
- No latency or throughput target is claimed as measured. Run the load exercises
  before choosing capacity or changing the design.

## Dependencies and reference documentation

The implementation follows the public APIs documented by
[Axum WebSockets](https://docs.rs/axum/0.8.9/axum/extract/ws/index.html),
[SQLx transactions](https://docs.rs/sqlx/0.8.6/sqlx/struct.Transaction.html), and
[redis-rs async commands](https://docs.rs/redis/0.32.7/redis/trait.AsyncCommands.html).
`Cargo.lock` records the dependency versions used for builds.
