# Rate limiter

"Design a rate limiter": how often may somebody call this? It protects from
password guessing, from a customer's endless loop, and from one customer using up
what all of them pay for. It runs before every request, so it has to be fast, and
it must not become the reason why everything is down.

The interesting parts:

- **Five algorithms** and what each gets wrong, side by side on one page.
- **Many processes, one limit.** Read, compare, write from three processes lets too
  many through. One Lua script in Redis decides in one step.
- **Several rules for one request**, all or nothing: what the second rule refuses
  doesn't use up the first.
- **Asking Redis less**: refusals from memory, and tokens taken in advance.
- **Redis goes away**: open, closed, or everyone counts alone, decided for each rule.
- **Who is asking?** Most limiters are walked around here, not in the algorithm.

**In one minute:** every request asks one Lua script in Redis: "may this caller do this now?" The script looks at all rules, and counts only if every one says yes. Around it are ways to ask less
(remember refusals, take tokens in advance) and a decision, made for each rule, about what happens when Redis doesn't answer.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [architecture](#3-architecture) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) · [scaling](#8-scaling-further) ·
[trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**

- Limit how often a caller, an address, an account or everybody together may do something.
- Limit how many slow things one caller has running at the same time.
- Other limits for other plans. New limits without a restart.
- Tell clients how much is left, and when to come back.
- Try a new rule out without refusing anybody.

**How well**

- **Fast**: it runs before every request, so a millisecond, not ten.
- **Exact enough** over all API processes together.
- **It must not be the reason why everything is down.**
- Hard to walk around.

**Left out on purpose:** stopping a real flood (that's the CDN's job), captchas, billing by use.

## 2. Estimates

100,000 requests a second, 10 million callers, two rules each:

| | |
|---|---|
| Questions for Redis | 100,000/s, one script each |
| What one Redis can do | some ten thousands of such scripts a second, on one core |
| Memory, token bucket | 10M callers × 2 rules × ~150 bytes = **3 GB** |
| Memory, sliding log with limit 1,000 | 1,000 × ~60 bytes = 60 KB **for each caller** |
| Time | one trip inside the data center: ~0.5 ms |

**What follows from this**

- One Redis isn't enough at this size. Either split callers over several, or ask less often. The leases below cut 4,800 questions to 155.
- Keep numbers, not lists, except for small limits.
- Idle callers cost nothing: every key has an end.

## 3. Architecture

```mermaid
flowchart TB
  C[client] --> A["API process<br/>which rules? who is it?"]
  A --> M{"known to have<br/>to wait?"}
  M -- yes --> R["429, Retry-After"]
  M -- no --> L{"tokens left<br/>from a lease?"}
  L -- yes --> G[action]
  L -- no --> S[("Redis<br/>check.lua, all rules at once")]
  S -- allowed --> G
  S -- refused --> R
  S -. "no answer" .-> F["what the rule says:<br/>allow, deny or local"]
```

One request with two rules, the second of which is full:

```mermaid
sequenceDiagram
  participant C as client
  participant A as API process
  participant R as Redis, check.lua
  C->>A: search
  A->>A: which rules? search (per caller), search-everyone
  A->>R: both rules at once
  Note over R: look: caller has 12 left, everyone has 0 left
  Note over R: one says no, so count nothing
  R-->>A: no, try again in 40 ms
  A->>A: remember it for 40 ms
  A-->>C: 429, Retry-After 1
  C->>A: search, 10 ms later
  A-->>C: 429, from memory. Redis isn't asked
```

| File | Job |
|---|---|
| [request_facts.rb](app/services/request_facts.rb) | who is asking |
| [rules.rb](app/services/rules.rb), [rule.rb](app/services/rule.rb) | read and check the rules file |
| [limiter.rb](app/services/limiter.rb) | memory, leases, Redis, fallback |
| [check.lua](app/services/check.lua) | the algorithms |
| [breaker.rb](app/services/breaker.rb) | stop asking a Redis that doesn't answer |

## 4. API

There is nothing to call: the limiter is a filter before every action. The demo's endpoints exist to have something to protect ([`docs/openapi.yaml`](docs/openapi.yaml)).

| | | |
|---|---|---|
| `GET` | `/api/fixed-window`, `/sliding-log`, `/sliding-window`, `/token-bucket` | the same limit, four algorithms |
| `GET` | `/api/search` | per caller with plans, and one for everybody |
| `GET` | `/api/report` | two at the same time |
| `POST` | `/api/login` | by address and by account |
| `GET` | `/v1/limits` | the rules, and what this process did |

```
GET /api/token-bucket
200  RateLimit-Limit: 10  RateLimit-Remaining: 7  RateLimit-Reset: 3

429  Retry-After: 4
{"error": {"code": "rate_limited", "message": "too many requests (demo-token-bucket); try again in 4 s"}}
```

`429` means "you, too often". `503` means "we can't count right now, and for this action that means no". The headers never tell about the limit for everybody: how full we are is our business.

## 5. Data model

No database. The rules are a file, the counters live in Redis. A rule:

```yaml
- name: search
  for: demo#search
  by: caller            # caller, ip, account or everyone
  algorithm: token_bucket
  limit: 60
  per: 1m
  burst: 20
  plans: { pro: { limit: 6000, burst: 500 } }
  without_redis: local  # allow, deny or local
```

The key is `rule : algorithm : window : digest of who`. Emails don't lie around in Redis, and a rule that changes its algorithm starts with a new key instead of misreading the old one.

| Algorithm | Redis type | Content | Disappears |
|---|---|---|---|
| fixed window | hash | number of the window, count | with the window |
| sliding window | hash | number of the window, count, count of the one before | after two windows |
| sliding log | sorted set | one entry per request, sorted by time | one window after the last request |
| token bucket | hash | tokens, time of the last look | when it would be full again |
| concurrency | sorted set | one entry per running request, sorted by when to give up on it | with the last one |

In the memory of each process: known refusals, leases and local buckets, each with a fixed number of entries.

## 6. Deep dives

### 6.1 The algorithms

A limit of 10 in 10 seconds. Somebody sends 10 at second 9.5 and 10 more at 10.2:

| | keeps | lets through | good for |
|---|---|---|---|
| fixed window | 1 number | **20** | rough quotas: "10,000 a day" |
| sliding log | the time of each request | 10, exact | small limits that matter: logins |
| sliding window | 2 numbers | 10, an estimate | nearly everything |
| token bucket | 2 numbers | 10, then one a second | APIs: how many on average, and how many at once |
| concurrency | who is running | 10 at the same time | slow, expensive work |

The sliding window takes the last window's count for the part of it that is still
in sight: 3 seconds into this window, 70% of the last one counts. That is wrong
when its requests all came at its start or its end, but never by more than the limit.

All five are in [check.lua](app/services/check.lua). The specs compare the four that
count over time with the simplest program that does the same, for random requests,
and check `Retry-After` too: at that moment it works, two milliseconds earlier it doesn't. (It once didn't: 0.1 + 0.2.)

