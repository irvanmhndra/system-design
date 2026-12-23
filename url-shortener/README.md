# URL shortener ("Design bit.ly")

Turn a long URL into a short one, and send everybody who opens the short one to the right
place. It looks like a hash table with an HTTP front, and that is why it is asked so often:
the interesting parts are not the table, but what surrounds it. How to choose codes when many
servers create them at once, how to answer thousands of redirects a second, how to count clicks
without slowing them down, and what happens when a part is broken.

**In one minute:** links live in Postgres, where a unique index settles who gets a code.
Redirects are answered from Redis, which also remembers which codes *don't* exist. Clicks are
counted in Redis and written to Postgres once a minute. If Redis is down, redirects still work.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) ·
[architecture](#3-architecture) · [API](#4-api) · [data model](#5-data-model) ·
[deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) ·
[scaling](#8-scaling-further) · [trade-offs](#9-trade-offs) ·
[interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**
- Shorten a URL, with an optional alias of your own (`promo-2026`) and an optional expiry.
- Redirect from the short link to the long one.
- Show how often a link was opened, per day.

**How well**
- Redirects are fast and **always up**. A link is printed on a poster; if it doesn't work, the
  poster is worthless. Creating links may fail for a few minutes; redirecting may not.
- A code belongs to one URL and is never given to another.
- Codes can't be guessed one after another, or anybody could read all links by counting.
- Click counts may be a minute late, and a few lost clicks in a crash are acceptable. They are
  not money.

**Left out on purpose:** accounts, editing links, statistics per country or device.

## 2. Estimates

| | Calculation | Result |
|---|---|---:|
| New links | 100M a month ÷ 2.6M seconds | ~40/s |
| Redirects | 100 for each new link | ~4,000/s, peaks ~40,000/s |
| Possible codes | 62⁷ (7 characters of a–z, A–Z, 0–9) | 3.5 trillion |
| Links after 5 years | 1.2B a year × 5 | 6 billion |
| Chance that a new code is taken by then | 6 billion ÷ 3.5 trillion | 0.17%, 1 in 590 |
| Storage | 1.2B a year × ~500 bytes | ~600 GB a year |
| Cache for a day's popular links | 1M links × ~600 bytes | ~600 MB |

What follows from this:
- **Reads win 100 to 1**, so the redirect gets the attention and creation can be simple.
- **40 writes a second is little.** One Postgres is enough; the design doesn't start with shards.
- **Seven characters are plenty.** Even with 6 billion links, a random code is free 998 times in
  1,000, so "pick one at random, try again if taken" is not a hack but the right algorithm.
- **A few links get most clicks**, so a small cache answers most requests.

## 3. Architecture

```mermaid
flowchart LR
  B[Browser] -- "GET /abc1234" --> R[RedirectsController]
  A[API client] -- "POST /v1/links" --> L[LinksController]
  subgraph rails [Rails, any number of servers]
    R --> RES[Links::Resolve]
    R --> CC[ClickCounter]
    L --> RL[RateLimit]
    L --> CR[Links::Create]
  end
  RES -- "1. GET link:abc1234" --> RD[(Redis)]
  RES -- "2. only on a miss" --> PG[(Postgres)]
  CC -- "HINCRBY clicks:today" --> RD
  RL -- "INCR rl:…" --> RD
  CR -- "INSERT, the unique index decides" --> PG
  CR -- "remember the URL" --> RD
  J[FlushClicksJob, every minute] -- "RENAME, HGETALL" --> RD
  J -- "one upsert for all links" --> PG
```

Servers keep nothing in memory, so there can be any number of them. Postgres holds what may not
be lost. Redis holds what can be rebuilt (cached URLs), what expires by itself (rate limits) and
one minute of clicks.

### A redirect

```mermaid
sequenceDiagram
  participant B as Browser
  participant W as Web server
  participant R as Redis
  participant P as Postgres
  B->>W: GET /abc1234
  W->>R: GET link:abc1234
  alt cached (most requests)
    R-->>W: https://example.com/landing
  else not cached
    R-->>W: nothing
    W->>P: SELECT … WHERE code = 'abc1234'
    P-->>W: the link
    W->>R: SET link:abc1234 …, for a day at most
  end
  W->>R: HINCRBY clicks:2026-12-24 abc1234 1
  W-->>B: 302 Location: https://example.com/landing
```

For a cached link this is two short trips to Redis and none to Postgres.

## 4. API

| Method | Path | Answers |
|---|---|---|
| POST | `/v1/links` | `201` the link · `409 alias_taken` · `422` bad URL, alias or expiry · `429 rate_limited` |
| GET | `/:code` | `302` to the long URL · `404` unknown or expired |
| GET | `/v1/links/:code/stats` | `{code, total_clicks, by_day}` · `404` |

```
POST /v1/links
{"url": "https://example.com/a/long/path", "alias": "promo-2026", "expires_at": "2027-01-31T00:00:00Z"}

201
{"code": "promo-2026", "long_url": "https://example.com/a/long/path",
 "short_url": "http://localhost:8094/promo-2026", "expires_at": "2027-01-31T00:00:00.000Z", "created_at": "…"}
```

Every error looks the same: `{"error": {"code": "alias_taken", "message": "that alias is already taken"}}`.
Programs read `code`, people read `message`.

Codes and paths of our own share one namespace (`/abc1234` and `/v1/links`), so words like `v1`,
`up` and `admin` are reserved and can't be an alias.

## 5. Data model

[`20261011000002_create_links.rb`](db/migrate/20261011000002_create_links.rb)

```mermaid
erDiagram
  links {
    bigint id PK
    string code UK "7 random characters, or an alias"
    text long_url
    datetime expires_at "null: never"
    datetime created_at
    datetime updated_at
  }
  daily_clicks {
    bigint id PK
    string code "unique together with day"
    date day
    bigint clicks
  }
  links ||--o{ daily_clicks : "same code"
```

- **`links.code` UNIQUE** does two jobs: it finds a link in one lookup, and it guarantees that two
  servers can never hand out the same code. The guarantee is in the database because no single
  server can give it.
- **`daily_clicks (code, day)` UNIQUE** makes the flush an upsert: insert the first time, add
  afterwards. It also serves the statistics page, which asks for all days of one code.
- **One row per link per day**, not per click: 4,000 clicks a second would be 350 million rows a
  day. The price is that you can't ask later which country a click came from.
- There is no foreign key between the two. The flush writes thousands of links in one statement,
  and one link removed meanwhile shouldn't make all of it fail.

In Redis:

| Key | Type | Holds | Lives |
|---|---|---|---|
| `link:<code>` | string | the long URL, or `__missing__` | a day, or as long as the link; a miss for 60 s |
| `clicks:<day>` | hash | code → clicks not in Postgres yet | until flushed, 3 days at most |
| `clicks:<day>:flushing:<random>` | hash | a snapshot being written | until written |
| `rl:create:<ip>:<minute>` | counter | links created by this address | one minute |

## 6. Deep dives

### 6.1 Choosing a code — [`links/create.rb`](app/services/links/create.rb)

| Way | Good | Bad |
|---|---|---|
| Count up, write the number in base62 | shortest codes, never a collision | `abc1` tells you that `abc2` exists; one counter for all servers |
| Hash the URL, keep 7 characters | the same URL gives the same code | collisions need handling anyway; two customers with one URL share statistics and expiry |
| Make codes in advance, hand them out | fast, no collisions | one more service to run and keep alive |
| **Random, try again if taken** (used here) | no coordination, can't be guessed | a rare second insert |

The tempting version is "look whether the code is free, then insert". Two servers can look at
the same moment, both see it free, and both insert:

```mermaid
sequenceDiagram
  participant S1 as Server 1
  participant P as Postgres
  participant S2 as Server 2
  S1->>P: is x7Kp2Qa free?
  S2->>P: is x7Kp2Qa free?
  P-->>S1: yes
  P-->>S2: yes
  S1->>P: INSERT x7Kp2Qa
  S2->>P: INSERT x7Kp2Qa
  Note over P: without a unique index both succeed,<br/>and one poster now leads to the other's page
```

So the code inserts straight away and lets the unique index answer. If it refuses, try another
code, at most 5 times. With 6 billion links, five taken codes in a row happen once in 70 trillion.
An alias is not retried: if it is taken, the caller gets `409`.

The characters come from `SecureRandom`, not `rand`: with an ordinary random generator somebody who
sees enough codes can work out the next.

### 6.2 The redirect and its cache — [`links/resolve.rb`](app/services/links/resolve.rb)

This is **cache-aside**: ask Redis; if it doesn't know, ask Postgres and tell Redis. Three details matter.

**A cached link must not outlive the link.** The cache time is a day, or what is left of the
link's life if that is shorter. Otherwise a link that expires in 30 seconds would go on for a day.

**Remember what doesn't exist.** Bots try random codes all day. None is in the cache, so each one
would reach Postgres. A miss is therefore cached too, as `__missing__`, for 60 seconds.

**A remembered miss can be wrong.** Somebody opens `/launch-day` a moment before the alias is
created, and "missing" is cached; the new link would then answer `404` for up to a minute, exactly when
the announcement goes out. This app had that bug. The fix has two halves:
- creating a link writes its URL into the cache, over a remembered miss;
- a miss is written with `NX` ("only if there is nothing yet"), so that a slow request that looked
  in Postgres *before* the link existed can't put "missing" over the URL afterwards.

### 6.3 301 or 302 — [`redirects_controller.rb`](app/controllers/redirects_controller.rb)

`301` means "moved for good". The browser remembers it and doesn't ask us again: less traffic, but no more
click counts from that browser, and an expired link keeps working there. `302` means "for now": every
click comes to us. Counting and expiry are requirements, so it is `302`. If neither mattered, `301`
would be the better answer.

### 6.4 Counting without slowing down — [`click_counter.rb`](app/services/click_counter.rb), [`flush_clicks_job.rb`](app/jobs/flush_clicks_job.rb)

A write to Postgres for every click would put the slowest operation on the busiest path. All
clicks on one popular link would also queue for the lock on the same row. So clicks are collected in
Redis and written together (**write-behind**).

The difficult moment is the flush: read the counts, write them, delete them, while new clicks
keep arriving. A click between "read" and "delete" would be deleted without being counted. `RENAME`
solves it: it is atomic, so every click falls either in the renamed snapshot or in a new hash.

```mermaid
sequenceDiagram
  participant W as Web servers
  participant R as Redis
  participant J as FlushClicksJob
  participant P as Postgres
  W->>R: HINCRBY clicks:today x7Kp2Qa 1
  J->>R: RENAME clicks:today → …:flushing:9f3a
  W->>R: HINCRBY clicks:today x7Kp2Qa 1 (a new hash)
  J->>R: HGETALL …:flushing:9f3a
  J->>P: INSERT … ON CONFLICT DO UPDATE clicks = clicks + new
  J->>R: DEL …:flushing:9f3a
```

If the job dies after the `RENAME`, the snapshot stays and the next run finds it. If it dies between
the upsert and the `DEL`, that minute is counted twice. This is **at-least-once**: fine for clicks,
not for money. To count exactly once, store the snapshot's name in the same transaction as the
counts and skip names already seen ([`../ad-clicks`](../ad-clicks/README.md) does this).

The statistics page adds what is still in Redis to what is in Postgres, so it is never a minute behind.

### 6.5 Abuse — [`rate_limit.rb`](app/services/rate_limit.rb), [`link.rb`](app/models/link.rb)

- **20 new links per address per minute**, with one counter per minute in Redis. Simple, but
  someone can create 20 at 12:00:59 and 20 at 12:01:00. Better algorithms are in
  [`../rate-limiter`](../rate-limiter/README.md).
- **No links into private networks**: `localhost`, `10.…`, `172.16.…`, `192.168.…`, `[::1]` and so on. A
  short link hides where it leads, and `http://192.168.1.1/reboot` opened in an office reaches that
  office's router. This checks the address as written; a public name can still point to a private
  address. A service that opens the URL itself, to show a preview, must check the address it really connects to.
- **An unreadable expiry is refused.** Rails turns `"next week"` into `nil`, and `nil` means "never
  expires": a typo would have made a permanent link.

A real service also checks URLs against lists of phishing sites, when created and again later.

## 7. What happens when something breaks

| Broken | Redirects | New links | Clicks |
|---|---|---|---|
| Redis | **work**, slower: every one asks Postgres | fail: the rate limit can't be checked | lost while it is away |
| Redis loses its memory | work; the cache fills again | work | up to a minute is lost |
| Postgres | cached links work, others fail | fail | wait in Redis for up to 3 days |
| The flush job | work | work | wait in Redis; the page still shows them |
| One web server | the others go on | same | nothing was in its memory |

The first row needs care. A cache is supposed to be optional, but without handling the error every
redirect answered `500` when Redis was away. Now those calls are wrapped in
[`RedisStore.optional`](app/services/redis_store.rb), and Redis gets 250 ms to answer, because a Redis that
hangs is worse than one that refuses. Postgres must be able to take the traffic, though: at 40,000
redirects a second it can't, and you would add replicas, or a small cache in each server's memory.

## 8. Scaling further

1. **More web servers.** Nothing to change.
2. **Postgres replicas** for redirects that miss the cache. A new link may not have reached the
   replica, so ask the primary before saying "missing".
3. **Edge caches (a CDN)** answering `302` near the user for the hottest links. Clicks are then
   counted from the CDN's logs.
4. **Shards by a hash of the code**, once one Postgres can't hold the links. It fits well: every
   query names one code, so it goes to one shard. No query needs all links.
5. **A click log instead of counters** (Kafka, then a column store such as ClickHouse), when
   somebody wants clicks per country, device and hour.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| Random codes | no coordination between servers, not guessable | 7 characters where a counter would need 4 at first |
| 302 | counts, expiry | every click comes to us |
| Clicks through Redis | redirects don't write to Postgres | up to a minute lost if Redis loses its memory |
| Totals per day | tiny table | no detail afterwards |
| The same URL twice gives two links | own statistics and expiry for each | a few more rows |

## 10. Questions to expect

**Why not hash the URL?** You still need to handle collisions, and two people who shorten the same URL would share
one link, its expiry and its numbers.

**Two people ask for the same alias at once?** The unique index lets one insert succeed. The other gets `409`.

**One link gets a million clicks a minute?** Reading it is one Redis key, and a small in-memory cache in each web
server takes most of that away. Counting it is one hash field; split it into several (`code#0` … `code#9`) and add them up.

**How do you delete expired links?** Not urgently: they already answer `404`, because reading checks the expiry. A nightly
job can delete them in batches. This app doesn't have one.

**Can a code be used again after it expires?** It shouldn't. It may be printed somewhere, and would lead to a stranger's
page. If you delete expired links, you need to keep their codes.

**Why Postgres and not a key-value store?** The access pattern does suit a key-value store. At 40 writes a second Postgres
is simpler, has the unique index, and holds the statistics too. Beyond one machine, DynamoDB or Cassandra are good answers.

## 11. Run

Needs Postgres and Redis (database 3; tests use 12).

```bash
bin/setup --skip-server && bin/rails server        # :8094, also runs the flush job
curl -XPOST localhost:8094/v1/links -H 'Content-Type: application/json' -d '{"url":"https://example.com/a/long/path"}'
curl -i localhost:8094/<code>
curl localhost:8094/v1/links/<code>/stats
bundle exec rspec
```

Every property above has an example in [`links_spec.rb`](spec/requests/links_spec.rb). To read the code, start with
`links/create.rb`, then `links/resolve.rb`, `click_counter.rb` and `flush_clicks_job.rb`.
