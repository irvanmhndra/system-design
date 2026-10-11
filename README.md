# System design — runnable

Classic system-design interview questions, built as small Rails apps you can
**read and run**. Each README walks the design (requirements → estimates → API →
data model → deep dives → scaling) and points at the file that implements it.

| App | Interview question | Key ideas | Port |
|---|---|---|---|
| [`url-shortener/`](url-shortener/README.md) | "Design bit.ly" | base62 codes + unique index, cache-aside with negative caching, 302 vs 301, write-behind click counters, rate limiting | 8094 |
| [`twitter/`](twitter/README.md) | "Design Twitter's home timeline" | fan-out on write vs read (hybrid for celebrities), Redis timelines, Snowflake ids, keyset pagination, lazy deletion | 8095 |

The ride-hailing / food-delivery / payments answers live in
[`../gojek`](../gojek/README.md) (with notes on every topic in `../gojek/notes`).

## Run

Needs Postgres, Redis, Ruby 3.4.8.

```bash
cd url-shortener && bin/setup --skip-server && bin/rails server   # :8094 (also runs Solid Queue)
cd twitter && bin/setup --skip-server && bin/rails server         # :8095
bundle exec rspec                                                 # in either app
```

Redis databases: url-shortener `3` (tests `12`), twitter `4` (tests `11`).

## The 5 most common questions, and where to practise them

1. URL shortener — here.
2. Rate limiter — `url-shortener/app/services/rate_limit.rb`, plus `../gojek/practice/ruby/11-rate-limiter`.
3. Chat / notifications — WebSocket + Redis pub/sub in `../gojek` (`realtime.go`, ActionCable in `gojek-rails`).
4. News feed — `twitter/` here.
5. Ride-hailing — `../gojek`.
