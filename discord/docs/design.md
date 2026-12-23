# Design Discord's text messaging backend

**In one minute:** posting a message is one PostgreSQL transaction that locks the
channel, takes the next number, and saves the message together with a note "still to
be announced" (the outbox). A worker announces it through Redis to every server, and
those push it to the open WebSockets. Live delivery may lose or repeat messages; the
numbers let a client notice a gap and fetch the missing part from history.

Contents: [requirements](#1-requirements-and-consistency) ·
[estimates](#2-estimate-before-choosing-infrastructure) ·
[architecture](#3-current-architecture) · [data model](#4-data-model-and-access-patterns) ·
[writing](#5-write-path-and-concurrency) · [outbox](#6-outbox-what-is-and-isnt-guaranteed) ·
[reconnecting](#7-reconnect-gaps-and-backpressure) ·
[presence and mentions](#8-presence-typing-unread-and-notifications) · [search](#9-search) ·
[failures](#10-failure-matrix) · [scaling](#11-evolution-to-a-larger-system) ·
[trade-offs](#12-trade-offs) · [questions](#13-questions-to-expect) ·
[exercises](#14-exercises). The endpoints are in [api.md](api.md).

## 1. Requirements and consistency

Users create guilds, manage roles, create channels, post text, read history and
search it. Online members receive live events. Offline members can catch up and
see explicit mentions. Connections report presence and typing. Viewers cannot
post, and nonmembers cannot read or subscribe to a guild's channels.

An accepted post must survive process restart. Within a channel, committed
messages have a canonical, increasing sequence. Retrying the same logical post
must not create a duplicate. Live delivery is best effort, with recovery from
durable history. Presence and typing may be stale and may be lost entirely.

Targets for a future load test: p99 message acceptance below 200 ms within one
region; live delivery within one second when dependencies are healthy. These are
design goals, not benchmark results from this repository.

## 2. Estimate before choosing infrastructure

Illustrative workload, not reported Discord usage:

- 10 million daily users × 50 messages = 500 million messages/day, about 5,800/s
  average; a 5× peak is approximately 29,000/s.
- At 500 bytes of message data, raw writes are 250 GB/day, before indexes,
  replication, tuple overhead or backups; about 91 TB/year raw.
- Two million concurrent connections × an assumed 32 KiB connection footprint
  is about 61 GiB across the gateway fleet. Measure actual buffers and TLS overhead.
- A 20-second heartbeat at that concurrency means about 100,000 heartbeats/s.
- A channel with 100,000 connected readers turns one 1 KiB message into roughly
  100 MB of aggregate client egress. Fan-out, not just write QPS, sets capacity.

The implementation is not provisioned for these numbers. They explain why its
global publisher and global event topic must eventually be partitioned.

## 3. Current architecture

```mermaid
flowchart TB
    C[Native clients] -->|HTTP writes / history| A[Axum API + gateway]
    C <-->|WebSocket| A
    D[Other clients] <-->|WebSocket| B[Second Axum gateway]
    A -->|one transaction| P[(PostgreSQL: messages / outbox / inbox)]
    B -->|history / permissions| P
    W[Elected outbox publisher] -->|read / delete after publish| P
    W -->|PUBLISH| R[(Redis)]
    R -->|Pub/Sub| A
    R -->|Pub/Sub| B
    A -->|TTL presence / rate limit| R
    B -->|TTL presence / rate limit| R
```

Each process runs the API, a Redis subscriber and an outbox publisher candidate.
The publisher uses `pg_try_advisory_xact_lock(8099,1)` to elect one candidate per
batch. It publishes up to 100 rows and deletes them in one PostgreSQL transaction.
There is no separate broker deployment or coordinator to operate in the demo.

## 4. Data model and access patterns

```mermaid
erDiagram
  users ||--o{ members : "belongs to guilds"
  guilds ||--o{ members : has
  guilds ||--o{ channels : has
  channels ||--o{ messages : holds
  users ||--o{ messages : writes
  channels ||--o{ read_cursors : "read up to"
  users ||--o{ read_cursors : has
  messages ||--o{ notifications : mentions
  users ||--o{ notifications : receives
  users {
    uuid id PK
    text handle UK
    text token_hash UK
  }
  guilds {
    uuid id PK
    text name
    uuid owner_id FK
  }
  members {
    uuid guild_id PK
    uuid user_id PK
    text role "admin, member, viewer"
  }
  channels {
    uuid id PK
    uuid guild_id FK
    text name
    bigint last_seq "the channel's counter"
  }
  messages {
    uuid channel_id PK
    bigint seq PK "1, 2, 3 … in this channel"
    uuid author_id FK
    uuid client_nonce "unique with channel and author"
    text body
    tsvector search_document
  }
  read_cursors {
    uuid channel_id PK
    uuid user_id PK
    bigint last_read_seq
  }
  notifications {
    bigint id PK
    uuid user_id FK
    uuid channel_id FK
    bigint message_seq FK
    timestamptz read_at
  }
  outbox {
    bigint id PK
    jsonb payload "deleted once published"
  }
```

| Table / Redis key | Key or index | Purpose |
|---|---|---|
| users | UUID PK; unique handle; unique token hash | Authentication and mention resolution |
| guilds | UUID PK; owner FK | Group ownership |
| members | `(guild_id,user_id)` PK; `(user_id,guild_id)` index | Permissions and guild listing |
| channels | UUID PK; unique `(guild_id,name)` | Guild channels and channel sequence counter |
| messages | `(channel_id,seq)` PK | Ordered channel history, forward/backward range scans |
| messages | unique `(channel_id,author_id,client_nonce)` | Retry idempotency |
| messages | GIN generated search vector | Full-text channel search |
| read_cursors | `(channel_id,user_id)` PK | Highest read sequence, never moves backward |
| notifications | unique recipient/channel/sequence; user/id indexes | Durable, deduplicated mention inbox |
| outbox | monotonically allocated bigint ID | Work waiting to be published |
| `discord:presence:<user>` | sorted set: session UUID → heartbeat seconds | Multi-session presence, 90s key expiry |
| `discord:rate:<user>` | counter with 60s expiry | 60 new messages/user/minute |
| `discord:events` | Pub/Sub topic | Non-durable live notifications |

All bigint identifiers, sequences and unread counts are JSON strings so JavaScript
clients can use `BigInt` without precision loss. UUIDs identify users, guilds,
channels and client requests; UUID order is not used as message order.

### Why a number per channel?

| Order by | Problem |
|---|---|
| Time | two servers' clocks differ, and two messages can have the same time |
| One global counter | every channel in the world waits for the same lock |
| Snowflake ids | sortable, but 1007 after 1003 doesn't tell you whether 1005 is missing |
| **1, 2, 3 … per channel** (used here) | each channel has one writer at a time |

The last one buys three things: an order everybody agrees on, a way to *see* a gap
(41, 42, 44), and unread counts by subtraction. The real Discord uses Snowflake ids and
accepts less exact unread counts, because its largest channels can't take a lock per post.

## 5. Write path and concurrency

```mermaid
sequenceDiagram
  participant A as Alice
  participant S as Server 1
  participant P as PostgreSQL
  participant W as Outbox publisher
  participant R as Redis
  participant G as Server 2
  participant B as Bob
  A->>S: POST message, client_nonce
  S->>P: BEGIN, check role, lock the channel
  S->>P: last_seq = 42, insert message 42, mentions, outbox
  S->>P: COMMIT
  S-->>A: 201 seq 42
  W->>P: oldest outbox rows
  W->>R: PUBLISH message 42
  R-->>S: message 42
  R-->>G: message 42
  G-->>B: WebSocket: message.created 42
  W->>P: delete the outbox row, COMMIT
```

Alice's answer doesn't wait for Bob's delivery. Everything after her `201` can fail and be
repeated without losing the message.

1. Hash the bearer token and find the user.
2. Begin a transaction; lock the member row `FOR SHARE`, checking post permission.
3. Lock the channel row `FOR UPDATE`.
4. Look up the nonce. If it exists with the same body, return the original message.
   If the body differs, return 409. Retrying an accepted message consumes no new
   sequence or rate-limit quota.
5. Increment an atomic Redis rate counter; reject requests above 60/minute.
6. Increment the channel sequence, insert the message, insert eligible mention
   notifications, and insert the outbox event.
7. Commit before returning 201. Return 200 for an idempotent replay.

The channel row lock serializes allocation and commit order for that channel.
Rollback restores the counter, so this version has no sequence holes from failed
posts. Messages are immutable; therefore subtracting read cursor from last
sequence gives an exact message count, including the reader's own messages.

Role changes need an exclusive lock on the same member row. A post already
authorized under a shared lock can finish first; later posts see the new role.
This provides a useful, explainable boundary for concurrent removal.

The Redis counter is outside the database transaction. A later database failure
can consume rate quota without accepting a message. This is acceptable abuse
control, not transactional billing. Redis failure rejects new writes with 503.

## 6. Outbox: what is and isn't guaranteed

PostgreSQL atomically saves the message and the work needed to publish it. A
process dying after commit leaves the outbox row for another publisher. A publish
failure leaves the batch for retry. A crash after Redis accepts a publish but
before the PostgreSQL delete commits repeats the event on retry.

Therefore delivery is **not exactly once**. The stable event identity is
`(channel_id, message.seq)`. Clients deduplicate and apply messages by sequence.
After a batch retry they may see `1,2,1,2,3`; they must not append duplicates.

The elected publisher preserves per-channel order for a successful batch stream.
Simply adding `FOR UPDATE SKIP LOCKED` with many workers could let worker B
publish sequence 2 before worker A publishes sequence 1. To parallelize safely,
assign whole channels to publisher shards, each with its own ordering boundary.

Redis can accept a publish with zero subscribers. Pub/Sub is not a durable
delivery acknowledgement and does not prove that any client saw the message.
Offline recovery always reads PostgreSQL; outbox retries alone cannot solve it.

## 7. Reconnect, gaps and backpressure

```mermaid
sequenceDiagram
  participant B as Bob's client, has seen up to 40
  participant G as Server
  participant P as PostgreSQL
  Note over B: the train leaves the tunnel
  B->>G: open the WebSocket
  G->>G: start buffering live events
  G->>P: last_seq of the channel
  G-->>B: ready, last_seq 42
  G-->>B: message 43 (live, kept aside)
  B->>G: GET messages?after=40
  G-->>B: 41, 42, 43
  Note over B: show 41, 42, 43 once,<br/>43 came both ways
```

The order of the first two steps matters. Reading `last_seq` first and subscribing after
would lose a message posted between the two, and nobody would notice.

Subscribe to the gateway's bounded event buffer before reading the current
`last_seq`. Send that high-water mark in `ready`. The client buffers live messages
while fetching `?after=<last_contiguous_seq>` from durable history, then merges
and deduplicates both sources. Continue forward pages until caught up. Never
advance the contiguous cursor past a missing sequence.

Each heartbeat also includes `last_seq`. This detects a lost final event even
when no later message arrives to expose a gap. A Redis subscription disconnect
broadcasts `resync_required` and closes sockets. Buffer overflow does the same.
Any ordinary transport failure also requires reconnect and catch-up.

The process queue stores at most 512 events and socket writes time out after
five seconds. These controls bound one source of buffering, but they are not a
global connection admission limit or a complete protection against slow clients.

At scale, route only subscribed channels to a gateway, maintain per-channel local
subscriber sets, multiplex channels over one client connection, and bound buffers
by bytes as well as event count. A hot unrelated channel should not evict every
client's queue as it can with the demo's global broadcast stream.

## 8. Presence, typing, unread and notifications

Each socket adds its own session UUID to a user-specific sorted set. A pong
refreshes that session's timestamp. Membership reads count only entries from the
last 60 seconds. Abrupt process death therefore becomes offline after about a
minute; the whole key also expires after 90 seconds without refresh. Closing one
device removes only that device. The gateway pings every 20 seconds and disconnects
sessions that have not ponged for more than 50 seconds at the next heartbeat.

Typing events are ephemeral, emitted at most once every three seconds per socket,
and should disappear from the UI after five seconds. Viewer roles cannot type.
They are neither saved nor replayed. Multiple sockets can exceed this per-socket
typing rate, a reason to move quotas to shared per-user state for public use.

Read cursors use `GREATEST(existing, incoming)` to tolerate out-of-order device
acks. An ack beyond committed history is rejected. Reading history does not
implicitly acknowledge it; the client must report what it actually displayed.

Explicit @mentions create inbox entries only for current guild members, excluding
the author. Up to 20 distinct handles are allowed. Unknown handles are ignored.
The inbox joins current membership so revoked users cannot read old previews.
Marking an inbox item read and acknowledging channel history are independent.
Inboxes are polled via HTTP in this version; there is no mobile-push provider.

## 9. Search

PostgreSQL maintains a generated `to_tsvector('simple', body)` column and a GIN
index. `plainto_tsquery` parses user text as plain search terms; all values are
bound SQL parameters. Results are ordered by descending channel sequence and
support the same keyset pagination idea as history. This is token matching, not
substring or fuzzy search. The `simple` dictionary does not stem English words.

When write volume or retention makes the GIN index expensive, project message
events into a separate search system. Indexing becomes eventually consistent;
permission checks must still happen before returning results. The index is a
projection, never the source of truth.

## 10. Failure matrix

| Failure | Behavior / recovery |
|---|---|
| Response lost after commit | Retry with the same nonce; original message returned |
| Outbox insertion fails | Message, mentions and sequence roll back together |
| Publisher stops | Pending rows accumulate; next worker publishes them |
| Crash after publish, before delete | Duplicate events; client deduplication |
| Redis unavailable | New writes/presence/health fail; history/search/inbox remain available if PostgreSQL is healthy |
| Redis subscriber disconnects | Existing sockets are asked to resync and close; subscriber retries |
| Client disconnected while posting continues | Forward history query catches up |
| Slow client or gateway queue overflow | Write timeout / resync; no unbounded application queue |
| Membership revoked | Future HTTP reads denied; live events recheck access; idle socket closes at heartbeat |
| PostgreSQL unavailable | Durable operations fail; no false successful acceptance |
| Process dies without disconnect cleanup | Presence ages out; outbox remains durable |
| Graceful shutdown (Ctrl-C or SIGTERM) | Stop accepting HTTP connections, send socket resync hints, release sessions; pending outbox work remains in PostgreSQL |

Permission checks cannot retract bytes already sent before a revocation. An
event authorized just before a concurrent revoke may already be in flight.

## 11. Evolution to a larger system

1. Measure SQL latency, pool wait, message acceptance p95/p99, active sockets,
   outbox count/oldest age, publish failures, gateway lag and Redis latency.
   Current code exposes `/metrics` in Prometheus text format: aggregate HTTP
   latency buckets, requests/server errors, message acceptance/replays, active
   sockets, resyncs, publish attempts/failures, subscriber reconnects and outbox
   backlog/oldest age. Counters are process-local; outbox gauges are shared and
   should not be summed across replicas. Latency includes HTTP handling and
   socket handshakes, not socket lifetimes. Database availability is reported
   separately if the bounded backlog query fails. There are no user/channel
   labels. SQL/Redis-specific timing, dashboards and alerts remain exercises.
2. Split API, gateway and publisher into separately deployed processes. Keep one
   codebase first; do not introduce a service boundary without a scaling reason.
3. Hash `channel_id` to a message shard and sequencing owner. Preserve one writer
   per channel; redistribute whole channels when shards are rebalanced.
4. Partition outbox publishers by the same channel hash. Use a durable log such
   as Kafka when replay, independent consumers and higher throughput justify it.
5. Separate message storage from guild metadata. Add message retention/time
   partitions while preserving `(channel_id,seq)` pagination. Sequence-minus-read
   counts need redesign if messages can be deleted or retained selectively.
6. Route only relevant events to each gateway. Use hierarchical fan-out for very
   large channels; prioritize durable messages over disposable typing signals.
7. Project mentions into push jobs with recipient preferences, device tokens,
   provider backoff, deduplication, delivery records and dead-letter handling.
8. Add object storage and signed uploads for attachments, asynchronous scanning,
   CDN delivery and separate quotas. Do not put blobs into the message table.
9. For multiple regions, assign a home region per channel. Route writes there;
   replicate reads asynchronously. Region failover needs fencing to prevent two
   sequencers from accepting divergent histories. Global strict ordering has a
   latency cost; merely adding geo replicas does not solve it.

## 12. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| Lock the channel for each post | exact order, no duplicates, no gaps | one channel takes one post at a time; the rate check in Redis also happens under this lock |
| Outbox and publisher | no message is saved but never announced | up to 100 ms of delay, and possible repeats |
| Redis Pub/Sub | simple and fast | no memory: whoever is away gets nothing, so history has to fill in |
| Every server gets every event | no routing to manage | traffic grows with servers × messages |
| Permissions checked for each event | a removed member stops seeing messages at once | a query for every socket and message |
| Text can't be changed | unread = `last_seq - last_read_seq` | editing and deleting need a new design |

The [load result](local-load-result.json) shows the first row: 8 writers in one channel had
about 1,070 messages a second accepted, and in a channel each about 2,260 (one short run
on a laptop, debug build).

## 13. Questions to expect

**Why not send the message straight to Redis after saving it?** The server can die between the
two. The message is then in the history, but nobody online sees it until something else makes
them look. The outbox closes that hole.

**Why not just poll?** Two million clients asking every second is two million requests a second,
nearly all answered with "nothing new". And messages would still be half a second late.

**Is a message delivered exactly once?** No, and no network can promise it. It is *stored* once, thanks to the
nonce; it may be *delivered* more than once; and it is *shown* once, because the client recognises `(channel, seq)`.

**How do two servers show the same person as online?** Presence is in Redis, not in a server's memory: one entry per
connection with the time of its last sign of life. The person is online while any entry is fresh.

**A channel has 100,000 people online. What breaks?** Sending: one message becomes 100,000 writes to sockets, and
as many permission checks. Remember roles per server for a few seconds, group sockets by channel, and send
through a second layer of servers. Typing signals are dropped first.

**Which message was the last one read on my other phone?** Reading positions are on the server and only move
forward (`GREATEST`), so a slow phone can't mark messages unread again.

## 14. Exercises

- Start a second gateway on port 8100 using the same URLs. Connect through it
  and send through port 8099. Explain why load-balancer stickiness isn't needed
  for HTTP writes, but an established socket stays on one gateway.
- Send 100 concurrent posts to one channel, then to 100 channels. Compare lock
  wait and throughput. Raise the test rate limit deliberately rather than
  accidentally benchmarking rejection responses.
- Stop Redis after a successful post. Which endpoints still work? Restart it,
  reconnect and compare the recovered sequence with PostgreSQL history.
- Kill a publisher between publish and commit. Explain why a duplicate is safer
  than silently losing the event, and why the HTTP nonce is a different concern.
- Introduce message deletion. Redesign unread counts, gap detection and replay
  so a deleted sequence is distinguishable from a missing delivery.
- Add channel-specific permission overrides. Identify every read projection
  (search, mentions, live events) that must enforce the new rules.
- Add email/mobile notifications. Choose an at-least-once delivery boundary and
  a stable idempotency key for each provider request.

The strongest interview answer connects every extra component to a concrete
load, failure mode or consistency requirement.
