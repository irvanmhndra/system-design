# Web crawler ("Design a web crawler")

Fetch a page, follow its links, repeat: twenty lines of code. The real web makes it hard. Pages that never end, sites
that fall over when you're too fast, the same article under fifty addresses, and links that point into your own network.

**In one minute:** every address ever seen is a row in Postgres, and those with a due time are the queue. A worker claims a
*website* and not a page, which makes politeness automatic: nobody else gets that site until it is given back. It fetches with
limits on everything, recognises copies, adds the links it found, and decides when to come back.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [design](#3-high-level-design) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) ·
[scaling](#8-scaling-further) · [trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

- Start from a few pages, follow links, keep the text, search it.
- **Be polite**: obey `robots.txt`, one request at a time per site, with a pause between them.
- Fetch every page once, however its address is written. Notice copies.
- Don't get stuck in endless sites.
- Come back: often to pages that change, rarely to those that don't.
- Run for weeks: stop, crash and restart without losing anything.

Out of scope: running JavaScript (you'd need a real browser per page), images, PDFs.

## 2. Estimates

1 billion pages a month:

| | |
|---|---|
| Fetches | 1 billion / 30 days ≈ **400/s** |
| Traffic | 400/s × 100 KB = 40 MB/s |
| Text kept | 1 billion × 10 KB = 10 TB a month |
| Fetches running at once | 400/s × 1 s each = 400, almost always waiting |
| At 1 request/s per site | you need **at least 400 different sites** in progress all the time |

The last line is the one people miss. You can't crawl faster by adding workers: politeness is the limit. So the queue
has to be organized **by site**, not by page.

## 3. High-level design

```mermaid
flowchart TB
    seeds["Seeds"]
    pg[("PostgreSQL<br/>hosts, urls (the frontier),<br/>pages, links")]
    subgraph worker["bin/crawl, many threads"]
        claim["Claim a host"]
        robots["robots.txt?"]
        get["Fetch<br/>with limits"]
        parse["Text and links"]
        dup["Seen this text?"]
    end
    web["The web"]
    search["Search API"]

    seeds --> pg
    pg --> claim --> robots --> get --> parse --> dup
    get <--> web
    dup -- "page, new URLs,<br/>when to come back" --> pg
    pg --> search
```

There's no Redis and no Sidekiq: the frontier table is the queue, and `bin/crawl` works through it.

### One step of one worker

```mermaid
flowchart TD
    A["claim a site that may be asked now"] --> B{"robots.txt older<br/>than a day?"}
    B -- yes --> R["fetch only that,<br/>give the site back"]
    B -- no --> C{"is this address allowed?"}
    C -- no --> S["skipped"]
    C -- yes --> D["look up the name,<br/>refuse private addresses"]
    D --> E["fetch: 20 s, 2 MB at most"]
    E -- "304" --> V["same as before:<br/>come back later than last time"]
    E -- "301, 302" --> N["add the target as a new address"]
    E -- "404" --> G["gone"]
    E -- "500" --> T["try this page again later"]
    E -- "no connection" --> H["pause the whole site"]
    E -- "200" --> P["text and links"] --> Q{"seen this text?"}
    Q -- yes --> K["keep it as a copy,<br/>don't follow its links"]
    Q -- no --> L["save, add the links"]
```

### The life of a URL

```mermaid
stateDiagram-v2
    [*] --> new
    new --> fetched: 200
    fetched --> fetched: again after 1 hour to 30 days
    new --> redirected: the target is a new URL
    new --> skipped: robots.txt, not HTML, private address
    new --> gone: 404
    fetched --> gone: 404
    new --> failed: 3 errors
```

## 4. API

The contract is [`docs/openapi.yaml`](docs/openapi.yaml); with the server running, open <http://localhost:8108/docs>.

| | |
|---|---|
| `POST /v1/seeds` | A page to start from |
| `GET /v1/stats` | How far it is |
| `GET /v1/search?q=` | Find pages |
| `GET /v1/pages/:id` | One page |

```
POST /v1/seeds {"url": "http://news.localhost:8108/"}
202 {"id": 1, "url": "http://news.localhost:8108/", "status": "new"}

GET /v1/stats
200 {"urls": {"fetched": 31, "skipped": 4, …}, "hosts": 3, "waiting": 12, "pages": 27, "duplicates": 17}
```

The numbers are an example. Search results are ordered by how well the words match, times how many **other** sites link to the page.

## 5. Data model

[`create_crawler_tables.rb`](db/migrate/20261222000001_create_crawler_tables.rb)

```mermaid
erDiagram
    hosts ||--o{ urls : ""
    urls ||--o| pages : "has text"
    urls ||--o{ links : "from"
    urls ||--o{ links : "to"
    pages |o--o{ pages : "duplicate_of"
    hosts {
        text origin
        timestamp next_fetch_at "polite, and a lease"
        float delay
        text robots
    }
    urls {
        text url_hash "unique"
        int depth
        text status
        timestamp due_at "NULL = never"
        int interval_seconds
        text etag
    }
    pages {
        text text_hash "exact copy"
        bigint simhash "near copy"
        int_array bands "to find near ones"
    }
```

| Index | Which question it answers |
|---|---|
| `hosts (next_fetch_at)` | "which site may be asked now?" |
| `urls (host_id, depth, id) WHERE due_at IS NOT NULL` | "its most important page"; pages that are done for ever aren't in it |
| `urls (url_hash)` unique | "do we know this address?" A hash, because an address can be too long for an index |
| `pages (text_hash)`, GIN on `bands` | "do we know this text, or nearly?" |
| `links (to_id)` | "who links here?", for ranking |
| GIN on `searchable` | words; a match in the title counts more |

`urls` and `pages` are separate because most addresses never become a page, and the queue should stay small and fast without 100 KB of text in every row.

## 6. Deep dives

### 6.1 Politeness: [`frontier.rb`](app/services/frontier.rb)

Workers don't pick a URL, they pick a **host** whose `next_fetch_at` has passed, and then its best URL. Claiming moves
`next_fetch_at` a minute ahead. That one column does three jobs:

```mermaid
gantt
    title One site, delay 1 s, an answer that takes 200 ms
    dateFormat ss.SSS
    axisFormat %S.%L
    section Worker 1
    fetch page A : 00.000, 200ms
    section The site rests
    10 × 200 ms : 00.200, 2000ms
    section Worker 7
    fetch page B : 02.200, 200ms
```

1. nobody else gets this host while you're fetching (**one request at a time**);
2. afterwards it's set to "now + pause" (**the pause**);
3. if you crash, the minute runs out and the host is free again (**a lease**).

A slow answer means a struggling server, so the pause is at least 10 times the time the answer took.

### 6.2 Which URL first?

Fewest clicks from a seed (`depth`). That's breadth-first: front pages and what they link to, before page 847 of an
archive. Google also uses how many sites link there, and how often a page changes.

### 6.3 One page, one address: [`normalize_url.rb`](app/services/normalize_url.rb)

| Written | Rule | Becomes |
|---|---|---|
| `HTTP://A.com` | scheme and name in lower case | `http://a.com/` |
| `http://a.com:80/b` | the normal port is left out | `http://a.com/b` |
| `http://a.com/x/../b` | resolve `..` | `http://a.com/b` |
| `http://a.com/%7Eana` | undo escapes that aren't needed | `http://a.com/~ana` |
| `http://a.com/b?utm_source=mail` | remove tracking | `http://a.com/b` |
| `http://a.com/b?y=2&x=1` | sort the parameters | `http://a.com/b?x=1&y=2` |
| `http://a.com/b#top` | the part after `#` never reaches the server | `http://a.com/b` |

`HTTP://A.com:80/x/../b?utm_source=mail#top` and `http://a.com/b` are the same. Clean first, then hash, then let a
**unique index** decide. At billions of URLs people put a Bloom filter in front: "definitely new" without asking the database.

### 6.4 Copies: [`simhash.rb`](app/services/simhash.rb)

Exact copies share a SHA-256. Near copies (a print version, another date at the bottom) need a hash where similar texts
get similar values: a **simhash**. Up to 3 of 64 bits different = a copy.

Every three words in a row are hashed to 64 bits, and each bit position holds a vote: more ones or more zeros? A changed word changes three of several hundred
votes, so most results stay as they were.

How do you find those among a billion without comparing them all? Cut the 64 bits into 4 pieces. 3 differences can't
touch all 4 pieces, so **at least one piece is identical**, and an index can find that.

Short texts are the weak spot: one changed word moves many bits. Under 50 words we only trust exact copies, and at a few
hundred words some near copies still get through. That's the safe side to be wrong on.

### 6.5 Traps

A calendar has a next month forever. Four things end it: links of a copy aren't followed (an empty calendar looks like
the one before), a maximum depth, a maximum per site, and a maximum URL length.

### 6.6 Don't fetch your own network: [`safe_address.rb`](app/services/safe_address.rb)

Someone puts a link to `http://169.254.169.254/` on their page. From your server, that's the cloud's password service.
This attack is called **SSRF**. So we look up the name, refuse private addresses, and connect to **the address we
checked**. Letting the HTTP library look it up again would allow a second, different answer (DNS rebinding).

[`http.rb`](app/services/http.rb) limits the rest: 20 seconds in total (not per read: a server can send one byte every
9 seconds), and 2 MB counted **after** decompression.

### 6.7 Coming back: `Visit#visit_again`

Changed since last time: come back in half the time. Not changed: in twice the time. Between 1 hour and 30 days, every
page finds its own rhythm. `If-None-Match` lets the server answer "304, same as before" without sending the page.

### 6.8 Errors belong to a page or to a site

HTTP 500 on one page: try that page again later. No connection at all: pause the **whole site** (1, 2, 4… minutes).
Otherwise 1,000 URLs of a dead site each wait for their own timeout.

### 6.9 A bug worth knowing about

The first demo run called the front page of `mirror` a copy of `news`, with completely different text. Both had 20
links with the text "link", and those repeated words outvoted the article in the simhash. Real sites have the same
thing: a menu and a footer on every page. Now every 3-word piece counts once.

The specs didn't find this. Crawling something that looked like a website did.

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| A worker is killed | its site is free again after a minute, and the page is fetched again |
| The whole crawler stops for a week | the queue is in Postgres. It goes on, with many pages due at once, but still politely |
| A site is down | it is left alone for 1, 2, 4 … minutes, up to a day |
| A site answers `429` or `503` | we wait as long as it asks, at most an hour |
| `robots.txt` can't be read because the server is broken | we don't fetch anything from there. "Don't know" isn't "allowed" |
| A page is endless, or unpacks to gigabytes | cut off at 2 MB or 20 seconds, and skipped |
| Two workers find the same link | the unique index keeps one |

## 8. Scaling further

1. **Split the hosts over machines** (hash of the host). Each has its own frontier, and politeness needs no coordination.
2. **Page text to object storage**, Postgres keeps the address.
3. **Idle hosts out of the way**: the claim checks every free host for due URLs. With millions of hosts, keep "the
   first due URL" on the host row.
4. **A DNS cache**: at 400/s, lookups become the slowest part.
5. **A real search index** (Elasticsearch), and PageRank instead of counting linking sites.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| The queue in Postgres | survives everything, easy to look into | slower than memory; enough for hundreds a second |
| Claim a site, not a page | polite without further rules | one site can never be crawled fast, even if it wouldn't mind |
| Links of copies aren't followed | most traps end by themselves | a link that is only on a copy is never found |
| No JavaScript | hundreds of pages a second on one machine | sites that build their pages in the browser look empty |
| Near copies by simhash | cheap at any size | unreliable for short texts |

## 10. Questions to expect

**Depth first or breadth first?** Breadth. Depth first follows one site into its archive before it has seen the front page of the next.

**How do you crawl a big news site often enough at one page a second?** That is 86,400 pages a day: enough, if you choose well. Its front page and its *sitemap* tell you what is new.
For more, you need an agreement with the site.

**How would you divide the work over 100 machines?** By a hash of the site name. All of a site's state (pause, robots, queue) is then on one machine. Links to other sites are sent to the machine
they belong to, in batches.

**Is a Bloom filter needed?** For a billion addresses it takes about 1.2 GB for 1% errors, and answers "definitely new" without a disk. The errors go in one direction: 1% of new addresses
would be taken for known, so check those in the database.

**Is this legal?** `robots.txt` is a request, not a law, and following it is the minimum. Copyright, terms of use and personal data are further questions, and not technical ones.

**How do you see that it is healthy?** Pages a second, the share of errors per site, how late due pages are, and the share of copies. A sudden rise in copies usually means a new trap.

## 11. Run

Needs Postgres. No Redis.

```bash
bin/setup --skip-server
bin/rails server          # :8108, also serves three fake websites
bin/crawl 10              # second terminal: 10 threads
bin/rails demo:crawl      # third: crawls the fake sites and reports
bundle exec rspec
```

The fake sites have a trap, copies, a broken page, a redirect, a forbidden folder and links into the private network
([`fake_sites_controller.rb`](app/controllers/fake_sites_controller.rb)). To crawl a real site, `POST` it to `/v1/seeds`,
and pick one you're allowed to crawl.

To read the code: [`visit.rb`](app/services/visit.rb) is one step from start to end, then [`frontier.rb`](app/services/frontier.rb), [`simhash.rb`](app/services/simhash.rb)
and [`safe_address.rb`](app/services/safe_address.rb).
