# Ad click aggregation

"Design an ad click event aggregator": count millions of clicks per minute, per ad
and per minute, for dashboards that are seconds behind, and for invoices that
must be exact. Clicks arrive late, twice, or out of order, and any process can
die at any time.

The interesting parts:

- **Exactly once without distributed transactions.** The position in the log is
  stored in the same Postgres transaction as the counts it produced.
- **Fencing.** A worker that only seemed dead (it was frozen) can't commit after
  its partitions were taken over.
- **Event time and watermarks.** Clicks count in the minute they happened, not the
  minute they arrived; a window is "final" when the watermark has passed it, and
  clicks that still come are counted and marked late.
- **Two paths for the same numbers** (the lambda architecture). The stream is fast
  and nearly right; the archive is slow and right, and corrects the stream.

```mermaid
flowchart LR
  B[browsers and apps] -- "POST /v1/clicks" --> API
  subgraph API[Rails API: ingest]
    L["Lua script per partition:<br/>seen? then append"]
  end
  L --> S[("Redis Streams<br/>8 partitions<br/>by click id")]
  S --> AG["aggregators<br/>(lease per partition)"]
  S --> AR["archiver"]
  AG -- "counts + position,<br/>one transaction" --> PG[("Postgres<br/>ad_clicks: ad x minute x country")]
  AR -- "NDJSON per hour,<br/>fsync, then position" --> F[("archive files<br/>(the data lake)")]
  F --> RC["reconcile<br/>(count again, add the difference)"]
  RC --> PG
  PG --> D["GET /v1/ads/:id/clicks<br/>GET /v1/top"]
```

## Run

Needs Postgres and Redis (database `1`; keys are prefixed with the database name,
so development, tests and the demo never meet).

```bash
cd ad-clicks
bin/setup --skip-server
bin/rails db:seed          # prints an API key for the advertiser Acme
bin/rails server           # :8111
bin/aggregator             # in another terminal: counts the clicks
bin/archiver               # and another: keeps every click
bundle exec rspec          # ROUNDS=50 for more random trouble
ruby script/demo.rb        # everything under load, while parts of it are killed
```

`/docs` shows the API (development only). Try it:

```bash
curl -s localhost:8111/v1/clicks -H 'Content-Type: application/json' -d '{"clicks":[
  {"click_id":"6f1c1e8a-3b52-4c1e-9c39-0b8f5d1e2a77","ad_id":1,"occurred_at":"2026-12-23T12:00:05Z","country":"ID"}]}'
# {"accepted":1,"duplicates":0,"retry_later":0,"results":[{"click_id":"6f1c…","status":"accepted"}]}
# the same again: "status":"duplicate". Sending again is always safe.

curl -s "localhost:8111/v1/ads/1/clicks?from=2026-12-23T12:00:00Z&to=2026-12-23T12:05:00Z" -H "Authorization: Bearer $KEY"
curl -s "localhost:8111/v1/top?seconds=300" -H "Authorization: Bearer $KEY"
curl -s localhost:8111/v1/pipeline -H "Authorization: Bearer $KEY"     # who owns which partition, how far behind

bin/rails 'clicks:reconcile[2026-12-23T12:00Z,2026-12-23T13:00Z]'     # FIX=1 corrects what differs
```

## Ingest: do as little as possible

`POST /v1/clicks` is the only path that sees every click, so it does three things
and nothing else: check the click, remember its id, append it to the log. It
never touches Postgres (the list of ads is kept in memory and refreshed every 5
seconds).

- **The client makes the click id** (a UUID) and sends the same id on every retry.
  Without that, a timeout leaves the client two bad choices: send again and maybe
  count twice, or don't and maybe lose the click.
- **"Seen it?" and "append it" are one step**, a Lua script. Two retries arriving at
  the same moment would otherwise both see "not yet" and both append.
- **The partition comes from the click id**, not the ad. A retry lands in the same
  partition as the first try (so the "seen" key and the log entry are together,
  `{p3}` keeps them on one Redis Cluster node), and a suddenly popular ad is
  spread over every partition instead of overloading one.
- **Event time from the client is not trusted blindly.** A click from the future
  becomes "now": otherwise one phone with a wrong clock moves the watermark ahead
  and makes everybody else's clicks late. Clicks older than 7 days are refused.
