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

**In one minute:** once a minute, everything people searched for is turned into a finished tree in which each node already knows its best phrases. The tree is cut into shards, written to
files, and loaded by nodes that answer from memory. A new version is loaded next to the old one, and only when every node has it do all requests switch, with one update of one row.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [architecture](#3-architecture) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) · [scaling](#8-scaling-further) ·
[trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**

- Suggest up to 10 phrases that start with what was typed, the most searched first.
- Show one's own recent searches, only to oneself.
- Learn from what people search for: new phrases within a minute or two.
- Never suggest certain words. Go back to an earlier version when a build was bad.

**How well**

- **An answer in well under 100 ms** at the user's screen. After that the next letter is typed.
- Half an answer is better than none, and no answer is better than an error page.
- What only one or two people typed is never shown to others.
- Changing the data doesn't slow anybody down.

**Left out on purpose:** typing mistakes, words in the middle of a phrase, languages, ranking per person.

## 2. Estimates

100 million people a day, 5 searches each, 4 requests per search (after waiting for pauses):

| | |
|---|---|
| Searches | 500M a day ≈ 6,000/s |
| **Suggestion requests** | 2 billion a day ≈ **23,000/s**, ~60,000/s at peak |
| Answered by browser and CDN | short prefixes are the same for all: perhaps 70% |
| Left for us | ~20,000/s at peak |
| Phrases worth keeping | 100 million × 60 bytes in the tree = **6 GB** |
| Rebuilding | reads all counts of 30 days: minutes, on another machine |

**What follows from this**

- 4 times as many reads as searches, and everything fits in memory. So answers are prepared, and reading never touches a database.
- 6 GB would fit on one machine. Shards are for loading time and traffic, replicas for when one is slow.
- Data may be a minute old. That permits data that never changes, which makes all the rest simple.

## 3. Architecture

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

| Part | Job | Keeps |
|---|---|---|
| Browser | waits for a pause, drops late answers, merges its own history | answers for 30 s |
| Gateway (in the API) | finds the shards, merges, filters | an LRU cache, copies of version, nodes and blocked words |
| Nodes | one shard each, two replicas | two or three versions in memory |
| Pipeline | moves counts, builds, switches versions | nothing |
| Redis | counts of the last second, history | short-lived data |
| Postgres | counts by hour, which version is active | the truth |

## 4. API

The contract is [`docs/openapi.yaml`](docs/openapi.yaml).

| | | |
|---|---|---|
| `GET` | `/v1/suggestions?q=ne&limit=8` | the same for everybody, may be cached |
| `GET`, `DELETE` | `/v1/history?q=ne` | only mine, header `X-Session-Id` |
| `POST` | `/v1/searches` | somebody pressed enter. Not every key |
| `GET` | `/v1/admin/status` | versions, shards, nodes |
| `POST` | `/v1/admin/builds`, `/v1/admin/snapshots/:version/activate` | build now, go back to a version |
| `DELETE` | `/v1/admin/pin` | let new versions in again after going back |
| `GET`, `POST`, `DELETE` | `/v1/admin/blocked_terms` | |

```
GET /v1/suggestions?q=how%20to&limit=3
200  Cache-Control: public, max-age=30, stale-while-revalidate=60
{"query": "how to ", "version": 12, "complete": true, "suggestions": ["how to …", "how to …", "how to …"]}
```

`complete: false` means that a shard didn't answer in time. It comes with `no-store`, so that nobody keeps half an answer.

## 5. Data model

[The migration](db/migrate/20261223200001_create_autocomplete_tables.rb):

```mermaid
erDiagram
    phrases ||--o{ phrase_counts : "per hour"
    snapshots |o--o| serving : "active, previous, target"
    phrases {
        text text "unique, normalized"
    }
    phrase_counts {
        bigint phrase_id PK
        timestamp hour PK
        bigint count "searches"
        bigint people "new to this phrase"
    }
    count_batches {
        uuid batch_id PK "already added"
    }
    snapshots {
        text state "building, ready, rejected, failed"
        jsonb shards "first phrase, size, checksum"
    }
    serving {
        bigint active_id
        bigint previous_id
        bigint target_id "on its way"
        boolean pinned "after going back"
    }
    nodes {
        text address
        int shard
        bigint_array versions "in memory"
        timestamp seen_at "sign of life"
    }
```

Why by hour, and not one total per phrase? Because old searches should weigh less, and a total has forgotten when they happened. `serving` has exactly one row (`CHECK (id = 1)`), so changing the version for the whole
system is one `UPDATE`.

One shard's file:

| Part | Content |
|---|---|
| header | magic word, number of phrases, offsets |
| phrases | score, length, text |
| index | where phrase number n starts |
| nodes | the best phrase numbers, then per child: first byte, length and place of its text, place of the node |

An edge doesn't contain its text, it points into a phrase. That is why "new york city hall opening hours" costs nothing extra in the tree.

## 6. Deep dives

### 6.1 From key press to answer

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

### 6.2 The trie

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

A lookup of `new y`, step by step: at the root, the child starting with `n` has the edge `ne`: 2 letters match. There, the child with `w` has the edge `w`. There, the child with a space has the edge
` york`, and our rest ` y` ends inside it. So everything below starts with `new y`, and the node's list is the answer. Three steps, whether there are a thousand phrases or a hundred million.

### 6.3 Slow nodes

With three shards an answer is as slow as the slowest of three. When a node takes
more than 15 ms, another replica gets the same question and the first answer wins
([shard_client.rb](app/services/shard_client.rb)). One extra question is allowed
for every ten, or a slow moment for everybody would double the load. A node that
was slow or gone is asked last for a second. After 150 ms the answer goes out
with what there is, marked `complete: false` and `no-store`.

A connection with an unread answer is closed, never reused: the next question
would get the answer to this one.

### 6.4 From search to suggestion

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

**Scores.** `count × 0.5^(age / 72 h)`, summed over the hours of the last 30 days.

**Who counts.** One session counts for a phrase once an hour, so a script doesn't
decide what is popular. And a phrase is only suggested once 3 different sessions
searched for it, however often each of them did.

**Blocked words** filter every answer after the cache, so the API stops within a
second, without a new version. Browsers and a CDN may show an old answer for up
to 90 seconds; a CDN would be purged.

A worked example with a half-life of 72 hours:

| Phrase | Searches | Age | Score |
|---|---|---|---|
| "election results" | 8,000 | 9 days = 3 half-lives | 1,000 |
| "world cup" | 1,500 | 0 | 1,500 |

Three days later "election results" is at 500, without anybody writing anything: the score is computed at every build.

### 6.5 Counting exactly once

```mermaid
sequenceDiagram
  participant R as Redis
  participant P as pipeline
  participant D as Postgres
  Note over R: pending:12h {coffee: 41}
  P->>R: rename pending:12h to batch:12h:9f… (one step)
  Note over R: new searches start a new pending:12h
  P->>D: insert batch 9f…, add 41 to coffee, COMMIT
  P--xR: killed before deleting the batch
  P->>R: after the restart: batch 9f… is still here
  P->>D: insert batch 9f…: exists already, so add nothing
  P->>R: delete it
```

### 6.6 The demo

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

## 7. What happens when something breaks

| Broken | Effect |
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

## 8. Scaling further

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

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| Best phrases in every node | a lookup is a few steps | more memory, and only the top 15 can be asked for |
| Files that never change | no locks, simple caches, going back is easy | one new phrase means building everything again |
| Shards by range | a prefix touches one shard, seldom more | borders have to be found again for each version |
| Two phases | no mixed answers | twice the memory while changing |
| Asking a second replica | the slowest 1% become fast | up to 10% more work |
| One answer for all | the CDN can keep it | nothing personal in it, so history is a second request |

## 10. Questions to expect

**Why not `LIKE 'ne%' ORDER BY count DESC` with an index?** The index finds all phrases with "ne" quickly, but then there are 200,000 of them to sort. Preparing the best ones is the whole point.

**Why not Redis sorted sets, one per prefix?** It works, and is a fine first version. Each phrase is stored once per letter, so 100 million phrases become some billion entries, and changing a count means writing 20 of them.

**What if one prefix is asked for a million times a second?** Those are the short ones, and their answers are in browsers and the CDN. "Hot" and "cacheable" are the same thing here.

**How do you get a breaking story into the suggestions within a minute?** A second, tiny tree from the last 10 minutes, merged in the gateway. The big one stays as it is.

**How do you stop somebody from pushing a phrase?** One session counts once an hour, and a phrase needs three people. That stops one bored person, not a botnet. Then: accounts, addresses, sudden jumps.

**A build comes out half empty. What happens?** It's rejected if it has less than half the phrases of the active one. If it was bad in another way, one call goes back to the last version.

## 11. Run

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

To read the code: [trie.rb](app/services/trie.rb), [layout.rb](app/services/layout.rb), [gateway.rb](app/services/gateway.rb), [serving.rb](app/models/serving.rb),
then [shard_client.rb](app/services/shard_client.rb).
