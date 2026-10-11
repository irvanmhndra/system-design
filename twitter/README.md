# Twitter ("Design the home timeline")

## 1. Requirements
- Post a tweet (280 chars), follow/unfollow, like, user timeline, **home timeline** (tweets from people I follow, newest first).
- Home timeline must load in < 200 ms; it's fine if a tweet appears a few seconds late (**eventual consistency**).

## 2. Estimates
200M daily users × ~10 timeline reads = 2B reads/day ≈ 25k/s; ~500M tweets/day ≈ 6k writes/s.
Reads ≫ writes → **do the work at write time** so reads are cheap. That's the whole design.

## 3. API (Bearer token auth)

| Method | Path | Notes |
|---|---|---|
| POST | `/v1/users` | `{user: {handle, name}}` → `{user, token}` (token shown once) |
| GET | `/v1/users/:handle` | profile + counters |
| GET | `/v1/users/:handle/tweets` | user timeline, `?before=<id>&limit=` |
| POST/DELETE | `/v1/users/:handle/follow` | idempotent |
| POST | `/v1/tweets` | `{tweet: {body}}` |
| DELETE | `/v1/tweets/:id` | author only (others get 404) |
| POST/DELETE | `/v1/tweets/:id/like` | idempotent |
| GET | `/v1/timeline` | home timeline → `{tweets, next_cursor}` |

## 4. Data model
[`db/migrate/20261011000002_create_twitter_tables.rb`](db/migrate/20261011000002_create_twitter_tables.rb):
`users` (with counters), `tweets` (Snowflake id, index `(user_id, id DESC)`), `follows` (unique pair, no self-follow CHECK), `likes` (unique pair).
Redis: `timeline:<user_id>` = list of up to 800 tweet ids.

## 5. Deep dives (read in this order)

| Topic | File | The idea |
|---|---|---|
| Fan-out on **write** | [`app/services/tweets/post.rb`](app/services/tweets/post.rb) → [`app/jobs/fan_out_tweet_job.rb`](app/jobs/fan_out_tweet_job.rb) | Tweet + job commit in one transaction; the job `LPUSH`es the id into every follower's list. |
| Fan-out on **read** + hybrid | [`app/services/home_timeline.rb`](app/services/home_timeline.rb) | Celebrities (≥ `CELEBRITY_THRESHOLD` followers) are skipped at write and merged in at read. Lady Gaga tweeting must not mean 80M Redis writes. |
| Only active users | `HomeTimeline.push` (`LPUSHX`), `rebuild` | Lists expire after 3 idle days; fan-out ignores missing lists; first read rebuilds from Postgres. |
| Ids | [`lib/snowflake.rb`](lib/snowflake.rb) | 64-bit time-ordered ids without a central DB counter → sortable, shard-friendly, a natural cursor. Sent as **strings** (JS can't hold 64-bit ints). |
| Pagination | `page_params` in [`application_controller.rb`](app/controllers/application_controller.rb) | Keyset (`id < before`), not OFFSET: stable while new tweets arrive, fast on page 500. |
| Hydration / N+1 | [`app/services/tweet_list.rb`](app/services/tweet_list.rb) | Timeline stores ids only; hydrate with 3 queries regardless of page size; deleted tweets are dropped here (**lazy deletion**). |
| Counters & races | [`app/services/follows.rb`](app/services/follows.rb), [`app/services/likes.rb`](app/services/likes.rb) | Unique indexes make follow/like idempotent; `update_counters` is atomic SQL; counters updated in **id order** to avoid deadlocks. |

## 6. Trade-offs to say out loud
- Fan-out on write: fast reads, slow/expensive writes, wasted work for inactive users.
- Fan-out on read: cheap writes, slow reads (query N followees). Hybrid gets both.
- Timeline is a **cache**: if Redis dies, rebuild from Postgres (slower, still correct).
- At scale: shard tweets by user id, one fan-out job per follower batch, Kafka between write and fan-out, search via a separate index.

Tests: [`spec/requests/twitter_spec.rb`](spec/requests/twitter_spec.rb), [`spec/lib/snowflake_spec.rb`](spec/lib/snowflake_spec.rb).
