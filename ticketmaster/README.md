# Ticketmaster ("Design a ticket sale")

500,000 people want 20,000 seats at 10:00:00. Three things have to go right: nobody gets a seat twice, nobody pays for
a seat they don't get, and the site is still up at 10:01.

[`hotel-reservation`](../hotel-reservation/README.md) counts rooms ("12 left"). Here every seat is its own thing, and
everybody comes in the same second.

**In one minute:** a waiting room lets in 100 people at a time, in a fair order. Inside, holding seats is one Postgres transaction that takes
all of them or none, and never waits. Paying is three steps, because a charge can't be undone by a rollback, and "no answer" from the payment company
is treated as *don't know yet*. Postgres is the only truth about seats. Redis holds the line and a one-second-old picture of the map.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [design](#3-high-level-design) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) ·
[scaling](#8-scaling-further) · [trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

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

```
POST /v1/events/1/orders
{"section": "A", "quantity": 2}                 or {"seat_ids": [41, 42]}

201 {"id": "7c…", "status": "pending", "total_cents": 30000, "expires_at": "…", "seats": […]}
```

Errors are part of the design here, since most people don't get what they want. Each says what to do next:

| Answer | Meaning |
|---|---|
| `403 not_your_turn` | go to the line |
| `409 seats_taken` | somebody was faster: choose others |
| `409 sold_out` | no such places are left together |
| `409 order_open` | you have an unpaid order: pay or cancel it |
| `422 limit_reached` | 4 tickets per person |
| `422 card_declined` | the seats are still yours, try another card |
| `202` from `pay` | we don't know yet. Ask again, don't pay again |

## 5. Data model

[`create_ticket_tables.rb`](db/migrate/20261222000001_create_ticket_tables.rb)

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

| Index or rule | What it is for |
|---|---|
| `seats (event_id, section, row, number)` unique | no seat exists twice, and "front rows first" is read in order |
| `orders (event_id, user_id)` unique, only open ones | one open order per person, however many tabs |
| `orders (expires_at)` only pending, `(updated_at)` only paying | the two jobs find their work without reading old orders |
| `CHECK (status = 'available') = (order_id IS NULL)` | a seat that is free *and* somebody's can't be saved |
| `fake_charges.idempotency_key` unique | the payment company's promise: one key, one charge |

In Redis, per event: `line` (a sorted set, person → place), `inside` (person → end of their turn), `entered` (who showed up), and the seat map as
ready-made JSON. Losing them is annoying, not dangerous: no seat is sold from Redis.

## 6. Deep dives

### 6.1 Holding seats: [`hold_seats.rb`](app/services/hold_seats.rb)

```sql
SELECT * FROM seats
WHERE id IN (1, 2) AND (status = 'available' OR (status = 'held' AND held_until <= now()))
FOR UPDATE SKIP LOCKED
```

Compare the two ways of locking when 1,000 people click the same seat:

```mermaid
sequenceDiagram
  participant A as Ana
  participant P as Postgres
  participant B as Budi, and 998 others
  A->>P: FOR UPDATE SKIP LOCKED, seat 41
  P-->>A: seat 41, locked
  B->>P: FOR UPDATE SKIP LOCKED, seat 41
  P-->>B: 0 rows, at once
  Note over B: "taken", choose another
  A->>P: status = held, COMMIT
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

```mermaid
stateDiagram-v2
  [*] --> Waiting : joined
  Waiting --> Called : there is room inside
  Called --> Inside : shows up within 30 s
  Called --> [*] : doesn't, the next one is called
  Inside --> [*] : paid, or 10 minutes are over
```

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

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| The payment company doesn't answer | the order stays "paying", the seats stay held, and the job asks a minute later |
| Our server dies in the middle of a charge | same: the job finds the order |
| The payment succeeds twice, or its answer comes late | only the first result for this attempt changes anything |
| The expiry job doesn't run | nothing: an expired hold already counts as free |
| The settle job doesn't run | paid orders stay "paying". Nobody loses a seat, but people wait: watch the oldest one |
| Redis is down | the line and the map stop, and nobody can order. Holding and paying are still right, but without the line it is better to stay closed |
| Redis loses the line | everybody joins again; the lottery is gone. Say so on the page |
| Postgres is down | the sale stops, and no seat is sold wrongly |

## 8. Scaling further

1. **The seat map on a CDN**, with a 1-second cache. Then the crowd doesn't reach Rails at all.
2. **The waiting room as its own small service**, giving out a signed pass. It has to survive what the shop doesn't.
3. **Big events get their own database.** Events share nothing, so `event_id` is a perfect shard key.
4. **Push the place in line** (server-sent events) instead of polling.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| Postgres is the only truth | no two systems that disagree about a seat | it must be shielded by the waiting room |
| `SKIP LOCKED` | an answer at once, no deadlocks | if the first one gives up a moment later, you have already been told "taken" |
| Holding before paying | nobody pays for a seat that is gone | seats blocked for 8 minutes by people who leave |
| A lottery before the start | bots gain nothing by being early | real fans who came at 6:00 gain nothing either |
| A map that is a second old | one query a second instead of 250,000 | some clicks on seats that are gone |
| `202` when in doubt | never a double charge or a lost seat | the page needs a "we're checking" screen |

## 10. Questions to expect

**Why not just a queue of orders, handled one by one?** It works for "any seat". With exact seats people need an answer now, to choose others. Seats
are also independent: there is no reason to make seat 41 wait for seat 900.

**How many should be let in at once?** Seats left ÷ seats per order, or fewer. Letting in 5,000 people for the last 50 seats only makes 4,950 of them angry. This app uses a
fixed number per event.

**Can a hold be extended?** Better not: someone would keep seats for hours. While a payment runs, the clock stands still; that is the only exception.

**What about bots?** The lottery takes away the advantage of speed. The rest is outside this design: one account per phone number, tickets with a name on them, and checking
orders before sending the tickets.

**The payment succeeded but the seats are gone?** That is what `paying` prevents: `held_until` is empty, so nobody can take them. If it happened anyway, through a bug, you refund:
the one mistake that can be repaired.

**How is this different from the hotel?** There, rooms of a type are interchangeable, and a counter is enough. Here everyone wants *that* seat, so each has its own row and its own
lock.

## 11. Run

Needs Postgres and Redis (db `14`, tests `13`).

```bash
bin/setup --skip-server
bin/rails server          # :8107
bin/jobs                  # second terminal: expires orders, settles payments
bin/rails demo:on_sale    # 300 people, 100 seats
bundle exec rspec
```

To read the code: [`hold_seats.rb`](app/services/hold_seats.rb), [`pay_order.rb`](app/services/pay_order.rb),
[`waiting_room.rb`](app/services/waiting_room.rb), then the specs about races.
