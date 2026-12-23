# Notification service ("Design a notification system")

Calling an email API is one line. The questions that make this a system-design interview: how do you not lose a
notification when a worker dies? How do you not send it twice? How does a login code stay fast while a campaign goes
to a million people? And what do you do when the provider itself is down?

**In one minute:** an accepted notification is a row in Postgres, one per channel, with a time at which it is due. A dispatcher
moves what is due to Redis queues, and workers check the rules, call the provider and write down the result. A worker that dies is noticed
because its lease runs out. A message isn't sent twice, because the provider gets the same key at every try, and after a
timeout only that same provider is asked again.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [design](#3-high-level-design) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) ·
[scaling](#8-scaling-further) · [trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**

- Other services send a template to a user by email, SMS or push, now or at a set time.
- Users switch categories off, and have quiet hours. At most 3 marketing messages a day.
- Campaigns to every user.
- Say what became of each message, also when the provider reports it hours later.

**How well**

- **An accepted notification is never lost**, and a retry never sends it twice.
- Login codes arrive in seconds, whatever else is going on.
- Survive a provider that is down, slow, or silent.
- Whoever calls us never waits for a provider.

"Never lost" and "never twice" can't both be had for certain across a network (see [6.2](#62-not-twice-deliver_jobrb)). Where they collide, this design prefers not twice, and says so.

Out of scope: a template editor, an in-app inbox, open and click tracking. The providers are fakes
([`providers.rb`](app/services/providers.rb)) that can be told to fail.

## 2. Estimates

10M users, 5 notifications a day each:

| | |
|---|---|
| Notifications | 50M a day ≈ 600/s, about 3,000/s at peak |
| One campaign to everybody | 10M rows. At 1,000/s that takes **almost 3 hours** |
| Rows | 50M × ~500 bytes = 25 GB a day: keep 30 to 90 days, partitioned by day |

Three more numbers that shape the design:

**Workers.** A call to a provider takes about 200 ms, nearly all of it waiting. 3,000 a second × 0.2 s = **600 calls at the same time**. When the provider gets slow, 2 s for each call, it would be 6,000. So a slow
provider is worse than a dead one: it eats all the threads. That's why there is a timeout, a breaker, and separate threads for what is urgent.

**Writes.** Each delivery is written five times: saved, queued, claimed, "I'm asking mailpost now", sent. 3,000 a second are 15,000 writes a second. Postgres can do that with batches and good disks, but it
is the first thing that gets tight.

**The provider's limit.** 10M emails at 100 a second, the limit of our first provider here, take 28 *hours*. Nobody's servers matter then. You need a higher limit, or a second provider, or you start the day before.

What that means: a campaign and a login code can't stand in the same line, and the limit is usually **the provider's
rate limit**, not our servers.

## 3. High-level design

```mermaid
flowchart TB
    svc["Other services"]
    api["Rails API"]
    pg[("PostgreSQL<br/>notifications, deliveries")]
    disp["DispatchJob<br/>every 5 s, and on each request"]
    q[("Redis queues<br/>critical / default / bulk")]
    w["DeliverJob<br/>rules, rate limit, breaker"]
    prov["Email, SMS and<br/>push providers"]

    svc -- "POST, Idempotency-Key" --> api
    api -- "one transaction" --> pg
    api -- "202" --> svc
    pg -- "what's due?" --> disp
    disp --> q --> w
    w --> prov
    w -- "sent / retry at / dead" --> pg
    prov -- "signed receipt" --> api
```

**Postgres is the queue, Redis only holds what's due right now.** Lose all of Redis and nothing is lost: every
unfinished delivery is a row with a `due_at` or a `leased_until`.

| Part | Its one job | If it is gone |
|---|---|---|
| API | save, and say "I have it" | callers get no `202` and keep the message themselves |
| Postgres | remember | nothing works. The one thing that needs a replica |
| Dispatcher | "what is due now?" | messages wait. Any number may run |
| Redis | a short list of work for right now | messages wait |
| Workers | rules, call, result | the lease ends, others go on |
| Providers | the last mile | the other one, or wait |

### Sending a login code

```mermaid
sequenceDiagram
    participant A as Auth service
    participant R as Rails API
    participant P as Postgres
    participant Q as Redis
    participant W as Worker
    participant S as SMS provider
    A->>R: POST /v1/notifications, Idempotency-Key
    R->>P: notification + delivery (pending), COMMIT
    R-->>A: 202
    R->>Q: wake up the dispatcher
    Q->>P: due? set "queued", lease 15 min
    Q->>W: deliver 7c…
    W->>P: claim it: "sending", claims = 1, lease 2 min
    W->>W: expired? allowed? provider free?
    W->>S: send, key 7c…
    S-->>W: accepted
    W->>P: "sent", if claims is still 1
    S-->>R: later: signed receipt "delivered"
```

The `202` comes after the commit and before the sending. That is the promise: *I have it*, not *it arrived*.

### The life of a delivery

```mermaid
stateDiagram-v2
    [*] --> pending
    pending --> queued: due, dispatched
    queued --> sending: a worker claims it
    sending --> sent: provider accepted
    sending --> pending: failed, quiet hours, throttled
    sending --> skipped: opted out, expired, over the cap
    sending --> bounced: address doesn't exist
    sending --> dead: 6 failures, dead workers included
    queued --> pending: lease ran out
    sending --> pending: lease ran out
    sent --> delivered: receipt
    sent --> bounced: receipt
    dead --> pending: retried by a person
```

## 4. API

The contract is [`docs/openapi.yaml`](docs/openapi.yaml); with the server running, open <http://localhost:8106/docs>.

| | |
|---|---|
| `POST /v1/notifications` | Send. 202 = saved, not yet delivered |
| `GET /v1/notifications/:id` | What became of it, per channel |
| `GET`/`PUT /v1/users/:id/preferences` | Opt in and out |
| `POST /v1/campaigns`, `GET /v1/campaigns/:id` | Send to everyone, watch progress |
| `GET /v1/dead-letters`, `POST …/:id/retry` | What we gave up on |
| `POST /v1/receipts/:provider` | Called by providers |

```
POST /v1/notifications            Idempotency-Key: login-8841
{"user_id": 1, "template": "login_code", "data": {"code": "493021"}}

202 {"id": 12, "template": "login_code", "deliveries": [{"id": "7c…", "channel": "sms", "status": "pending", …}]}
```

Later, `GET /v1/notifications/12` says what became of it:

```
200 {"id": 12, …, "deliveries": [
  {"id": "7c…", "channel": "email", "status": "delivered", "failures": 0, "sent_at": "…"},
  {"id": "9a…", "channel": "push",  "status": "skipped",   "reason": "no_address"}]}
```

| Answer | Means | The caller |
|---|---|---|
| `202` | saved | done |
| `200` | the same `Idempotency-Key` with the same content: here is the first one | done |
| `409 idempotency_key_reused` | the same key, but other content | has a bug. Sending the first or the second would both be a guess |
| `422 missing_data` | the template needs more | has a bug |
| no answer, or `5xx` | nobody knows | sends it again with the same key |

**Receipts** come from outside, so anyone could send them. The provider signs the time and the body (`HMAC(secret, "timestamp.body")`), and we refuse what is wrong or older than 5 minutes. A repeated receipt changes nothing. One
for a message that we don't know gets `204` too, because trying again wouldn't help.

A template that needs `code` and doesn't get it answers `422` at once. An error here reaches the developer who made it; an error in the
worker an hour later reaches nobody.

## 5. Data model

[`create_notification_tables.rb`](db/migrate/20261222000001_create_notification_tables.rb)

```mermaid
erDiagram
    clients ||--o{ notifications : sends
    users ||--o{ notifications : receives
    users ||--o{ preferences : ""
    templates ||--o{ notifications : ""
    campaigns ||--o{ notifications : "fans out to"
    notifications ||--|{ deliveries : "one per channel"
    notifications {
        text idempotency_key "unique per client"
        jsonb data "fills the template"
    }
    deliveries {
        text status
        timestamp due_at "not before"
        timestamp expires_at "not after"
        timestamp leased_until "presumed dead after"
        int claims "fencing token"
        int failures
        text provider "whom to ask again"
    }
    campaigns {
        bigint cursor "last user handled"
    }
    templates {
        text category "security, transactional, marketing"
        text priority "critical, default, bulk"
        text_array channels
        int ttl_seconds "a code is useless after 5 minutes"
    }
    users {
        text email
        text phone
        text push_token
        text time_zone
        int quiet_from "hour, in their zone"
        int quiet_to
    }
```

One row per **channel**, because the email can fail while the push succeeds.

| Index | Which question it answers |
|---|---|
| `deliveries (priority, due_at) WHERE status = 'pending'` | "what's due?", every 5 seconds. Partial: millions of sent rows aren't in it |
| `deliveries (leased_until) WHERE status IN ('queued','sending')` | "whose worker died?" |
| `deliveries (notification_id, channel)` unique | one per channel, never two |
| `notifications (client_id, idempotency_key)` unique | the caller sent it again |
| `notifications (campaign_id, user_id)` unique | nobody gets a campaign twice, even if the batch job has a bug |

**The caller says what, the template says how.** A service sends "login_code to user 1". Which channels, how urgent, and which rules apply is written in the template. Otherwise every team would
decide for itself that its message is critical.

One row through a bad day. An email, sent at 9:00:00:

| Time | What happens | `status` | `due_at` | `leased_until` | `claims` | `failures` | `provider` |
|---|---|---|---|---|---|---|---|
| 9:00:00 | accepted | pending | 9:00:00 | | 0 | 0 | |
| 9:00:00 | dispatched | queued | | 9:15:00 | 0 | 0 | |
| 9:00:01 | worker 1 claims it, calls mailpost | sending | | 9:02:01 | 1 | 0 | mailpost |
| 9:00:01 | 503: surely not sent | pending | 9:00:04 | | 1 | 1 | *empty again* |
| 9:00:05 | worker 2, mailpost again | sending | | 9:02:05 | 2 | 1 | mailpost |
| 9:00:15 | no answer for 10 s: maybe sent | pending | 9:00:22 | | 2 | 2 | **mailpost** |
| 9:00:25 | worker 3 asks mailpost, with the same key | sending | | 9:02:25 | 3 | 2 | mailpost |
| 9:00:25 | "I have that one already" | sent | | | 3 | 2 | mailpost |

Everything that anybody needs to go on is in the row. No worker has to remember anything, and that's why any of them may die.

`preferences` only holds what differs from "everything on". 10 million users who never opened that page need no rows.

## 6. Deep dives

### 6.1 Never lost: [`accept_notification.rb`](app/services/accept_notification.rb), [`dispatch_job.rb`](app/jobs/dispatch_job.rb)

"Save the row, then `perform_async`" has a hole: die in between and the row is there but nobody sends it. So the row
**is** the job. `DispatchJob` asks "what's due?" and pushes that to Redis. That one loop also gives you scheduled
sending, quiet hours, retries and crash recovery: they're all just a `due_at`.

Claimed rows get a **lease**. A worker that dies never says so, but its lease runs out and the row is dispatched again.
`FOR UPDATE SKIP LOCKED` lets several dispatchers run without giving out the same row twice.

| We die | What is left | Who goes on |
|---|---|---|
| before the commit | nothing, and no `202` | the caller sends it again |
| after the commit | a `pending` row | the next dispatcher, 5 seconds later at most |
| after "queued" is saved, before Redis has it | a `queued` row with a lease | after 15 minutes: `pending` again |
| before the call | `sending`, 2 minutes | after that, a retry |
| during the call | `sending`, and the provider's name | a retry at that provider |
| after the call, before we wrote "sent" | the same | the provider says "I have it already" |

**How long should a lease be?** Too short, and work is given out twice while the first one is still at it. Too long, and a dead worker's message waits. There are two, because the two situations differ: 2 minutes for sending (a call
takes 10 seconds at most), and 15 minutes for waiting in a queue (up to 5,000 jobs may stand in front).

The 15 minutes have a price. If Redis dies in the very moment between "queued" and the push, a login code is lost: it is valid for 5 minutes only. The user asks for a new one. For a bank I would give `critical` a lease of its own, of 30 seconds.

**A message that kills its worker.** Some input makes a library crash the whole process. The lease ends, another worker takes it, and dies as well. That used to go on for ever, because only *answers* counted as failures. Now a
worker that is lost while sending counts as one too, and after six the message is a dead letter with the reason "the worker died". A queue without such a limit has no defence against a single bad message
(a **poison message**).

### 6.2 Not twice: [`deliver_job.rb`](app/jobs/deliver_job.rb)

Exactly-once doesn't exist across a network. What works is **at-least-once, plus making repeats harmless**:

1. The caller retries → `Idempotency-Key`, a unique index.
2. The same job runs twice → the claim is one `UPDATE … WHERE status = 'queued'`. One wins.
3. A slow worker wakes up after its lease ran out → every write says `WHERE claims = <mine>`. `claims` only goes up, so
   the old worker's write matches nothing. That's a **fencing token**.
4. The provider got it but we never heard → we send the delivery id as *its* idempotency key.

Why the number in point 3 is needed, step by step:

```mermaid
sequenceDiagram
    participant W1 as Worker 1
    participant P as Postgres
    participant W2 as Worker 2
    W1->>P: claim it → claims = 1
    Note over W1: stands still for 3 minutes (garbage collection, a full CPU, a sleeping laptop)
    Note over P: the lease ends, back to pending
    W2->>P: claim it → claims = 2
    W2->>P: "sent", WHERE claims = 2 → 1 row
    Note over W1: wakes up, and has no idea that time has passed
    W1->>P: "failed", WHERE claims = 1 → 0 rows. Ignored
```

Worker 1 can't check the clock before it writes: it could fall asleep between the check and the write. Only the place where the write arrives can decide.

But the provider doesn't know our numbers. Worker 1 could wake up *before* its call and send what worker 2 had already sent through another provider. That was a hole here. Now the note "I'm asking mailpost" has the same
condition, and whoever no longer owns the row doesn't call. What stays is the tiny gap between that write and the call. No one can close it, because the provider would have to take part.

Point 4 only works at the **same provider**. That's why a timeout and a 503 are handled differently:

| Answer | Did it arrive? | Next |
|---|---|---|
| "No such number" | No, and it never will | `bounced`, no retry |
| 503, connection refused | No | Retry, any provider |
| Timeout | **Maybe** | Retry, only this provider |

A mistake that was in this app: first try, timeout; second try, 503. A 503 means "surely not", so the third try went to
the other provider, and the user got two messages. But the 503 was about the **second** try. The first one is still a maybe. So a
delivery remembers its unanswered call until that same provider gives an answer.

The price is written in the table: if the provider stays down, this one message waits and may end as a dead letter,
although another provider is free. For a login code you could decide the other way: two codes are better than none.

### 6.3 Login codes stay fast: [`sidekiq.yml`](config/sidekiq.yml)

```mermaid
flowchart TB
    subgraph shared["5 threads"]
        d["default, picked 5 times as often"]
        b["bulk"]
    end
    subgraph own["3 threads, for nothing else"]
        c["critical"]
    end
    pg[("due in Postgres")]
    pg -- "login codes" --> c
    pg -- "orders, invoices" --> d
    pg -- "campaigns" --> b
```

`critical` has **its own threads** (a Sidekiq capsule). Queue weights aren't enough: they decide what's picked next,
but if every thread is waiting on a slow bulk call, nothing gets picked.

The dispatcher also stops at 5,000 jobs per queue. Otherwise a big campaign fills Redis, the last jobs outlive their
lease, get pushed again, and the queue grows forever. This is **backpressure**: the rest waits in Postgres.

In numbers: a million emails at 100 a second need almost 3 hours. In a full queue the last one would wait 3 hours, but its lease ends after 15 minutes. It would be pushed a second time, and a third, and most of
the work would be opening jobs that find nothing to do. With 5,000 in the queue, the last one waits 50 seconds.

What they still share is the provider. A campaign by *SMS* would use up the same 20 a second that login codes need. Here campaigns go by email. If that changes, critical messages need their own part of the limit, or their own provider.

### 6.4 When a provider is down

- **Backoff with jitter** ([`Delivery.backoff`](app/models/delivery.rb)): wait longer each time, at a random moment.
  Without the randomness, everything that failed together comes back together.

  After failure 1 it is up to 5 seconds, then up to 10, 20, 40 and 80. All six tries are over after two and a half minutes at most, plus the waiting for the dispatcher. That's for hiccups. A provider that is down for an hour is the
  breaker's job, because waiting for it doesn't use up tries.

```mermaid
stateDiagram-v2
    Closed --> Open : 5 failures in a row
    Open --> HalfOpen : 30 seconds later
    HalfOpen --> Closed : the one test call works
    HalfOpen --> Open : it fails
    note right of Closed : normal, every call goes out
    note right of Open : no calls, use the other provider
```

- **Circuit breaker** ([`breaker.rb`](app/services/breaker.rb)): after 5 failures in a row, stop calling for 30
  seconds, then let **one** call test it. Email and SMS switch to a second provider meanwhile.
  Only silence and "503" count as failures. "No such number" is a *good* sign: the provider works, the number doesn't. If that counted, five wrong numbers in a row would switch off a healthy provider.
- **Rate limit** ([`throttle.rb`](app/services/throttle.rb)): a token bucket per provider, shared by all workers. mailpost: 100 tokens at most, 100 new ones a second. Going over isn't free: the provider answers
  with errors, and those would open the breaker.
- **Dead letters**: after 6 failures a person decides.

Being throttled or having no provider isn't the message's fault, so it doesn't count as a failure.

What each kind of trouble does to a message:

| Trouble | Counts as a failure | Next try | Which provider |
|---|---|---|---|
| throttled | no | as soon as a token is free, plus up to a second | any |
| no provider free | no | in 30 seconds | any |
| 503 | yes | backoff | any, unless an older call is still unanswered |
| timeout | yes | backoff | only this one |
| the worker died | yes | when the lease ends | only the one that it was asking |
| quiet hours | no | in the morning | any |

### 6.5 The rules are checked last: [`policy.rb`](app/services/policy.rb)

Right before sending, not when the request comes in. Hours can pass, and someone who unsubscribed in the meantime must
not get it. A login code has an expiry: late is worse than never. Security messages skip opt-outs, quiet hours and caps.

The order matters:

| # | Question | If so | For whom |
|---|---|---|---|
| 1 | too late? | skipped | all |
| 2 | no address for this channel? | skipped | all |
| 3 | a security message? | **send**, nothing below counts | |
| 4 | opted out? | skipped | transactional, marketing |
| 5 | quiet hours? | wait until they end | transactional, marketing |
| 6 | had 3 already in 24 hours? | skipped | marketing |

The cap comes last because asking *uses up* a place. If it came before the quiet hours, a message that is put off until morning would have cost one of the three. And because the place is remembered under the delivery's id, a
retry finds its own place and doesn't take a second. (It counts per channel: a campaign by email and push uses two.)

**Quiet hours, worked out.** Ana lives in Jakarta, quiet from 22 to 7. It is 16:00 UTC.

1. In her zone it's 23:00. From 22 to 7 crosses midnight, so "quiet" means: 22 or later, *or* before 7. 23 is.
2. The end is the next 7:00 in Jakarta, which is 0:00 UTC. That becomes the new `due_at`.
3. At 0:00 UTC all the rules are asked again. She may have opted out during the night.

Store the zone's *name* (`Asia/Jakarta`), never "+7". Where clocks change in summer, a fixed number is wrong for half the year.

### 6.6 Campaigns: [`campaign_batch_job.rb`](app/jobs/campaign_batch_job.rb)

1,000 users at a time. The new rows and the `cursor` commit **together**, so a crash continues exactly where it stopped.

```mermaid
sequenceDiagram
    participant J as CampaignBatchJob
    participant P as Postgres
    participant Q as Redis
    J->>P: lock the campaign, cursor = 2000
    J->>P: users with id > 2000, the next 1,000
    J->>P: 1,000 notifications, their deliveries, cursor = 3000
    J->>P: COMMIT
    J->>Q: next batch, please
    Note over J,Q: died before this line? ResumeCampaignsJob<br/>finds a campaign that hasn't moved for a minute
```

- **Why not one job per user?** 10 million jobs in Redis, before the first email goes out, and no answer to "how far are we?".
- **Why not one big `INSERT … SELECT`?** One transaction for hours. If it breaks at 99%, everything is undone.
- **Why `id > cursor` and not `OFFSET`?** `OFFSET 9,000,000` reads nine million rows to skip them. And when a user is deleted meanwhile, everybody moves up by one, and somebody is left out.
- Users who sign up while it runs have a higher id, so they get it too. To avoid that, remember the highest id at the start.

### 6.7 Every lock and atomic step

| Where | What | Protects against |
|---|---|---|
| `DispatchJob` | `FOR UPDATE SKIP LOCKED` | two dispatchers, one row |
| `DeliverJob#claim` | conditional `UPDATE` | the same job running twice |
| `DeliverJob#finish`, and before each call | `WHERE claims = mine` | a worker that wakes up late |
| `CampaignBatchJob` | row lock on the campaign | two workers, same batch |
| Cap, throttle, breaker | Lua script in Redis | two workers, one slot |
| Idempotency, campaign + user | unique index | anything that got past the above |

### 6.8 Receipts and templates

**A receipt can be faster than we are.** The provider sends "delivered" while our worker is still writing "sent". So a receipt is also accepted in the state `sending`, and the worker's later "sent" finds no row in that state and
changes nothing. A state that only moves forward doesn't care in which order the news arrives.

**`sent` isn't `delivered`.** `sent`: the provider took it. `delivered`: it says that the phone or the mail server has it. Nobody can say "read". Keep them apart, or you'll tell a customer "it was delivered" when nobody knows.

**Templates are checked at the door.** `{{code}}` without a `code` is refused with `422`. The text is filled in only when it is sent, so a typo that is corrected in the morning is also right in messages that wait until then.

### 6.9 The demo in numbers

`bin/rails demo:run` on this laptop, with real processes:

| | |
|---|---|
| A login code | sent after 0.2 s |
| The same request twice | one notification |
| The provider takes it, but never answers | sent after 1.3 s with one failure, **one** SMS on the phone |
| A login code in the middle of a campaign to 2,500 | 0.2 s, the same as without one |
| The campaign | about 60 emails a second, though mailpost allows 100 |

The last line is honest and worth a thought. A throttled message goes back to Postgres, and comes again with the next round of the dispatcher, up to 5 seconds later. In between, tokens are left over that nobody uses. It is simple, and no thread waits.
To get closer to 100, the dispatcher would hand out only as many as the provider takes, instead of 5,000 at a time.

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| We die after saving, before queueing | the dispatcher finds the row within 5 seconds |
| A worker dies while sending | its lease ends after 2 minutes, and the same provider gets the same key |
| One message crashes every worker | after 6 it is a dead letter |
| A worker freezes and wakes up | it may neither call nor write any more |
| A provider is slow, but answers | threads fill up with waiting. Its queue grows, login codes have their own threads. This is the case to test for |
| Redis is down | requests are still accepted. Nothing goes out until it is back |
| Redis loses everything | what was queued comes back when its 15-minute lease ends. The daily caps start again from zero |
| One email provider is down | the other takes over after 5 failures |
| All providers of a channel are down | deliveries wait. Login codes expire: nobody wants them in an hour |
| A campaign job crashes | it goes on after the last batch that was saved |
| The provider never sends a receipt | the delivery stays "sent": we know they took it, not that it arrived |
| Postgres is down | requests are refused, so the caller knows and can try again |

**What to watch**

| Number | Question behind it |
|---|---|
| age of the oldest `pending` delivery that is due, per priority | are we keeping up? The most important one. For `critical`: over 10 seconds, wake somebody |
| share of failures per provider | is somebody going down? |
| open breakers | is somebody down? |
| dead letters in the last hour | is something broken that no retry fixes? |
| `sent` without a receipt after an hour | do messages vanish behind the provider? |

The first one as a query. It uses the same partial index as the dispatcher:

```sql
SELECT priority, now() - min(due_at) AS behind
FROM deliveries WHERE status = 'pending' AND due_at <= now() GROUP BY priority;
```

## 8. Scaling further

1. **Partition `deliveries` by day** and drop old partitions. Deleting 50M rows a day would hurt more than inserting them.
2. **One dispatcher, always running**, instead of one job for each request. At 3,000 requests a second, 3,000 jobs a second ask "what's due?", and one every 100 ms would do.
3. **Split workers per channel**, so a slow SMS provider can't hold up email.
4. **Kafka instead of the Postgres queue**, at tens of thousands per second. You lose the easy "due later" and have to
   build it (delay topics), so not before you need it.
5. **Webhooks back to the calling service** instead of it polling.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| Postgres is the queue | nothing lost, and "due later" for free | several writes for each message. Fine up to some thousands a second |
| `202` before sending | fast, and providers can be down | the caller has to ask what became of it |
| Rules checked just before sending | an opt-out works at once | work for messages that are then thrown away |
| Pinned to one provider after a timeout | no doubles | may be late, or never arrive |
| One row per channel | clear state | 3 rows for one notification |

## 10. Questions to expect

**Can you guarantee exactly-once?** No. Between "the provider took it" and "we know that" a line can break. We send at least once and give the
provider a key to recognise repeats. If the provider ignores keys, choose per kind of message: maybe twice, or maybe never.

**Where do you start in an interview?** With the line between "accepted" and "sent". Then the row that is also the job, then the table with the three kinds of failure. Channels, templates and preferences are the easy part, and many people spend all their
time there.

**Isn't Postgres as a queue an anti-pattern?** It was, before `SKIP LOCKED`. Up to some thousands a second it is one system less to run, and the message and its state change in one transaction. With SQS or Kafka you get speed, and
the problem of keeping two systems in agreement.

**What would you do with SQS or RabbitMQ?** The same, really. Visibility timeout is the lease, the dead letter queue is `dead`, and the outbox is still needed: "save the row and send to the queue" are two systems, and you can die between them.

**How do you choose between "maybe twice" and "maybe never"?** Ask what each one costs. A login code twice: nothing. A payment reminder twice: annoying. "Your card was charged" twice: a call to support. So it belongs in the template, like the
priority.

**Why not call the provider in the request?** Then a slow provider makes our callers slow, and a crash in the middle leaves nobody responsible.

**How do you stop a mistake that sends to everyone?** A campaign is a row with a state, so it can be stopped between two batches. This app has no
stop button yet. Real teams also send to 1% first, and ask a second person above a certain size.

**How do you send "at 9:00 in the user's time zone"?** `due_at` per user, computed from their zone when the campaign is spread out. The rest stays as it is.

**How do you know that it works?** Age of the oldest due delivery per priority (the most important number), share of failures per provider, and open breakers. Counting
requests says nothing about whether anything arrives.

**A user gets ten notifications in a minute. Better?** Collect them: hold the first for a few minutes, add the others, send one. That is a `due_at` in the future and a key like
"comments on post 7".

## 11. Run

Needs Postgres and Redis (db `5`, tests `13`).

```bash
bin/setup --skip-server
bin/rails db:seed         # an API key, 3 templates, 2,500 users
bin/rails server          # :8106
bin/jobs                  # second terminal
bin/rails demo:run        # third: breaks a provider, then runs a campaign
bundle exec rspec
```

To read the code: [`accept_notification.rb`](app/services/accept_notification.rb), [`dispatch_job.rb`](app/jobs/dispatch_job.rb),
[`deliver_job.rb`](app/jobs/deliver_job.rb), then [`delivering_spec.rb`](spec/services/delivering_spec.rb).
