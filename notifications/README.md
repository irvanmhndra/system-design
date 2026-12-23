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

- Other services send a template to a user by email, SMS or push, now or at a set time.
- **An accepted notification is never lost**, and a retry never sends it twice.
- Login codes arrive in seconds, whatever else is going on.
- Users switch categories off, and have quiet hours. At most 3 marketing messages a day.
- Campaigns to every user.
- Survive a provider that is down, slow, or silent.

Out of scope: a template editor, an in-app inbox, open and click tracking. The providers are fakes
([`providers.rb`](app/services/providers.rb)) that can be told to fail.

## 2. Estimates

10M users, 5 notifications a day each:

| | |
|---|---|
| Notifications | 50M a day ≈ 600/s, about 3,000/s at peak |
| One campaign to everybody | 10M rows. At 1,000/s that takes **almost 3 hours** |
| Rows | 50M × ~500 bytes = 25 GB a day: keep 30 to 90 days, partitioned by day |

What that means: a campaign and a login code can't stand in the same line, and the limit is usually **the provider's
rate limit**, not our servers.

## 3. High-level design

```mermaid
flowchart LR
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
    sending --> dead: 6 failures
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
```

One row per **channel**, because the email can fail while the push succeeds.

| Index | Which question it answers |
|---|---|
| `deliveries (priority, due_at) WHERE status = 'pending'` | "what's due?", every 5 seconds. Partial: millions of sent rows aren't in it |
| `deliveries (leased_until) WHERE status IN ('queued','sending')` | "whose worker died?" |
| `deliveries (notification_id, channel)` unique | one per channel, never two |
| `notifications (client_id, idempotency_key)` unique | the caller sent it again |
| `notifications (campaign_id, user_id)` unique | nobody gets a campaign twice, even if the batch job has a bug |

`preferences` only holds what differs from "everything on". 10 million users who never opened that page need no rows.

## 6. Deep dives

### 6.1 Never lost: [`accept_notification.rb`](app/services/accept_notification.rb), [`dispatch_job.rb`](app/jobs/dispatch_job.rb)

"Save the row, then `perform_async`" has a hole: die in between and the row is there but nobody sends it. So the row
**is** the job. `DispatchJob` asks "what's due?" and pushes that to Redis. That one loop also gives you scheduled
sending, quiet hours, retries and crash recovery: they're all just a `due_at`.

Claimed rows get a **lease**. A worker that dies never says so, but its lease runs out and the row is dispatched again.
`FOR UPDATE SKIP LOCKED` lets several dispatchers run without giving out the same row twice.

### 6.2 Not twice: [`deliver_job.rb`](app/jobs/deliver_job.rb)

Exactly-once doesn't exist across a network. What works is **at-least-once, plus making repeats harmless**:

1. The caller retries → `Idempotency-Key`, a unique index.
2. The same job runs twice → the claim is one `UPDATE … WHERE status = 'queued'`. One wins.
3. A slow worker wakes up after its lease ran out → every write says `WHERE claims = <mine>`. `claims` only goes up, so
   the old worker's write matches nothing. That's a **fencing token**.
4. The provider got it but we never heard → we send the delivery id as *its* idempotency key.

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

`critical` has **its own threads** (a Sidekiq capsule). Queue weights aren't enough: they decide what's picked next,
but if every thread is waiting on a slow bulk call, nothing gets picked.

The dispatcher also stops at 5,000 jobs per queue. Otherwise a big campaign fills Redis, the last jobs outlive their
lease, get pushed again, and the queue grows forever. This is **backpressure**: the rest waits in Postgres.

### 6.4 When a provider is down

- **Backoff with jitter** ([`Delivery.backoff`](app/models/delivery.rb)): wait longer each time, at a random moment.
  Without the randomness, everything that failed together comes back together.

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
- **Rate limit** ([`throttle.rb`](app/services/throttle.rb)): a token bucket per provider, shared by all workers.
- **Dead letters**: after 6 failures a person decides.

Being throttled or having no provider isn't the message's fault, so it doesn't count as a failure.

### 6.5 The rules are checked last: [`policy.rb`](app/services/policy.rb)

Right before sending, not when the request comes in. Hours can pass, and someone who unsubscribed in the meantime must
not get it. A login code has an expiry: late is worse than never. Security messages skip opt-outs, quiet hours and caps.

### 6.6 Campaigns: [`campaign_batch_job.rb`](app/jobs/campaign_batch_job.rb)

1,000 users at a time. The new rows and the `cursor` commit **together**, so a crash continues exactly where it stopped.

### 6.7 Every lock and atomic step

| Where | What | Protects against |
|---|---|---|
| `DispatchJob` | `FOR UPDATE SKIP LOCKED` | two dispatchers, one row |
| `DeliverJob#claim` | conditional `UPDATE` | the same job running twice |
| `DeliverJob#finish` | `WHERE claims = mine` | a worker that wakes up late |
| `CampaignBatchJob` | row lock on the campaign | two workers, same batch |
| Cap, throttle, breaker | Lua script in Redis | two workers, one slot |
| Idempotency, campaign + user | unique index | anything that got past the above |

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| We die after saving, before queueing | the dispatcher finds the row within 5 seconds |
| A worker dies while sending | its lease ends after 2 minutes, and the same provider gets the same key |
| Redis is down | requests are still accepted. Nothing goes out until it is back |
| Redis loses everything | what was queued comes back when its 15-minute lease ends. The daily caps start again from zero |
| One email provider is down | the other takes over after 5 failures |
| All providers of a channel are down | deliveries wait. Login codes expire: nobody wants them in an hour |
| A campaign job crashes | it goes on after the last batch that was saved |
| The provider never sends a receipt | the delivery stays "sent": we know they took it, not that it arrived |
| Postgres is down | requests are refused, so the caller knows and can try again |

## 8. Scaling further

1. **Partition `deliveries` by day** and drop old partitions. Deleting 50M rows a day would hurt more than inserting them.
2. **Split workers per channel**, so a slow SMS provider can't hold up email.
3. **Kafka instead of the Postgres queue**, at tens of thousands per second. You lose the easy "due later" and have to
   build it (delay topics), so not before you need it.
4. **Webhooks back to the calling service** instead of it polling.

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
