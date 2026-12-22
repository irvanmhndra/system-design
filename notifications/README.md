# Notification service ("Design a notification system")

Calling an email API is one line. The questions that make this a system-design interview: how do you not lose a
notification when a worker dies? How do you not send it twice? How does a login code stay fast while a campaign goes
to a million people? And what do you do when the provider itself is down?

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

## 5. Data model: [`create_notification_tables.rb`](db/migrate/20261222000001_create_notification_tables.rb)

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

### 6.3 Login codes stay fast: [`sidekiq.yml`](config/sidekiq.yml)

`critical` has **its own threads** (a Sidekiq capsule). Queue weights aren't enough: they decide what's picked next,
but if every thread is waiting on a slow bulk call, nothing gets picked.

The dispatcher also stops at 5,000 jobs per queue. Otherwise a big campaign fills Redis, the last jobs outlive their
lease, get pushed again, and the queue grows forever. This is **backpressure**: the rest waits in Postgres.

### 6.4 When a provider is down

- **Backoff with jitter** ([`Delivery.backoff`](app/models/delivery.rb)): wait longer each time, at a random moment.
  Without the randomness, everything that failed together comes back together.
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

### Every lock and atomic step

| Where | What | Protects against |
|---|---|---|
| `DispatchJob` | `FOR UPDATE SKIP LOCKED` | two dispatchers, one row |
| `DeliverJob#claim` | conditional `UPDATE` | the same job running twice |
| `DeliverJob#finish` | `WHERE claims = mine` | a worker that wakes up late |
| `CampaignBatchJob` | row lock on the campaign | two workers, same batch |
| Cap, throttle, breaker | Lua script in Redis | two workers, one slot |
| Idempotency, campaign + user | unique index | anything that got past the above |

## 7. Scaling further

1. **Partition `deliveries` by day** and drop old partitions. Deleting 50M rows a day would hurt more than inserting them.
2. **Split workers per channel**, so a slow SMS provider can't hold up email.
3. **Kafka instead of the Postgres queue**, at tens of thousands per second. You lose the easy "due later" and have to
   build it (delay topics), so not before you need it.
4. **Webhooks back to the calling service** instead of it polling.

## 8. Run

Needs Postgres and Redis (db `5`, tests `13`).

```bash
bin/setup --skip-server
bin/rails db:seed         # an API key, 3 templates, 2,500 users
bin/rails server          # :8106
bin/jobs                  # second terminal
bin/rails demo:run        # third: breaks a provider, then runs a campaign
bundle exec rspec
```