- **Backpressure.** A partition with 200,000 unhandled clicks takes nothing and
  answers `retry_later` (with `Retry-After`) instead of eating Redis's memory. The
  ids of refused clicks aren't remembered, so the retry is accepted. The stream
  is trimmed only past what the aggregators *and* the archiver have handled, so
  a dead archiver stops ingest after a while too: losing the archive would mean
  the counts can't be checked any more.
- **Redis down means 503 with `Retry-After`**: nothing was taken, the client still
  has its clicks.

Each click gets its own answer: `accepted`, `duplicate`, `retry_later`, `invalid`,
`unknown_ad`, `too_old`. A batch of 500 is never all-or-nothing.

The ids are remembered for 24 hours (`DEDUP_SECONDS`). A retry after that is
counted twice by the stream; the archive path finds and corrects it (below).

## Aggregating exactly once

Every partition is read by one aggregator at a time. It reads up to 1,000
clicks, adds them up in memory (thousands of clicks of a popular ad become one
row update), and commits one transaction:

```sql
UPDATE checkpoints SET position = <last id>, watermark_ms = ..., lease_until = now() + 5 s
WHERE consumer = 'aggregator' AND partition = 3 AND owner = <me> AND position = <where I started>;
INSERT INTO ad_clicks ... ON CONFLICT DO UPDATE SET clicks = ad_clicks.clicks + EXCLUDED.clicks;
```

```mermaid
sequenceDiagram
  participant A as aggregator A
  participant R as Redis stream p3
  participant P as Postgres
  participant B as aggregator B
  A->>P: claim p3 (lease 5 s) → position 1700-0
  A->>R: XREAD after 1700-0
  R-->>A: 1,000 clicks
  Note over A: frozen (GC pause, SIGSTOP, swap)…
  B->>P: claim p3: lease ran out → owner = B, position 1700-0
  B->>R: XREAD after 1700-0
  B->>P: counts + position 2700-0 (owner = B) ✓
  Note over A: …wakes up
  A->>P: counts + position (owner = A AND position = 1700-0)
  P-->>A: 0 rows → Fenced: rollback, the batch is thrown away
```

- **Crash anywhere, count once.** Before the commit, nothing happened: the next
  owner reads the same clicks again. After the commit, the position says they're
  done. Reading twice is fine; committing twice is impossible. (Kafka's
  "exactly once" is the same idea: offsets in the same transaction as the output.)
- **Leases, not locks.** A dead worker can't release anything, so ownership runs
  out by itself after 5 seconds and another worker takes the partition. Each
  commit renews the lease; an idle partition renews it every 0.5 s.
- **Fencing** is the `owner = me AND position = where I started` in the update. A
  zombie's commit matches nothing and is rolled back with everything it wrote.
  Checking the owner alone isn't enough when a worker loses a partition and gets
  it back; the position makes the update a compare-and-set.
- **No deadlocks.** Eight partitions add to the same hot rows at once. Every
  statement locks its rows in the same order (`ORDER BY ad, start, country`), so
  two of them can never wait for each other in a circle.

## Time: windows, watermarks and late clicks

Clicks are counted in the 1-minute window in which they *happened*. They don't
arrive in that order: a phone was offline, a retry came later, a partition was
behind. So when is 12:00–12:01 done?

- The **watermark** of a partition is "the newest click it has seen, minus 15
  seconds" (`LATENESS_SECONDS`): the guess that nothing older than that will still
  come. A partition without traffic follows the clock instead, or it would hold
  everything back forever.
- A window is **final** when it ends before the lowest watermark of all partitions
  (`final_until` in every report). A partition without a worker therefore stops
  windows from becoming final: the right thing, because its clicks aren't counted.
- A click for a window that was already final is still counted, in `clicks` and in
  `late_clicks`, so a dashboard can show that a final number changed and by how much.
  "Late" is judged by the watermark *already committed*, not the one the current
  batch moves: a newer click in the same batch doesn't make an older one late.

The trade-off is the lateness: 15 seconds means dashboards are 15 seconds behind
and few clicks are late; 2 seconds means fresher numbers and more late clicks.

## The archive, and counting again

The archiver copies every click to files, one per partition and hour
(`storage/archive/<db>/2026-12-23/12/p3.ndjson`), the stand-in for S3 + Parquet.
It writes, fsyncs, then moves its position. **At least once**: a crash between
writing and moving writes the same lines again; a crash in the middle of a line
leaves half a line, and the next write starts on a new line so that readers can
skip it.

