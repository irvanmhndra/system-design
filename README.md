# System design — runnable

Classic system-design interview questions, built as small apps you can **read and run**. Most are Ruby (Rails or plain), one is Rust. Each has a document that explains it, checked against the code.

## How each document is laid out

They all have the same sections, in the order in which you would talk in an interview:

| | Section | Answers |
|---|---|---|
| 1 | Requirements | what must it do, how well, and what is left out on purpose |
| 2 | Estimates | how much of everything, and *what follows from that* |
| 3 | Architecture | the parts, and one request on its way through them |
| 4 | API | what clients call, and what each error means for them |
| 5 | Data model | tables or files, and which question each index answers |
| 6 | Deep dives | the hard parts, one by one, with the bugs we made ourselves |
| 7 | When something breaks | each part, and what users notice |
| 8 | Scaling further | what a real one does differently |
| 9 | Trade-offs | what each choice gives, and what it costs |
| 10 | Questions to expect | with short answers |
| 11 | Run | and in which order to read the code |

In a hurry: "In one minute" at the top, then 3, 7 and 9.

## Where to start

1. **Basics**: url-shortener (cache, index), ids (a number without asking anybody), rate-limiter (counting together), hotel-reservation (never sell twice), twitter (work when writing or when reading?).
2. **Queues and failures**: notifications, logging-service, metrics, payments, ad-clicks. What to do when nobody knows whether it worked.
3. **Many people, one thing**: leaderboard, ticketmaster, docs-collab, jira, discord, order-book.
4. **Places and files**: nearby, drive, object-storage, web-crawler, autocomplete, youtube, netflix.
5. **What databases are made of**: kv-store, mini-kafka, raft, transactions. Then rides, which uses a bit of everything.

The same idea in several apps:

| Idea | Where |
|---|---|
| Send twice, happen once | hotel-reservation, payments, leaderboard, order-book, mini-kafka, raft, rides |
| Leases, and workers that come back from the dead | ids, notifications, web-crawler, youtube, ad-clicks, rides |
| A database rule as the last word | hotel-reservation, ticketmaster, nearby, payments, jira |
| Outbox: write it down with the change, send it later | jira, payments, discord |
| Go on without Redis, or fill it again | url-shortener, rate-limiter, nearby, leaderboard |
| A log is the truth, the rest can be rebuilt | metrics, order-book, mini-kafka, raft, transactions, rides |
| Copies: a leader or none, or no copies at all | raft and mini-kafka, against kv-store, against object-storage |

## The apps

