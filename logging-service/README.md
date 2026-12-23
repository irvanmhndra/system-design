# Logging service ("Design a logging service for microservices")

*Reported in an Employment Hero senior engineer interview (2025).* A checkout fails. It went through a gateway, an order service and a payment service, on three
machines. Where is the log line that says why? This service collects the lines of all services in one place and finds them again.

It is the opposite of most systems: **almost everything is written and almost nothing is read**, nothing is ever changed, and after a week it is worthless.
Every choice below follows from that.

**In one minute:** services send logs in batches. We check them, put them in a buffer (a Redis Stream) and answer `202` at once. A job moves them
to Postgres, 1,000 at a time. The table has one partition per day, so old logs disappear by dropping a table. If the job can't keep up, we
say so (`503`) instead of filling up memory.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) ·
[architecture](#3-architecture) · [API](#4-api) · [data model](#5-data-model) ·
[deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) ·
[scaling](#8-scaling-further) · [trade-offs](#9-trade-offs) ·
[interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**
- Take structured logs over HTTP: level, message, time, trace id, any extra attributes.
- Search by service, level, time and words.
- Show one request's way through all services, by its trace id.
- Count lines per service and level.

**How well**
- **Logging may never slow down or break the service that logs.** A shop must sell even if its log system is on fire.
- An accepted line isn't lost when one of our workers crashes.
- Lines are searchable within seconds.
- Keep 7 days.

**Left out on purpose:** alerts, dashboards, signing in to search (in production this sits behind the company's sign-on).

## 2. Estimates

| | Calculation | Result |
|---|---|---:|
| Lines | 100 services × 200 a second | 20,000/s, 1.7 billion a day |
| Volume | 1.7B × ~500 bytes | ~850 GB a day, ~6 TB for 7 days |
| Inserts, one per line | | 20,000/s: too many |
| Inserts, 1,000 lines each | 20,000 ÷ 1,000 | **20/s** |
| Searches | a few engineers during a problem | under 1/s |
| Buffer for a 10-minute stop of the database | 20,000 × 600 s × ~700 bytes | 12M lines, ~8 GB |

What follows from this:
- Write in batches, never line by line.
- Deleting 1.7 billion rows a day with `DELETE` would cost as much as writing them. Whole days must go at once.
- A search without a time limit would read 6 TB. The API doesn't allow one.
- At 850 GB a day Postgres is not the final answer; see [scaling](#8-scaling-further). The design stays the same, and the parts get replaced.

## 3. Architecture

```mermaid
flowchart LR
  S1[gateway] & S2[orders] & S3[payments] -- "batches of up to 1,000" --> I[IngestController]
  I --> C["Logs::Ingest<br/>check, limit, clean"]
  C -- "202, or 429 / 503" --> S1
  C -- "XADD" --> B[("Redis Stream<br/>the buffer")]
  B -- "XREADGROUP" --> F["FlushLogsJob<br/>every 5 s"]
  F -- "one INSERT per 1,000" --> P[("Postgres log_entries<br/>one partition per day")]
  F -- "then XACK" --> B
  M["MaintainPartitionsJob<br/>every hour"] -- "create ahead, drop old" --> P
  E[Engineer] -- "search, trace, stats" --> Q[LogsController] --> P
```

The buffer separates two speeds. Services log in bursts, the database writes steadily. As long as the buffer has room, the two don't have to match.

### The life of a line

```mermaid
sequenceDiagram
  participant S as Service
  participant I as Ingest
  participant B as Redis Stream
  participant F as Flusher
  participant P as Postgres
  S->>I: POST /v1/logs, 200 lines
  I->>B: XADD, 200 times in one trip
  I-->>S: 202 accepted 200
  F->>B: XREADGROUP: give me 1,000 new ones
  B-->>F: lines, now "pending" for this flusher
  F->>P: INSERT … ON CONFLICT DO NOTHING
  F->>B: XACK and XDEL
  Note over F,B: dies before XACK? The lines stay pending,<br/>and after 60 s another flusher claims them
```

## 4. API

| Method | Path | Notes |
|---|---|---|
| POST | `/v1/logs` | `Authorization: Bearer <service key>`. JSON `{"logs": […]}`, or one JSON object per line (`application/x-ndjson`); at most 1,000 |
| GET | `/v1/logs` | `service`, `level`, `q`, `trace_id`, `since`, `until`, `cursor`, `limit`. The last hour unless you say otherwise, at most 7 days |
| GET | `/v1/traces/:trace_id` | one request across services, in order of time |
| GET | `/v1/stats?minutes=60` | lines per service and level, and how many wait in the buffer |

```
POST /v1/logs
{"logs": [{"event_id": "0d5c…", "ts": "2026-12-24T09:00:00.123456Z", "level": "error",
           "message": "payment declined", "trace_id": "a1b2", "host": "pod-3", "attributes": {"order_id": 1007}}]}

202 {"accepted": 1, "rejected": []}
```

| Answer | What the client does |
|---|---|
| `202` | forget the accepted lines. `rejected` names each bad one with a reason; sending it again won't help |
| `429 rate_limited` | keep the batch, try again next minute |
| `503 buffer_full` | keep the batch, wait longer after each try |
| `413 batch_too_large` | send smaller batches |

`202 Accepted` and not `201 Created`, because the lines aren't stored yet. `level=warn` means "warn and worse". `q` understands `"an exact phrase"` and `-without`.

## 5. Data model

[`…_create_logging_tables.rb`](db/migrate)

```mermaid
erDiagram
  services {
    bigint id PK
    string name UK
    string api_key_digest UK "SHA-256, never the key"
    int rate_limit_per_minute "lines, not requests"
  }
  log_entries {
    timestamptz ts PK "partition key: when it happened"
    bigint id PK
    uuid event_id "unique together with ts"
    timestamptz received_at "our clock"
    text service
    text level
    text message
    text trace_id
    text host
    jsonb attrs
    tsvector search "made from message by Postgres"
  }
```

There is no foreign key from a line to its service: checking it 20,000 times a second buys nothing, and removing a service shouldn't touch its logs.

`log_entries` isn't one table, but one per day:

```mermaid
flowchart TD
  L["log_entries (holds no rows itself)"] --> D1["log_entries_20261217<br/>dropped tonight"]
  L --> D2["…"]
  L --> D3["log_entries_20261224<br/>today, all writes go here"]
  L --> D4["log_entries_20261225 … 27<br/>empty, ready"]
```

| Index | Which question it answers |
|---|---|
| `(service, ts DESC)` | "orders, the last hour" |
| `(ts DESC) WHERE level IN ('error','fatal')` | "all errors"; small, because errors are few |
| `(trace_id) WHERE trace_id IS NOT NULL` | one request |
| GIN on `search` | words |
| `UNIQUE (event_id, ts)` | nothing twice |

Five indexes make writing slower, and here writing is what matters. Each must earn its place; the partial ones are cheap because they leave most rows out.

## 6. Deep dives

### 6.1 Do as little as possible while the caller waits — [`logs/ingest.rb`](app/services/logs/ingest.rb)

Check, clean, append, answer. No query for each request: which days have a partition is remembered for a minute.

One bad line doesn't spoil the others. If a batch of 500 with one invalid level were refused as a whole, the client would send it again, forever.

### 6.2 The buffer — [`log_buffer.rb`](app/services/log_buffer.rb)

A plain Redis list won't do: a worker that takes 1,000 lines out of it and then crashes takes them to the grave. A **stream with a consumer group** remembers who took what:

| Command | Meaning |
|---|---|
| `XADD` | append a line |
| `XREADGROUP … >` | give me lines that nobody has. They are now *pending* under my name |
| `XACK` | done, forget them |
| `XAUTOCLAIM` | give me what has been pending for over 60 s; its owner is probably dead |

This is a small Kafka. Several flushers can work side by side, each on different lines.

### 6.3 Nothing twice

"Insert, then acknowledge" can crash in between, and then the lines are inserted again. The other order would lose them. So delivery is **at-least-once**, and storing must be
**idempotent**: `ON CONFLICT DO NOTHING` on `(event_id, ts)`. The same protects against a client that repeats a request because the answer got lost.

Why `ts` as well? In a partitioned table every unique key has to include the partition key, since Postgres checks uniqueness inside one partition. So the **client**
must set both when the event happens. If it leaves `ts` out we use our own clock, and a repeat gets another time and is stored twice. A spec shows it.

### 6.4 One bad line that blocks everything

A line may contain the character `NUL` (`"\u0000"`): valid in JSON, impossible in a Postgres text column. This app accepted it, and then the insert failed **for all 1,000 lines of the batch**. Nothing was acknowledged,
so a minute later the batch was claimed again and failed again, forever. This is a **poison message**.

Now the text is cleaned before it enters the buffer, and so are bytes that aren't valid UTF-8. The general protection, which this app doesn't have, is a **dead letter queue**: after a few
failures, split the batch, store the good lines, and put the bad one aside for a person to look at.

### 6.5 Days as tables — [`partitions.rb`](app/services/partitions.rb)

| | `DELETE … WHERE ts < …` | `DROP TABLE log_entries_20261217` |
|---|---|---|
| Work | 1.7 billion rows and their index entries | remove some files |
| Disk | freed later, by vacuum, for reuse | freed at once |
| Effect on writing | hours of extra load | hardly any |

It helps searching too. "The last hour" only touches today's table (**partition pruning**).

The danger is a missing table: an insert for a day without a partition fails. So tables are made 3 days ahead, every hour. Lines from the future (over an hour ahead) or from a day already dropped are refused on
arrival, with a reason. A line that waits in the buffer while its day is dropped is skipped.

### 6.6 Saying no — `LogBuffer.full?`, [`rate_limit.rb`](app/services/rate_limit.rb)

If the database stops, the buffer grows. Without a limit Redis runs out of memory, and everything is lost at once. At 500,000 waiting lines ingest answers `503`, and the lines wait where they
came from, on the disks of the services' machines. That is **backpressure**: the problem travels back to where there is room.

The rate limit is per service and counts **lines**, not requests; otherwise a service with a bug that logs in a loop would fill the buffer for everybody with a few big requests.

### 6.7 Searching — [`logs/search.rb`](app/services/logs/search.rb)

- **Always within a time range.** First the partitions, then an index in them.
- **Words** use a `tsvector` that Postgres keeps up to date by itself. The `simple` configuration doesn't turn "failed" into "fail": logs are full of codes and names, and guessing at grammar does harm.
- **Pages** continue at `(ts, id)`. New lines arrive all the time, and with `OFFSET` every page would shift under you. `id` is needed because two lines can have the same time.

### 6.8 Traps in Rails — [`log_entry.rb`](app/models/log_entry.rb)

A column called `attributes` breaks ActiveRecord, so it is stored as `attrs`. With a primary key of two columns, `entry.id` returns `[ts, id]`; the column itself is `id_value`. And `schema.rb` can't describe partitions, so the
schema is kept as `structure.sql`.

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| Postgres is slow or down | services notice nothing until the buffer is full, then they get `503` |
| A flusher crashes | another takes over its lines after 60 s; nothing twice |
| Redis is down | ingest fails, and clients keep their batches |
| Redis loses its memory | **accepted lines are lost.** With its append-only file on, up to a second is lost |
| A service's clock is wrong | more than an hour ahead: refused. Slightly off: stored, in the wrong order; `received_at` shows it |
| This whole service is down | the services go on working; that is a rule for their logging library, not something we can do |

## 8. Scaling further

1. **An agent on every machine** (Fluent Bit, Vector). The app writes to a file or to standard output, and the agent sends batches and repeats them. No app waits for a log system.
2. **Kafka instead of a Redis Stream**: kept on several machines, and read by several consumers, such as storage, alerts and statistics ([`../mini-kafka`](../mini-kafka/README.md)).
3. **Another store.**

| | Good at | Costs |
|---|---|---|
| Elasticsearch, OpenSearch | any word in any field, at once | the index can be as big as the data |
| ClickHouse | counting and filtering billions of rows; compresses about 10 times | searching for words is weaker |
| Loki | very cheap: only labels are indexed, text is in object storage | slow without good labels |

4. **Hot and cold**: a week on fast disks, a year in object storage, slow to search but cheap.
5. **Sampling**: keep every error, and 1 in 100 of the successful requests, chosen by trace id so that a request is kept whole or not at all.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| `202` and a buffer | callers never wait for storage | a line shows up seconds later, and may be lost with Redis |
| At-least-once with a unique key | nothing lost in a crash, nothing twice | one more index on the busiest table |
| Partitions per day | retention for free | every unique key and query needs `ts` |
| `503` when full | a visible problem, limited | clients must be able to wait |
| Postgres | one well-known database, enough for a small company | not for 850 GB a day |

## 10. Questions to expect

**Why not write to the database directly?** It works with ten services. With a hundred, every slow moment of the database becomes a slow moment of all services.

**How do you know that logs get lost?** Compare what was accepted with what was stored, per minute, and watch the age of the oldest waiting line. A buffer that grows is the first sign.

**How does the trace id get everywhere?** The first service makes one and sends it in a header (`traceparent`, a W3C standard) with every call. Each service puts it in all its lines.

**What about passwords in logs?** Best removed before they leave the service. A second filter here can look for known patterns. Assume it misses some, and restrict who can search.

**How would you alert on errors?** A second reader of the same stream counts errors per service and minute. Not a query on the store every minute: the alert has to work when the store doesn't.

## 11. Run

Needs Postgres and Redis (database 6; tests use 9).

```bash
bin/setup --skip-server && bin/rails db:seed   # makes partitions and prints demo keys
bin/rails server                               # :8097, flushes every 5 s
bin/demo 20                                    # three pretend services, with shared trace ids
curl 'localhost:8097/v1/logs?level=error'
curl 'localhost:8097/v1/logs?q="insufficient funds"'
curl 'localhost:8097/v1/stats'
bundle exec rspec
```

To read the code, start with `logs/ingest.rb`, then `log_buffer.rb`, `flush_logs_job.rb`, `partitions.rb` and `logs/search.rb`. Every property has an example in
[`logging_spec.rb`](spec/requests/logging_spec.rb).
