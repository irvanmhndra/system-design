# Ticketmaster ("Design a ticket sale")

500,000 people want 20,000 seats at 10:00:00. Three things have to go right: nobody gets a seat twice, nobody pays for
a seat they don't get, and the site is still up at 10:01.

[`hotel-reservation`](../hotel-reservation/README.md) counts rooms ("12 left"). Here every seat is its own thing, and
everybody comes in the same second.

## 1. Requirements

- See which seats are free. Pick exact seats, or "2 together in section A".
- Seats are held for 8 minutes while you pay. Not paid: they go back.
- **A seat is never sold twice. Nobody is charged without getting the seats.**
- At most 4 tickets per person, also with several tabs open.
- A fair line when more people come than there are seats.

Out of scope: login (`bin/rails 'demo:token[ana]'`), resale, refunds, stopping bots (the line helps, but one person with
50 accounts is still 50 people here).

## 2. Estimates

| | |
|---|---|
| Arriving in the first minute | 500,000 ≈ 8,000/s |
| Looking at the seat map every 2 s | 250,000/s if everyone may look |
| Sales | 20,000 seats, 2 per order = **10,000 orders** in total |

The writes are nothing: Postgres does 10,000 orders in under a minute. The problem is the **crowd**. So: keep it
outside (a waiting room) and make looking cheap (a cached map).

## 3. High-level design

```mermaid
flowchart LR
    fans["500,000 people"]
    subgraph api["Rails API"]
        room["Waiting room<br/>100 at a time"]
        map["Seat map<br/>1 second old"]
        hold["Hold seats"]
        pay["Pay"]
    end
    redis[("Redis<br/>line, cached map")]
    pg[("PostgreSQL<br/>seats, orders")]
    gw["Payment company"]
    jobs["Sidekiq, every minute<br/>expire, settle"]

    fans --> room & map
    room -- "your turn" --> hold --> pay
    room & map --- redis
    map -- "one rebuild per second" --> pg
    hold & pay --> pg
    pay -- "charge, with a key" --> gw
    jobs --> pg
    jobs -- "what happened to this charge?" --> gw
```

### An order

```mermaid
stateDiagram-v2
    [*] --> pending: seats held, 8 minutes
    pending --> paying: pay. The seats can't expire now
    paying --> paid: charged
    paying --> pending: declined, or it never arrived
    pending --> expired: time is over
    pending --> cancelled
```

### Paying when the answer gets lost

```mermaid
sequenceDiagram
    participant C as Client
    participant A as Rails API
    participant P as Postgres
    participant G as Payment company
    C->>A: POST /v1/orders/7/pay
    A->>P: commit: order is "paying"
    A->>G: charge, key order-7-1
    G--xA: charged, but the answer is lost
    A-->>C: 202, still "paying"
    Note over A,G: a minute later, SettlePaymentsJob
    A->>G: what happened to order-7-1?
    G-->>A: succeeded
    A->>P: commit: order "paid", seats "sold"
```

## 4. API

The contract is [`docs/openapi.yaml`](docs/openapi.yaml); with the server running, open <http://localhost:8107/docs>.

| | |
|---|---|
| `GET /v1/events`, `/:id`, `/:id/seats` | Look around, no login needed |
| `POST`/`GET /v1/events/:id/queue` | Join the line; is it my turn? |
| `POST /v1/events/:id/orders` | Hold seats |
| `POST /v1/orders/:id/pay` | Pay. Safe to repeat |
| `GET /v1/orders`, `/:id`, `DELETE /v1/orders/:id` | Mine; give the seats back |

## 5. Data model: [`create_ticket_tables.rb`](db/migrate/20261222000001_create_ticket_tables.rb)

```mermaid
erDiagram
    events ||--o{ seats : has
    events ||--o{ orders : ""
    users ||--o{ orders : places
    orders |o--o{ seats : "holds or bought"
    seats {
        text section
        int row
        int number
        text status "available, held, sold"
        uuid order_id "one, or none"
        timestamp held_until "NULL while paying"
    }
    orders {
        text status
        int quantity
        timestamp expires_at
        int payment_attempt "part of the charge key"
    }
```

