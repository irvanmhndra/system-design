# Twitter ("Design the home timeline")

Open the app and see the newest posts from everybody you follow. One query can do that, until
200 million people do it ten times a day. Then the question becomes *when* to do the work: when
somebody posts, or when somebody reads. The answer here is "both, depending on who posts".

**In one minute:** a tweet is saved in Postgres, and a job copies its id into the Redis list of
every follower who was active lately (**fan-out on write**). Reading a timeline is reading one list. Authors
with very many followers are skipped by the job, and their tweets are merged in when somebody reads
(**fan-out on read**). The lists are a cache: any of them can be rebuilt from Postgres.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) ·
[architecture](#3-architecture) · [API](#4-api) · [data model](#5-data-model) ·
[deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) ·
[scaling](#8-scaling-further) · [trade-offs](#9-trade-offs) ·
[interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**
- Post a tweet of up to 280 characters, and delete it.
- Follow and unfollow; like and unlike.
- **User timeline**: one person's tweets.
- **Home timeline**: the tweets of everybody I follow and my own, newest first.

**How well**
- The home timeline opens in under 200 ms. It is what people see first, every time.
- A tweet may show up in other people's timelines a few seconds late (**eventual consistency**). Nobody
  notices, and this freedom is what makes the design possible.
- A tweet that was accepted is never lost. A lost *timeline* is acceptable: it can be made again.

**Left out on purpose:** ranking ("For you"), replies, retweets, pictures, search, private accounts.

## 2. Estimates

| | Calculation | Result |
|---|---|---:|
| Timeline reads | 200M people × 10 a day ÷ 86,400 s | ~23,000/s |
| Tweets | 500M a day ÷ 86,400 s | ~5,800/s |
| Copies with fan-out on write | 5,800 × ~200 followers | ~1.2M/s |
| One tweet by somebody with 80M followers | 80M copies at 1.2M/s | over a minute, and everybody else's tweets wait |
| Memory for timelines | 200M people × 800 ids × ~10 bytes | ~1.6 TB |
| Tweets stored | 500M × ~300 bytes | ~150 GB a day |

What follows from this:
- A million small copies a second sounds like a lot, but each is a write to memory, and they can be spread
  over many machines. The alternative is 23,000 heavy database queries a second.
- **The average is fine and the extremes are not.** 200 followers are no problem; 80 million are. So the
  extremes get a different path.
- 1.6 TB of memory is expensive, and most accounts are asleep. Only active people get a list.

## 3. Architecture

```mermaid
flowchart LR
  subgraph write [Somebody posts]
    P["POST /v1/tweets"] --> TX["One transaction:<br/>tweet + counter + job"]
    TX --> PG[(Postgres)]
    PG -- "Solid Queue" --> J[FanOutTweetJob]
    J -- "LPUSHX to each follower,<br/>unless the author is a celebrity" --> RD[("Redis<br/>timeline:user_id")]
  end
  subgraph read [Somebody reads]
    G["GET /v1/timeline"] --> HT[HomeTimeline]
    HT -- "LRANGE my list" --> RD
    HT -- "recent tweets of celebrities I follow" --> PG
    HT -- "no list: rebuild it" --> PG
    HT --> TL["TweetList: ids to tweets"]
    TL -- "WHERE id IN (…)" --> PG
  end
```

Postgres is the truth. Redis holds lists of ids and nothing that couldn't be computed again.

### Posting and reading

```mermaid
sequenceDiagram
  participant Bob
  participant API
  participant P as Postgres
  participant J as FanOutTweetJob
  participant R as Redis
  participant Alice as Alice, follows Bob
  Bob->>API: POST /v1/tweets
  API->>P: BEGIN, insert tweet, tweets_count + 1, insert job, COMMIT
  API-->>Bob: 201, without waiting for the copies
  J->>P: Bob's followers, 1,000 at a time
  J->>R: LPUSHX timeline:alice <id>, and so on
  Alice->>API: GET /v1/timeline
  API->>R: LRANGE timeline:alice
  R-->>API: ids
  API->>P: these tweets, their authors, which ones Alice liked
  API-->>Alice: 20 tweets and next_cursor
```

## 4. API

Send `Authorization: Bearer <token>`. The token is shown once, when the account is made; only its SHA-256 is stored.

| Method | Path | Notes |
|---|---|---|
| POST | `/v1/users` | `{user: {handle, name}}` → `{user, token}` · `422` handle taken or invalid |
| GET | `/v1/users/:handle` | profile and counters |
| GET | `/v1/users/:handle/tweets` | user timeline, `?before=<id>&limit=` |
| POST / DELETE | `/v1/users/:handle/follow` | twice does the same as once |
| POST | `/v1/tweets` | `{tweet: {body}}` → `201` |
| DELETE | `/v1/tweets/:id` | the author only; others get `404`, not `403` |
| POST / DELETE | `/v1/tweets/:id/like` | twice does the same as once |
| GET | `/v1/timeline` | home timeline, `?before=<id>&limit=` (20, at most 100) |

```
GET /v1/timeline?limit=2
{"tweets": [
   {"id": "129384756102938624", "body": "hello", "likes_count": 3, "liked": true,
    "created_at": "2026-12-24T09:00:00.000Z", "user": {"handle": "bob", "name": "Bob"}}, …],
 "next_cursor": "129384750001115136"}
```

Ids are **strings**. JavaScript can only hold whole numbers up to 2⁵³ exactly; a 64-bit id would be silently rounded
to that of another tweet. Twitter's own API has an `id_str` field for this reason.

## 5. Data model

[`20261011000002_create_twitter_tables.rb`](db/migrate/20261011000002_create_twitter_tables.rb)

```mermaid
erDiagram
  users ||--o{ tweets : writes
  users ||--o{ follows : "follower_id"
  users ||--o{ follows : "followee_id"
  users ||--o{ likes : gives
  tweets ||--o{ likes : gets
  users {
    bigint id PK
    string handle UK
    string name
    string api_token_digest UK
    int followers_count
    int following_count
    int tweets_count
  }
  tweets {
    bigint id PK "Snowflake, made by the app"
    bigint user_id FK
    string body "280"
    int likes_count
    datetime created_at
  }
  follows {
    bigint follower_id FK "unique with followee_id"
    bigint followee_id FK
  }
  likes {
    bigint user_id FK "unique with tweet_id"
    bigint tweet_id FK
  }
```

| Index or rule | Which question it answers |
|---|---|
| `tweets (user_id, id DESC)` | "Bob's newest tweets": the user timeline, celebrities, and rebuilding |
| `follows (follower_id, followee_id)` unique | "Whom do I follow?", and following twice makes one row |
| `follows (followee_id)` | "Who follows Bob?": the fan-out job |
| `CHECK follower_id <> followee_id` | nobody follows themselves, whatever the code does |
| `likes (user_id, tweet_id)` unique | "Which of these did I like?", and a double tap counts once |

The counters repeat what `COUNT(*)` would say. A profile page shows them on every view, and counting 80 million rows each
time is out of the question. The price is that they must change in the same transaction as the row they count.

In Redis, `timeline:<user_id>` is a list of up to 800 tweet ids, newest at the front. It disappears 3 days after its owner was
last seen.

## 6. Deep dives

### 6.1 Work when writing, or when reading?

| | Fan-out on read | Fan-out on write |
|---|---|---|
| Posting | one insert | one insert, plus a copy per follower |
| Reading | merge the tweets of all 500 people I follow | read one list |
| Good for | authors with millions of followers | everybody else |
| Wasted work | none | copies for people who never look |

**Hybrid** (used here): authors under `CELEBRITY_THRESHOLD` (10,000 followers) are copied, others are merged in on reading.
An ordinary person follows few celebrities, so that merge is one small query. The decision is made in
[`fan_out_tweet_job.rb`](app/jobs/fan_out_tweet_job.rb) and its other half in [`home_timeline.rb`](app/services/home_timeline.rb).

A rough edge: when an author drops back *under* the threshold, the tweets from their famous time are in nobody's list, and are no
longer merged in either. They come back when the list is rebuilt. Real systems use two thresholds (up at 10,000, down
at 8,000) and rebuild on the change.

### 6.2 The job commits with the tweet — [`tweets/post.rb`](app/services/tweets/post.rb)

If the server saves the tweet and then dies before it queues the job, the tweet reaches nobody. If it queues first and the save fails,
the job looks for a tweet that isn't there. Both are avoided by putting the job in the same Postgres
transaction (Solid Queue keeps its jobs in a table). With a separate queue such as Kafka you need an
**outbox**: write "to be sent" in the same transaction, and let another process send it.

### 6.3 Only for people who are there

The job uses `LPUSHX`, which adds to a list **only if it exists**. Somebody who hasn't opened the app for 3 days has no
list, costs nothing, and gets one rebuilt from Postgres at the next visit. That one read is slower. An empty list doesn't exist in Redis,
so a list always ends with a marker (`0`); otherwise people who follow nobody would cause a rebuild every time.

### 6.4 A race while rebuilding

Rebuilding is: read Postgres, then write the list. A tweet can arrive in between:

```mermaid
sequenceDiagram
  participant A as Alice's request
  participant P as Postgres
  participant R as Redis
  participant J as Fan-out of Bob's tweet
  A->>P: newest tweets of the people Alice follows
  P-->>A: [t1, t2]
  Note over P: Bob posts t3
  J->>R: LPUSHX timeline:alice t3
  R-->>J: 0, there is no such list
  A->>R: write [t2, t1]
  Note over R: t3 is missing, until the list expires
```

This app had the bug, and the same one with a follow in place of a tweet. Now the rebuild writes the list and then reads Postgres **again**.
Once the list exists, every push lands in it; whatever was posted earlier is in the second read. If the
two reads differ, it writes the newer one and checks again.

There is a trap inside the fix. Rails caches identical queries within a request, so the second read would return the first answer. It has to
run in `uncached`.

### 6.5 Ids that sort by time — [`snowflake.rb`](lib/snowflake.rb)

```
 | 41 bits: milliseconds since 2026-01-01 | 10 bits: which server | 12 bits: sequence |
```

- No central counter, so any number of servers can make ids (1,024 servers × 4,096 a millisecond).
- A newer tweet has a bigger id, so "newest first" is `ORDER BY id DESC`, and an id says where a page ended.
- 41 bits of milliseconds last 69 years.
- If the clock jumps back, the generator stays at the last time it used. If a millisecond's 4,096 ids are used up, it waits for the next.
- Two servers with the same `WORKER_ID` can produce the same id. Giving each its own is part of deploying.

Fan-out jobs can finish in any order, so a list in Redis isn't always sorted. Reading sorts by id, which restores the order.

### 6.6 Pages — `page_params` in [`application_controller.rb`](app/controllers/application_controller.rb)

`OFFSET 10000` reads 10,000 rows and throws them away. And if three tweets arrive while you read page 1, page 2 starts
with three you have already seen. A **keyset** page asks for "20 tweets with an id below the last one I saw": equally fast on every page, with no repeats.

Home timelines end after about 800 tweets, plus those of celebrities. A real service would go on from the database there; hardly anyone scrolls that far.

### 6.7 From ids to tweets — [`tweet_list.rb`](app/services/tweet_list.rb)

Lists hold ids only. If they held text, every edit and every like would have to change millions of copies. Turning 20
ids into tweets takes three queries (tweets, authors, my likes) however many there are, not one per tweet (**N+1**). A test counts them.

A deleted tweet's id stays in the lists. It isn't found here and is left out: **lazy deletion**. A page can then be shorter
than you asked for, which is why the cursor and not the number of tweets says whether there is more.

### 6.8 Two people at once — [`follows.rb`](app/services/follows.rb), [`likes.rb`](app/services/likes.rb)

- A double tap on "like" inserts twice; the unique index refuses the second, and the counter isn't touched.
- `likes_count = likes_count + 1` runs inside Postgres. Reading 5 and writing 6 in Ruby would lose a like when two people do it together.
- If Alice follows Bob while Bob follows Alice, each transaction changes both rows. One locks Alice and waits for Bob, the
  other the reverse: a **deadlock**. Always locking the smaller id first makes it impossible.

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| Redis loses its memory | nothing is lost; every timeline is rebuilt at the next visit. If all come at once, Postgres suffers: this is the dangerous moment |
| Redis is down | home timelines fail; posting, profiles and user timelines work, and fan-out jobs wait |
| The fan-out job dies half way | it runs again; followers who get the id twice see it once, because reading removes duplicates |
| The job workers are behind | tweets arrive late; nothing is lost |
| Postgres is down | everything stops. In production: a replica that can take over |

## 8. Scaling further

1. **Split the fan-out**: one job per 1,000 followers instead of one per tweet, so that many workers share a big author.
2. **Shard the timelines** by user id over many Redis servers. Each list is on its own; nothing needs two of them.
3. **Shard the tweets by author.** A user timeline is then on one shard. Turning a page of ids into tweets asks several shards
   at once, so put a cache of tweets in front.
4. **Kafka between posting and fan-out**, so search, notifications and counting can read the same stream.
5. **Ranking**: the list becomes a set of candidates, and a model orders them on reading.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| Copy when posting | reading is one list | a million small writes a second |
| Celebrities on reading | nobody's tweet blocks the queue | a second path, and an edge at the threshold |
| Ids only in the lists | edits and deletes are free | a query for every page |
| Rebuild at the next visit | memory only for active people | the first read after a break is slow |
| Stored counters | profiles are cheap | must change in the same transaction |

## 10. Questions to expect

**How long until followers see a tweet?** As long as the queue takes: normally under a second. For a celebrity's tweet not at all, as it is read
directly.

**What if I unfollow somebody?** My list is deleted, and the next read rebuilds it without them. The other way, removing their ids, needs a
search through the list and is easy to get wrong.

**How would you do "42 new tweets"?** Ask how many ids in the list are above the newest one shown, every 30 seconds, or push it over a WebSocket.

**Why Redis lists and not a table `timelines(user_id, tweet_id)`?** A table works, and is cheaper per byte. It would take a million inserts a second, on
disk, for data that can be recomputed. Cassandra is a middle way that several companies use.

**Where does this design break first?** In the number of copies. It grows with tweets × followers, so watch the age of the oldest fan-out job, not the
number of requests.

## 11. Run

Needs Postgres and Redis (database 4; tests use 11).

```bash
bin/setup --skip-server && bin/rails server        # :8095, also runs the jobs
curl -XPOST localhost:8095/v1/users -H 'Content-Type: application/json' -d '{"user":{"handle":"alice","name":"Alice"}}'
curl -XPOST localhost:8095/v1/tweets -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d '{"tweet":{"body":"hello"}}'
curl localhost:8095/v1/timeline -H "Authorization: Bearer $TOKEN"
CELEBRITY_THRESHOLD=2 bin/rails server             # see the other path with three accounts
bundle exec rspec
```

To read the code, start with `tweets/post.rb`, then `fan_out_tweet_job.rb`, `home_timeline.rb` and `tweet_list.rb`. The specs are in
[`twitter_spec.rb`](spec/requests/twitter_spec.rb) and [`snowflake_spec.rb`](spec/lib/snowflake_spec.rb).