| App | Interview question | Key ideas | Port |
|---|---|---|---|
| [`url-shortener/`](url-shortener/README.md) | "Design bit.ly" | base62 codes + unique index, cache-aside with negative caching, 302 vs 301, write-behind click counters, rate limiting | 8094 |
| [`ids/`](ids/README.md) | "Design a unique id generator" (Snowflake) | 64 bits of time, worker and sequence, clocks that go back, worker numbers borrowed with a lease on the times inside the ids (so frozen servers can't make duplicates), blocks from a database, UUID v7, what each kind of id does to a primary key; plain Ruby | 8330 |
| [`twitter/`](twitter/README.md) | "Design Twitter's home timeline" | fan-out on write vs read (hybrid for celebrities), Redis timelines, Snowflake ids, keyset pagination, lazy deletion | 8095 |
| [`hotel-reservation/`](hotel-reservation/README.md) | "Design a hotel reservation system" *(asked at Employment Hero)* | inventory per night, atomic conditional UPDATE (no overbooking, race-tested), idempotent booking, expiring holds | 8096 |
| [`leaderboard/`](leaderboard/README.md) | "Design a real-time gaming leaderboard" | ranks in Redis sorted sets against counting in Postgres, points and time in one number, sums with `ZADD GT` so repeats and wrong order are harmless, a rebuild into a new generation while results come in, a board in several parts with exact ranks; plain Ruby | 8340 |
| [`logging-service/`](logging-service/README.md) | "Design a logging service for microservices" *(asked at Employment Hero)* | 202 + buffer, Redis Streams consumer groups (at-least-once), batch inserts, daily partitions + DROP retention, backpressure, full-text + trace search | 8097 |
| [`metrics/`](metrics/README.md) | "Design Prometheus / Datadog" | samples in 1 to 3 bytes (Gorilla), a log and blocks that never change, an index of labels, rates over restarts, quantiles from histograms, alerts that wait, survive restarts and are sent once, what too many labels cost; plain Ruby, no database | 8370 |
| [`jira/`](jira/README.md) | "Design Jira / an issue tracker" | per-project issue keys, rank strings (one drag writes one row), workflow as data, optimistic concurrency, a JQL parser compiled to safe SQL, keyset search, Postgres outbox relayed to Sidekiq, tenant isolation | 8098 |
| [`drive/`](drive/README.md) | "Design Google Drive / Dropbox" | chunked resumable uploads through presigned URLs, content-addressed dedup without leaking who has what, conflicted copies, a gap-free change journal for sync, inherited sharing, safe garbage collection | 8105 |
| [`object-storage/`](object-storage/README.md) | "Design S3" | Reed-Solomon 4 + 2 from scratch, storage nodes that append to large files with tombstones and compaction, a catalog that knows every piece before it is written, uploads in parts, a keeper that finds flipped bits and makes lost pieces again; plain Ruby, a demo that kills nodes and breaks a disk | 8350 |
| [`notifications/`](notifications/README.md) | "Design a notification system" | Postgres as the queue (leases, fencing tokens), retries with jitter, circuit breaker and provider failover, timeouts vs refusals, separate threads for urgent messages, quiet hours and caps, resumable campaigns | 8106 |
| [`ticketmaster/`](ticketmaster/README.md) | "Design a ticket sale" | waiting room with a lottery, all-or-nothing seat holds with `SKIP LOCKED`, holds that expire without a job, payments with a lost answer (settle and void), cache stampede on the seat map | 8107 |
| [`web-crawler/`](web-crawler/README.md) | "Design a web crawler" | a frontier in Postgres organized by host, politeness as a lease, robots.txt, URL normalization, near-copies with simhash, traps, SSRF protection, adaptive revisits | 8108 |
| [`docs-collab/`](docs-collab/README.md) | "Design Google Docs" | operational transformation in Ruby and JavaScript (checked against each other), one order per document, optimistic typing, offline merge, gap detection, snapshots, live access checks; has a small editor to try | 8109 |
| [`kv-store/`](kv-store/README.md) | "Design a key-value store" (DynamoDB, Cassandra) | **Dynamo-style**, leaderless: a database from scratch in plain Ruby: consistent hashing, quorums and sloppy quorums, dotted version vectors, gossip, handoff, Merkle trees, safe joins and leaves, an LSM storage engine; a demo that kills nodes | 8121–8125 |
| [`ad-clicks/`](ad-clicks/README.md) | "Design an ad click event aggregator" | exactly once with offsets in the same transaction as the counts, leases and fencing of zombie workers, event time, watermarks and late clicks, idempotent ingest with backpressure, an archive that reconciles the stream; a demo that kills workers under load | 8111 |
| [`youtube/`](youtube/README.md) | "Design YouTube" | resumable chunked uploads, a task graph in Postgres (SKIP LOCKED, leases, fencing that also guards files), parallel segment encoding that joins up (timestamps, MPEG-TS counters, one audio track), adaptive HLS with signed CDN-style links, view counts moved from Redis exactly once; a demo that kills the API and workers mid-flight | 8112 |
| [`autocomplete/`](autocomplete/README.md) | "Design search autocomplete" | a radix trie with finished answers in every node, as one string of bytes; shards by ranges of phrases, two-phase version changes so no answer mixes versions, hedged requests, exactly-once counts with decay and a minimum number of people; a demo that kills nodes while versions change under load | 8114 |
| [`payments/`](payments/README.md) | "Design a payment system" | idempotency keys on both sides, timeouts as "unknown" and never as "failed", a double-entry ledger that Postgres itself protects, reserved balances, an outbox for signed webhooks, reconciliation with the provider's report; a demo that kills everything and then compares the books | 8116 |
| [`rate-limiter/`](rate-limiter/README.md) | "Design a rate limiter" | five algorithms in one atomic Lua script, several rules that count all or nothing, tokens taken in advance and refusals from memory to spare Redis, a decision for each rule for when Redis is away, addresses that can't be made up; a page that shows the algorithms side by side | 8120 |
| [`nearby/`](nearby/README.md) | "Design Uber" / "find drivers nearby" | geohash cells in Redis and a quadtree, both checked against looking at everybody, places that may be lost and trips that may not, one driver never for two riders, matching everybody at once instead of one by one; a live map of a simulated city | 8130 |
| [`order-book/`](order-book/README.md) | "Design a stock exchange" | price-time priority, one thread instead of locks, a journal that is written before anything happens, thousands of orders sharing one fsync, the same state again after every crash, snapshots beside the running exchange; plain Ruby, a page to trade on | 8140 |
| [`mini-kafka/`](mini-kafka/README.md) | "Design Kafka" | partitions copied to three brokers, in-sync replicas and epochs, a controller that picks leaders, producers that may send twice, consumer groups that share partitions, all of it while brokers die and freeze; plain Ruby, a page to watch | 8150 |
| [`raft/`](raft/README.md) | "Design a consensus system" | leader election by majority, terms, log replication with back-off, commit only in the leader's own term, pre-vote and check quorum, ReadIndex reads, snapshots, exactly-once sessions; the rules tested in a seeded chaos simulation, real processes checked for linearizability; plain Ruby, a page to cut nodes off | 8170 |
| [`transactions/`](transactions/README.md) | "Design money transfers across shards" | two-phase commit with presumed abort and shards that ask when in doubt, sagas with idempotent steps and refunds, wait-die locking, a coordinator that dies at chosen moments, the books checked afterwards; plain Ruby, a page to watch the locks | 8200 |
| [`rides/`](rides/README.md) | "Design Uber at scale" | a hex grid like H3, a shard per city and two for Jakarta with scatter-gather across the line, trips as durable workflows (a Temporal-style engine: replay, leases, durable timers, signals) that survive dying workers, engine, shards and wallet; plain Ruby, a page with three city maps | 8250 |
| [`netflix/`](netflix/README.md) | "Design Netflix" | caches filled the night before (Open Connect) compared with a classic CDN, steering by place, content and load, a player that changes quality and edge in the middle of a film, continue watching across devices, home rows, a release at a fixed hour; plain Ruby, real HLS video in the browser | 8300 |
| [`spotify/`](spotify/README.md) | "Design Spotify" | plays sent twice and late but paid once (a statement per play, one transaction per month), stream rules against loops and farms, pro-rata to the rupiah beside user-centric, Discover Weekly from co-listening measured against popularity (77% vs 3%), a weekly build killed halfway that goes on, offline licences with a race-proof device limit, collaborative playlists with rank strings, trigram search; signed links and Range for the files (thin: see YouTube and Netflix) | 8160 |
| [`discord/`](discord/docs/design.md) | "Design Discord / real-time messaging" **(Rust)** | per-channel ordering, idempotency, transactional outbox, WebSocket gateways, reconnect recovery, presence, permissions, unread cursors, mention inboxes, full-text search | 8099 |

Food delivery, and another look at ride-hailing and payments: `../gojek`, a separate repo.

## Run

Needs Postgres, Redis, Ruby 4.0.10.

The Rust Discord project has its own [run instructions](discord/README.md#run)
and Docker Compose dependencies; it does not require Ruby.

```bash
cd url-shortener && bin/setup --skip-server && bin/rails server   # :8094 (also runs Solid Queue)
cd twitter && bin/setup --skip-server && bin/rails server         # :8095
bundle exec rspec                                                 # in either app
```

Redis databases: url-shortener `3` (tests `12`), twitter `4` (tests `11`), logging-service `6` (tests `9`), jira `7` (tests `8`), drive `10` (housekeeping jobs only), notifications `5` (tests `13`), ticketmaster `14` (tests `13`). ad-clicks, youtube, autocomplete, rate-limiter and nearby `1` (keys have a prefix, so their tests use the same one). youtube also needs ffmpeg. hotel-reservation, ids, object-storage, web-crawler, docs-collab and payments need only Postgres; leaderboard needs Postgres and a Redis of its own on `8349`; kv-store, order-book, mini-kafka, raft, transactions, rides, metrics and netflix need neither (netflix needs ffmpeg for its picture). Several apps share test database `13`, so don't run their specs at the same time.

## Asked at Employment Hero (Glassdoor/Dataford reports)

URL shortener ("Bitly") → `url-shortener/`, hotel reservation → `hotel-reservation/`,
logging service for microservices → `logging-service/`, ride-hailing → `nearby/` and `rides/`.
Coding rounds: "implement a file search" and "ASCII pattern generator (OOP)" →
`../gojek/practice/ruby` problems 13 and 14.

## The 5 most common questions, and where to practise them

1. URL shortener: [`url-shortener/`](url-shortener/README.md)
2. Rate limiter: [`rate-limiter/`](rate-limiter/README.md)
3. Chat and notifications: [`discord/`](discord/README.md) and [`notifications/`](notifications/README.md)
4. News feed: [`twitter/`](twitter/README.md)
5. Ride-hailing: [`nearby/`](nearby/README.md) for one city, [`rides/`](rides/README.md) at scale
