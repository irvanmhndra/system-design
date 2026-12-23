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

```mermaid
flowchart LR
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

## Run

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

## The algorithms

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

### Why a script

```
process A: GET count → 9          process B: GET count → 9
process A: 9 < 10, INCR → 10      process B: 9 < 10, INCR → 11
```

Redis runs one script at a time. It looks at all rules first and counts only when
every one says yes. It uses Redis's clock: those of the API machines differ.

## Asking less

- **Refusals from memory.** Redis said "in 40 seconds". Until then the answer can't
  change, so nobody has to ask. The more somebody hammers, the less it costs.
- **Leases.** `lease: 20` takes 20 tokens at once and spends them here. In the demo,
  4800 requests needed 155 questions. The price: tokens that a process didn't use
  within a second are lost, so slightly too few get through, never too many.

Both have a fixed size. An attacker with a million addresses doesn't fill the memory.

## When Redis is away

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

## Who is asking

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

## The demo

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

## What a real one does differently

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
