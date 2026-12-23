# Search autocomplete

"Design search autocomplete" (typeahead): while somebody types, show the most
searched phrases that start with it. Every key press is a request, so there are
many times more of them than searches, and an answer that takes longer than the
next key press is worthless. What is popular changes all the time, and changing
it must not make anybody wait.

The interesting parts:

- **Finished answers in a trie.** Every node carries the best phrases below it, so
  a lookup costs the length of the prefix, not the number of phrases.
- **Shards by ranges** whose borders come from the data. One shard a letter would
  drown "s" and leave "x" asleep.
- **Versions, changed in two phases.** Every request names one version, so no
  answer is ever half old and half new, and going back is one call.
- **The slowest shard decides**, so a question that takes long goes to a second
  replica too, within a budget.
- **Counting** what people search for exactly once, with decay (today beats last
  year), and with a minimum number of *people*, not searches: nobody's address
  becomes a suggestion because they looked it up every day.
- **The browser's half**: wait for a pause, and never let a late answer replace a
  newer one.

```mermaid
flowchart LR
  B["browser<br/>debounce, remembers answers"] -- "GET /v1/suggestions?q=<br/>cacheable for 30 s" --> G["API: gateway<br/>LRU cache, blocklist"]
  B -- "GET /v1/history<br/>only one's own" --> G
  B -- "POST /v1/searches" --> G
  G -- "version + prefix<br/>only the shards it touches" --> N0["shard 0: a…e<br/>2 replicas"] & N1["shard 1: f…m<br/>2 replicas"] & N2["shard 2: n…z<br/>2 replicas"]
  G -- "counts, history" --> R[("Redis")]
  R -- "every second,<br/>exactly once" --> P["pipeline"]
  P --> D[("Postgres<br/>counts by hour,<br/>versions, nodes")]
  P -- "every minute:<br/>a new version" --> F[("files<br/>shard-0.trie …")]
  F --> N0 & N1 & N2
```

## Run

Needs Postgres and Redis (database `1`; keys are prefixed with the database name).
One spec needs Node.js.

```bash
cd autocomplete
bin/setup --skip-server
bin/rails db:seed          # 20,000 made-up phrases
bin/rails server           # :8114, the search page and the API
bin/cluster                # in another terminal: the pipeline, 3 shards x 2 replicas
bundle exec rspec
ruby script/demo.rb        # everything under load, while parts are killed (port 8115)
```

Open http://localhost:8114. `/docs` shows the API (development only).

```bash
curl -s 'localhost:8114/v1/suggestions?q=how%20to&limit=3'
curl -s localhost:8114/v1/searches -H "X-Session-Id: $(uuidgen)" -H 'Content-Type: application/json' -d '{"query":"coffee"}'
curl -s localhost:8114/v1/admin/status -H 'Authorization: Bearer dev-admin-token'
curl -s -X POST localhost:8114/v1/admin/snapshots/3/activate -H 'Authorization: Bearer dev-admin-token'   # go back
curl -s localhost:8114/v1/admin/blocked_terms -H 'Authorization: Bearer dev-admin-token' -H 'Content-Type: application/json' -d '{"term":"coffee"}'
```

## Reading: from key press to answer

1. **Browser** ([typeahead.js](public/typeahead.js)). It waits for an 80 ms pause,
   so "coffee" typed fast is one request. Each request has a number; an answer
   that isn't for the newest one is thrown away.
2. **HTTP caches.** The shared answer is the same for everybody and may be kept for
   30 seconds. That is why one's own history is a separate request, merged in the
   browser: one personal line would make every answer uncacheable.
3. **Gateway** ([gateway.rb](app/services/gateway.rb)). An LRU cache by version and
   prefix. The active version, the nodes and the blocked words are a copy in
   memory, so Postgres isn't asked, and may even be down.
4. **Shards** ([shard_node.rb](app/services/shard_node.rb)). Only those the prefix
   touches. Each sends its best 15, and merging those is exact: a phrase that is
   among the best overall is among the best of its shard.

### The trie

```
(root) top: new york, news, netflix
  └─ "ne" top: new york, news, netflix
       ├─ "tflix"
       └─ "w" top: new york, news
            ├─ " york"
            └─ "s"
```