`clicks:reconcile` counts again from the files and compares:

1. Under an advisory lock (two at once would add the same difference twice).
2. In one `REPEATABLE READ` transaction: the aggregator counts *and* positions. They
   were committed together, so this snapshot fits, without stopping anything.
3. If the archiver is behind the aggregators, stop (`ArchiveBehind`): it can't
   check what it doesn't have.
4. Read the files: skip lines beyond each partition's snapshot position (the
   stream hasn't counted those yet), keep the first copy of each click id
   (duplicates from crashes *and* late retries), add up per window.
5. **Add the difference**, don't set the number. The aggregators kept counting
   new clicks meanwhile; setting would erase those.

The stream trims what both the aggregator and the archiver have handled.

## The demo

`ruby script/demo.rb` uses its own database (`ad_clicks_demo`, reset each run),
10-second windows, a 2-second lease and a 6-second dedup window, and 12 clients
that send batches of 50 for 24 seconds. 40% of the clicks are for one ad; 3% are
20–40 seconds late; 2% are sent again after 8 seconds (after their ids are
forgotten). Meanwhile:

| t | what happens | what must hold |
|---|---|---|
| 4 s | `kill -9` aggregator A | its partitions are taken over within the lease |
| 8 s | `SIGSTOP` aggregator B | aggregator C takes its partitions |
| 12 s | `SIGCONT` B | B's commits are fenced ("fenced: partition …" in its log) |
| 15 s, 18 s | `kill -9` the archiver, start it again | it writes some lines twice; nothing is lost |
| 20 s | `kill -9` the API, start it again | clients resend the same batches; answers that were lost come back as `duplicate` |

Then it waits until every window is final, and checks: the stream's counts are
exactly the unique clicks plus the retries that came after the dedup window, and
after reconciling every ad is exact. A run on an M-series laptop:

```
 24.0s  load stopped: 335850 clicks sent (13977/s), 331679 unique accepted, 24 batches resent after errors, p50 36 ms, p99 61 ms
 30.3s  every window is final
 30.5s  stream counts: 335850, truth 331679, over by 4171, 12527 counted as late
 30.5s  retries accepted after their ids were forgotten: 4171
 32.0s  reconcile from the archive: 228 rows differ by 4171 clicks, corrected
 32.0s  after reconciling: 331679 counted, truth 331679, every ad exact
 32.0s  aggregator B was fenced on partitions 2, 5, 6, 7

OK: exactly once, except retries after the dedup window; the batch path fixed those.
```

## What the tests break on purpose

Besides request specs (every response validated against `docs/openapi.yaml`) and
the cases above, `spec/services/random_spec.rb` mixes everything in random order
(late clicks, retries, workers crashing mid-commit, zombies waking up, archivers
writing twice) and requires the counts to equal the accepted clicks exactly.
Each of these changes makes at least one spec fail: no fencing, the position
committed outside the counts' transaction, no idle watermark, dedup without `NX`,
no clock clamp, no backlog limit, no row order (deadlock), trimming past the
archiver, no snapshot isolation in reconcile, ignoring the snapshot position, no
dedup when recounting, setting instead of adding the correction, no lock,
no newline after half a line, late judged by the batch's own watermark, and both
tenant checks.

## At real scale

| here | at a billion clicks a day |
|---|---|
| Redis Streams, 8 partitions | Kafka, a few hundred partitions; same keys, same offsets-in-the-sink idea |
| Ruby aggregators with leases in Postgres | Flink or Kafka Streams: checkpoints, watermarks and late data built in |
| Postgres `ad_clicks` | ClickHouse, Druid or Pinot, rolled up to hours and days after a while |
| NDJSON files per hour | Parquet on S3, partitioned by hour; reconcile with Spark nightly |
| dedup keys in Redis for 24 h | the same, or a Bloom filter per hour to save memory (false positives drop real clicks: count them) |
| `/v1/pipeline` for any advertiser | an internal endpoint: it names the workers' hosts |
| one region | ingest in every region, events shipped to one place; or aggregate per region and add up |

Also out of scope: click fraud (bots, click farms: usually its own pipeline that
marks clicks invalid after the fact, which is one more reason the numbers must be
correctable), billing, and impressions (the same pipeline, 100 times the volume).
