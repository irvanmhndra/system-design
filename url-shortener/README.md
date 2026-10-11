# URL shortener ("Design bit.ly")

## 1. Requirements
- `POST /v1/links {url, alias?, expires_at?}` → short code. `GET /:code` → redirect. Stats per day.
- Redirects must be **fast** and **always up**; reads ≫ writes (~100:1).
- Codes are unguessable-ish and never reused; links may expire.

## 2. Estimates
100M new links/month ≈ 40 writes/s; 100:1 → ~4k redirects/s, peaks 10×.
7 base62 chars = 62⁷ ≈ 3.5 trillion codes → collisions are rare, so "random + retry" works.
Storage: ~500 B/link × 1.2B/year ≈ 600 GB/year — one Postgres is fine for a while.

## 3. API

| Method | Path | Notes |
|---|---|---|
| POST | `/v1/links` | 201 link · 409 `alias_taken` · 422 invalid/private URL · 429 rate limited |
| GET | `/:code` | 302 to the long URL · 404 unknown/expired |
| GET | `/v1/links/:code/stats` | `{total_clicks, by_day}` |

## 4. Data model
[`db/migrate/20261011000002_create_links.rb`](db/migrate/20261011000002_create_links.rb):
`links(code UNIQUE, long_url, expires_at)` and `daily_clicks(code, day, clicks)` with `UNIQUE(code, day)`.

## 5. Deep dives (read in this order)

| Topic | File | The idea |
|---|---|---|
| Generating codes | [`app/services/links/create.rb`](app/services/links/create.rb) | Random base62 (`SecureRandom`), the **unique index decides** collisions, retry a few times. Alternatives: counter + base62 (guessable, needs a central counter), hash of URL (collisions, same URL → same code). |
| Redirect path | [`app/services/links/resolve.rb`](app/services/links/resolve.rb) | Cache-aside in Redis; **negative caching** of misses so scanners can't hammer Postgres; cache TTL never outlives the link. |
| 302 vs 301 | [`app/controllers/redirects_controller.rb`](app/controllers/redirects_controller.rb) | 301 is cached by browsers forever → you lose analytics and can't change/expire it. bit.ly uses 301 for SEO; we choose 302. |
| Click counting | [`app/services/click_counter.rb`](app/services/click_counter.rb), [`app/jobs/flush_clicks_job.rb`](app/jobs/flush_clicks_job.rb) | **Write-behind**: `HINCRBY` in Redis on every redirect, a job flushes once a minute with one upsert. `RENAME` snapshots the hash atomically so no click is lost mid-flush. |
| Abuse | [`app/services/rate_limit.rb`](app/services/rate_limit.rb), [`app/models/link.rb`](app/models/link.rb) | Fixed-window rate limit per IP; refuse private/internal URLs (SSRF, phishing your own network). |

## 6. Scaling (say this at the end)
- Redirects are read-only and cacheable → many stateless app servers + Redis replicas, even a CDN/edge cache for hot codes.
- Pre-generate codes in a "key service" if random+retry ever gets hot.
- Shard `links` by code hash; clicks go to a log (Kafka) → analytics store (ClickHouse) at bit.ly scale.

Tests: [`spec/requests/links_spec.rb`](spec/requests/links_spec.rb) — each example is one property above.