Chains without a branch are one edge, so there are at most two nodes a phrase.
The whole shard is **one string of bytes** ([trie.rb](app/services/trie.rb)):
loading is reading a file, and the garbage collector sees one object, not
millions. 100,000 phrases take 6 MB.

The price: it can't be changed. A new count means a new trie. That is fine,
because suggestions may be a minute old, and it makes everything else simple:
no locks for readers, checksums, caches that never need clearing, going back.

### Slow nodes

With three shards an answer is as slow as the slowest of three. When a node takes
more than 15 ms, another replica gets the same question and the first answer wins
([shard_client.rb](app/services/shard_client.rb)). One extra question is allowed
for every ten, or a slow moment for everybody would double the load. A node that
was slow or gone is asked last for a second. After 150 ms the answer goes out
with what there is, marked `complete: false` and `no-store`.

A connection with an unread answer is closed, never reused: the next question
would get the answer to this one.

## Writing: from search to suggestion

```mermaid
sequenceDiagram
  participant P as pipeline
  participant DB as Postgres (serving row)
  participant N as every node
  participant G as API
  P->>P: counts → scores → files for version 8
  P->>DB: target = 8
  N->>DB: every 0.3 s: which versions?
  N->>N: load 8 next to 7
  N->>DB: I have 7 and 8
  G->>N: questions for version 7
  P->>DB: all have it: active = 8, previous = 7
  G->>DB: every 0.5 s: which version?
  G->>N: questions for version 8
  Note over N: 7 stays for an API process that hasn't noticed yet
```

**Why two phases.** The borders between shards move with every version. If shard 0
had 8 and shard 1 still 7, a phrase near the border could be in both answers or
in neither.

**What goes wrong, and then:**

| | |
|---|---|
| A node dies | its replica answers; its row expires, and a new version no longer waits for it |
| A node freezes | the same questions go to its replica after 15 ms |
| A file is damaged | the checksum is wrong, the node says so, the version is given up after 30 s and the old one stays |
| One replica can't load a version | after 30 s the others go on, as long as every shard has somebody |
| Counts are missing upstream | a version with less than half the phrases is rejected |
| A bad version got through | `activate` an older one; new ones wait until `DELETE /v1/admin/pin` |
| The pipeline dies while moving counts | the batch is still in Redis, its id tells Postgres whether it was added |
| Postgres is down | suggestions go on; new versions wait |
| Redis is down | suggestions go on; searches aren't counted (503) and history is empty |

**Scores.** `count × 0.5^(age / 72 h)`, summed over the hours of the last 30 days.

**Who counts.** One session counts for a phrase once an hour, so a script doesn't
decide what is popular. And a phrase is only suggested once 3 different sessions
searched for it, however often each of them did.

**Blocked words** filter every answer after the cache, so the API stops within a
second, without a new version. Browsers and a CDN may show an old answer for up
to 90 seconds; a CDN would be purged.

## The demo

`ruby script/demo.rb`, 100,000 phrases, everything on one laptop (M-series, one API
process in production mode, 6 clients that never pause):

| | requests/s | p50 | p99 |
|---|---|---|---|
| a new version every 4 s | 4,600 | 1.2 ms | 2.4 ms |
| one node killed, one frozen, pipeline killed | 4,600 | 1.2 ms | 2.2 ms |
| 12,000 searches, a block, a rollback | 3,700 | 1.3 ms | 4.2 ms |

About 117,000 requests, none failed, none incomplete. Most are answered from the
API's own cache, as they would be in real life; these numbers say little about
the shards alone, and nothing about a network.

## What a real one does differently

- **Typos and the middle of a phrase.** "cofee" and "york hotels" find nothing here.
  Real ones add fuzzy matching (a trie walked with an edit distance, or n-grams)
  and rank with a model, not a count.
- **Languages and regions** have their own tries: "football" means different things.
- **Trends within minutes.** A second, small trie from the last minutes, merged in
  the gateway, instead of rebuilding everything more often.
- **People.** A session id is made up by the browser, so a script can be a thousand
  people. Real ones look at accounts, addresses and behaviour. Remembering every
  pair of person and phrase for a month is also too much at scale; a HyperLogLog
  for each phrase is close enough.
- **Counting** goes through a log (Kafka) and a stream or batch job, and most
  searches are only sampled.
- **Files** live in object storage, not on a disk that all nodes share.
- **Nodes and gateway** aren't Ruby. The design stays; one machine does far more.