**The sliding window in numbers.** Limit 10 in 10 seconds. The last window had 8 requests, this one has 3 so far, and it is 4 seconds old. The last 10 seconds are 4 seconds of this window and 6 of the
last one, so 60% of the last one counts: 3 + 8 × 0.6 = 7.8. There is room for 2 more.

**The token bucket in numbers.** 10 tokens in 10 seconds, at most 10. Nobody was here for a minute: the bucket has 10, not 60. Five requests at once leave 5. Three seconds later it's 8. Nothing runs in the background to
fill it, the new number is worked out when somebody asks.

### 6.2 Why a script

```
process A: GET count → 9          process B: GET count → 9
process A: 9 < 10, INCR → 10      process B: 9 < 10, INCR → 11
```

Redis runs one script at a time. It looks at all rules first and counts only when
every one says yes. It uses Redis's clock: those of the API machines differ.

### 6.3 Asking less

- **Refusals from memory.** Redis said "in 40 seconds". Until then the answer can't
  change, so nobody has to ask. The more somebody hammers, the less it costs.
- **Leases.** `lease: 20` takes 20 tokens at once and spends them here. In the demo,
  4800 requests needed 155 questions. The price: tokens that a process didn't use
  within a second are lost, so slightly too few get through, never too many.

Both have a fixed size. An attacker with a million addresses doesn't fill the memory.

### 6.4 When Redis is away

| `without_redis` | | here |
|---|---|---|
| `allow` | no limit | the default: a missing limit is better than no shop |
| `local` | each process counts for itself, with its share | search |
| `deny` | 503 | logins: guessing passwords is worse than waiting |

Frozen is worse than gone, because every request waits for the timeout. So it is
50 ms, and after three failures nobody asks for a second
([breaker.rb](app/services/breaker.rb)). Then one request tries, and the others go on
without; in that moment a few more than the limit get through.

After a restart, the connections in the pool are dead without knowing it. Each would
fail once and let one request through, so a dead one is opened again and asked again.

The breaker:

```mermaid
stateDiagram-v2
    [*] --> closed
    closed --> open : 3 failures in a row
    open --> trying : after 1 s, one request asks
    trying --> closed : Redis answered
    trying --> open : it didn't
```

### 6.5 Who is asking