Every seat row exists before the sale. Selling is an **update** of a row that has room for exactly one order, so a
second sale has nowhere to go. A `tickets` table you insert into would need a unique index to get the same.

## 6. Deep dives

### 6.1 Holding seats: [`hold_seats.rb`](app/services/hold_seats.rb)

```sql
SELECT * FROM seats
WHERE id IN (1, 2) AND (status = 'available' OR (status = 'held' AND held_until <= now()))
FOR UPDATE SKIP LOCKED
```

Got 2 rows? They're yours. Got fewer? Roll back: all or nothing.

- **`SKIP LOCKED`**: if someone is taking the seat right now, it's as good as gone. With a normal `FOR UPDATE`,
  thousands of people wait in a row to hear "no", each with a database connection.
- It also can't deadlock (me A then B, you B then A), because nobody ever waits.
- **An expired hold is free in the query itself.** The cleanup job can be late or dead and it doesn't matter.
- "Best seats" picks at random from the first 20 places that fit. If everyone got *the* best one, all but one would fail.

### 6.2 Holding a seat in Redis instead?

The usual interview answer is `SET seat:1 user NX EX 480`. It's fast, but now there are two truths. The key can expire
one millisecond before the payment succeeds, or vanish in a Redis failover. You'd still need the check in Postgres.
With the crowd kept outside, Postgres is fast enough to be the only truth.

### 6.3 Paying: [`pay_order.rb`](app/services/pay_order.rb)

A charge can't be rolled back, so it can't be inside a transaction. Three steps: commit `paying`, charge, commit the result.

- While `paying`, `held_until` is `NULL`: `NULL <= now()` is never true, so nobody can take the seats.
- **No answer is not a "no".** Say `202`, and let [`SettlePaymentsJob`](app/jobs/settle_payments_job.rb) ask later.
- If the payment company has never heard of the charge, the job **voids the key**. Otherwise a slow request could still
  arrive and charge the card after the seats were given away.
- Pressing the button 5 times: one request turns `pending` into `paying`, and the charge key is per attempt.

### 6.4 The waiting room: [`waiting_room.rb`](app/services/waiting_room.rb)

One Lua script does everything: drop those whose turn is over, let the next ones in, answer "where am I?".

- **Before 10:00: a lottery.** Everyone gets a random place, so the fastest script doesn't win. After 10:00: first come, first served.
- Called but gone? You have 30 seconds to show up, then 10 minutes to shop.
- `ask_again_in` in the answer: number 90,000 doesn't need to ask every second.
- Orders are refused without a turn, so calling the API directly doesn't skip the line.

### 6.5 The seat map: [`seat_map.rb`](app/services/seat_map.rb)

One second old at most, for everybody. When it's stale, **one** caller rebuilds it and the rest get the old one;
otherwise everyone rebuilds in the same moment, every second (a **cache stampede**).

### 6.6 Four tickets per person: `check_limit!`

"Count my tickets, then insert" fails with two tabs: both count 0. A unique index allows one open order per person, and
the count comes **after** our own insert. If another order of yours is being paid at that moment, the index makes the
insert wait for it, so the count sees it.

## 7. Scaling further

1. **The seat map on a CDN**, with a 1-second cache. Then the crowd doesn't reach Rails at all.
2. **The waiting room as its own small service**, giving out a signed pass. It has to survive what the shop doesn't.
3. **Big events get their own database.** Events share nothing, so `event_id` is a perfect shard key.
4. **Push the place in line** (server-sent events) instead of polling.

## 8. Run

Needs Postgres and Redis (db `14`, tests `13`).

```bash
bin/setup --skip-server
bin/rails server          # :8107
bin/jobs                  # second terminal: expires orders, settles payments
bin/rails demo:on_sale    # 300 people, 100 seats
bundle exec rspec
```
