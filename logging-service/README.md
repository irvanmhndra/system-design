# Logging service ("Design a logging service for a microservice system")

*Reported in an Employment Hero senior engineer interview (2025).* Many
services send lots of log lines; engineers search them while debugging.
Writes dwarf reads, the data is append-only, and old data is worthless:
every design choice follows from that.

## 1. Requirements
- Services ship structured logs (level, message, trace id, attributes) over HTTP.
- Search by service, level, time range and text. Follow one request across
  services by `trace_id`. Error counts per service.
- Ingest must stay fast and available even when storage is slow. Keep 7 days.

## 2. Estimates
100 services × 200 lines/s = 20k lines/s ≈ 1.7B/day × ~500 B ≈ **850 GB/day**.
That means batched writes (never one INSERT per line), time partitioning,
retention that doesn't DELETE row by row, and bounded queries.

## 3. API

| Method | Path | Notes |
|---|---|---|
| POST | `/v1/logs` | `Authorization: Bearer <service key>`; `{"logs": [...]}` or NDJSON; ≤1,000 entries → `202 {accepted, rejected: [{index, reason}]}` · `429` rate limited · `503 buffer_full` |
| GET | `/v1/logs?service=&level=&q=&trace_id=&since=&until=&cursor=` | default last hour, max 7 days; `level=warn` means warn and worse; `q` is full text (`"exact phrase"`, `-exclude`) |
| GET | `/v1/traces/:trace_id` | one request across services, in time order |
| GET | `/v1/stats?minutes=60` | count per service × level, plus buffer backlog |

Entry: `{event_id, ts, level, message, trace_id?, host?, attributes?}`.

## 4. Architecture

```text
services ──HTTP batch──▶ ingest (validate, rate limit, 202) ──XADD──▶ Redis Stream (buffer)
                                                                        │ consumer group
                                                       FlushLogsJob ◀───┘ XREADGROUP / XACK / XAUTOCLAIM
                                                            │ 1 INSERT per 1,000 rows
                                                            ▼
                                     Postgres log_entries PARTITION BY RANGE (ts), one table per day
                                                            ▲
                                         search API (time-bounded, GIN full text, keyset pages)
```

## 5. Deep dives (read in this order)

| Topic | File | The idea |
|---|---|---|
| Ingest | [`app/services/logs/ingest.rb`](app/services/logs/ingest.rb) | Validate each entry; one bad entry never fails the batch. Append to the buffer and answer `202` — storage speed never slows callers. |
| The buffer = a small Kafka | [`app/services/log_buffer.rb`](app/services/log_buffer.rb) | Redis Stream + consumer group: entries are pending until **acked**; a crashed flusher's entries are **claimed** by another (`XAUTOCLAIM`). At-least-once delivery. |
| De-duplication | migration + `Logs::Ingest` | `UNIQUE (event_id, ts)` + `ON CONFLICT DO NOTHING`. A partitioned table's unique keys must include the partition key, so **clients set `event_id` and `ts` when the event happens**; a retry then carries identical values (a spec shows what goes wrong without `ts`). |
| Batching | [`app/jobs/flush_logs_job.rb`](app/jobs/flush_logs_job.rb) | One multi-row INSERT per 1,000 entries, every 5 s. |
| Partitions and retention | [`app/services/partitions.rb`](app/services/partitions.rb) | One table per day, created ahead of time. Retention = `DROP TABLE` (instant, frees disk) instead of a `DELETE` of 1.7B rows. Queries with a time range touch only the relevant days (partition pruning). |
| Backpressure | `LogBuffer.full?` → `503` | When flushers fall behind, refuse new work; clients keep their batch and retry. This beats silently running out of memory. |
| Rate limiting | [`app/services/rate_limit.rb`](app/services/rate_limit.rb) | Per service, counted in **entries**: one noisy service can't starve the rest. |
| Search | [`app/services/logs/search.rb`](app/services/logs/search.rb) | Always time-bounded (default 1 h, max 7 d); `(service, ts)` index, partial index for errors, GIN index on a generated `tsvector`; keyset cursor on `(ts, id)`. |
| Rails gotchas met here | [`app/models/log_entry.rb`](app/models/log_entry.rb) | A column named `attributes` clashes with ActiveRecord (stored as `attrs`). With a composite primary key, `entry.id` returns `[ts, id]`; the column is `id_value`. The schema is `structure.sql`, because `schema.rb` can't express partitions. |

## 6. At real scale (say these out loud)
- **Agents** (Fluent Bit, Vector) on each host tail files and batch-ship, so
  apps never block on logging.
- **Kafka** instead of a Redis Stream: a durable, replayable buffer that
  several consumers can read (storage, alerting, metrics).
- **Storage:** Elasticsearch/OpenSearch (full text) or ClickHouse/Loki (cheap,
  columnar, label-indexed). Hot 7 days on SSD, older data in S3 (cold, cheap,
  queried rarely).
- **Sampling:** keep every error, sample debug/info at high volume.
- **Correlation:** trace ids from OpenTelemetry, like `../../gojek` (ADR 0012).
- **Alerting:** a consumer that counts errors per service per minute.

## Run

```bash
bin/rails db:prepare db:seed      # creates partitions; prints demo API keys
bin/rails server                  # :8097 (Solid Queue flushes every 5 s)
bin/demo 20                       # 3 fake microservices ship logs with shared trace ids
curl 'localhost:8097/v1/logs?level=error'
curl 'localhost:8097/v1/stats'
bundle exec rspec
```