- **An unknown API key isn't an identity.** Otherwise a made-up key for each request
  is a new limit for each request. It counts by address.
- **`X-Forwarded-For` is what the client says**, except for what our own proxies added
  at its end. Rails' `remote_ip` also believes `Client-IP`, from anybody; the first
  version here used it, and a spec got around every limit with that header.
- **IPv6**: one customer has 18 quintillion addresses, so the /64 counts.
- **Logins** count by address and by account: one address with many accounts, and many
  addresses with one account. `Ann@X.com ` and `ann@x.com` are one. The price: somebody
  can lock Ann out for a while on purpose. Real ones ask for a captcha instead.
- **Rules are for actions, not paths.** `/api//login` and `/api/login.json` are other
  paths and the same action.

### 6.6 The demo

`ruby script/demo.rb`: three API processes, 24 clients. One run:

```
ok   exact: 2400 requests to 3 processes, limit 500, let through 500
ok   rate: 200 a second and 100 at once, 43492 asked in 5 s, let through 1099 (at most 1100)
ok   leased: limit 3000, 4800 asked, let through 3000, Redis was asked 155 times
ok   Redis frozen: all 24666 let through, half of them within 2.7 ms, slowest 60 ms
ok   Redis answers again: 5 of 120 let through, limit 5
ok   Redis gone, each process counts for itself: 300 of 720 let through, limit 300
ok   Redis gone, login is closed: 120 of 120 got 503
```

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| Redis is gone | each rule does what it says. `deny` answers `503`, `allow` and `local` go on |
| Redis hangs | the first three requests wait 50 ms, then the same |
| Redis restarts empty | everybody has a full limit again. For most rules nobody minds |
| An API process dies | its leases are lost: slightly too few get through for a second |
| It dies during a slow report | that place stays taken until the rule's time is over |
| A mistake in the rules file | the new file is refused, the old rules stay |
| The clocks of the API machines differ | nothing, only Redis's clock counts |

## 8. Scaling further

- **It starts earlier.** A flood has to stop at the CDN or the load balancer; here each
  refused request still costs a Ruby process a moment. Both are needed: only the
  application knows accounts and plans.
- **Several Redis servers**, split by caller. The rules of one request have different
  keys, so one script can't see them all in a cluster; `{caller}` in the key keeps
  them together, except for the counter for everyone. That one needs leases.
- **Several regions**: each has its own counters and a part of the limit. An exact limit
  around the world would cost a trip around the world for each request.
- **A failover loses counters**, because replicas are a little behind. Nobody minds.
- **Fairness.** With one limit for everyone, one loud customer can use it up. Each needs
  their own below it, as search has here.
- **Cost by work**, not by request: some count rows, or tokens of a language model, and
  correct the estimate afterwards.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| Counters in Redis | one limit over all processes | a trip over the network for each request, and something that can fail |
| All rules in one script | all or nothing | in a cluster, all keys must be on one server |
| Remember refusals | attackers cost little | none, a refusal can't become a yes earlier. Except for "at the same time" limits, so those aren't remembered |
| Leases | far fewer questions | tokens are lost when they aren't used |
| `allow` by default | Redis is no reason to be down | no limit during that time |
| Rules for actions | no way around through odd paths | must run inside the application, after routing |

## 10. Questions to expect

**Which algorithm would you take?** Token bucket for APIs, because people think in "so many on average, so many at once". Sliding window when only one number is wanted. Sliding log for logins.

**What is wrong with the fixed window?** Twice the limit around the border. For "10,000 a day" that doesn't matter.

**`INCR` is atomic. Why a script?** `INCR` and then `EXPIRE` are two commands: die in between, and the counter stays forever. And with two rules you have counted the first one before you know what the second one says.

**How do you limit in several regions?** Give each region a part of the limit, and move parts around now and then. An exact number needs one place to ask, and that place is far away for somebody.

**Client side: what does a good client do after a 429?** It waits for `Retry-After` and adds a little random time. Without that, all refused clients come back at the same moment.

**Where in the system?** At the edge for floods and addresses, in the API for accounts and plans. Both.

## 11. Run

Needs only Redis.

```bash
cd rate-limiter
bin/setup --skip-server
bin/rails server           # :8120
bundle exec rspec
ruby script/demo.rb        # three API processes and a Redis of its own (ports 8121-8125)
```

Open http://localhost:8120 and press "Use both sides of a window". `/docs` shows
the API (development only). The rules are in [config/limits.yml](config/limits.yml);
change them while it runs.

To read the code: [check.lua](app/services/check.lua), then [limiter.rb](app/services/limiter.rb). The [specs](spec/services/algorithms_spec.rb) compare each algorithm with a very simple one.
