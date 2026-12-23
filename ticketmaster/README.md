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

**What it does**

- See which seats are free. Pick exact seats, or "2 together in section A".
- Seats are held for 8 minutes while you pay. Not paid: they go back.
- At most 4 tickets per person, also with several tabs open.
- A fair line when more people come than there are seats.

**How well**

- **A seat is never sold twice. Nobody is charged without getting the seats.** These two hold even while things break.
- A "no" comes at once, so that people can choose something else.
- The site answers at 10:00:01, also for those who get nothing.
- What is shown may be a second old. What is sold may not.

The third and the fourth point pull in different directions, and that is the trick of this design: *looking* and *buying* are two systems with different rules.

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

**How big is the map?** About 14 bytes per seat (`[4711,12,1],`), so 280 KB for 20,000 seats. 250,000 requests a second × 280 KB = **70 GB/s**. Even a perfect
cache in our own servers doesn't help against that. It has to be compressed, and served by a CDN.

**How many may be inside?** This is the number that decides how long the sale takes. People inside = people per minute × minutes they stay:

| Inside at once | Each stays 3 minutes | 10,000 orders take |
|---|---|---|
| 100 (the default here) | 33 orders a minute | **5 hours** |
| 1,000 | 333 a minute | 30 minutes |
| 3,000 | 1,000 a minute | 10 minutes |

1,000 people inside click perhaps once every 5 seconds: 200 requests a second. Easy. So the default of 100 is right for the demo and far too small for a stadium. It is
a column of the event (`shoppers`), not a constant.

**How often may those outside ask?** 500,000 people once a second is a second stampede. The answer tells each of them when to come back, at most 60 seconds later:
500,000 / 60 ≈ 8,000 a second, each a single Redis script.

## 3. High-level design

```mermaid
flowchart TB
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

The two sides of it:

| | Looking | Buying |
|---|---|---|
| Who | everybody | those whose turn it is |
| Answers from | Redis, a second old | Postgres, now |
| If it is wrong | a click on a seat that is gone | two people with one seat |
| Grows by | more copies (CDN) | it doesn't have to grow, the waiting room keeps it small |

### From arriving to a ticket

```mermaid
sequenceDiagram
    participant C as Ana's browser
    participant A as Rails API
    participant R as Redis
    participant P as Postgres
    C->>A: 9:52, join the line
    A->>R: random place (lottery)
    A-->>C: waiting, place 4,120, ask again in 15 s
    Note over C,R: 10:00:00, the sale opens
    C->>A: is it my turn?
    A->>R: let in whoever fits, where is Ana?
    A-->>C: waiting, place 3,120, ask again in 3 s
    C->>A: is it my turn?
    A-->>C: inside, until 10:14
    C->>A: 2 seats in section A
    A->>R: is Ana inside?
    A->>P: hold them, all or nothing
    A-->>C: order 7, pay before 10:13
    C->>A: pay
    A-->>C: paid
    A->>R: Ana is done, the next one may come in
```

(With 1,000 people inside at once.)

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

The line answers with a time, not only with a place:

```
GET /v1/events/1/queue
200 {"status": "waiting", "place": 3120, "ends_at": null, "ask_again_in": 31}
200 {"status": "inside",  "place": null, "ends_at": "2026-12-24T03:14:00Z", "ask_again_in": null}
```

What happens when a client repeats itself, because the answer got lost or the finger was nervous:

| Repeated | Result |
|---|---|
| joining the line | the same place. Joining again never moves you, neither forward nor back |
| holding seats | `409 order_open`. `GET /v1/orders` shows the order that you have |
| paying | paid already: `200`. Still running: `409 payment_running`. Never a second charge |
| cancelling | `409 not_open`: it's cancelled already |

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
    events {
        timestamp on_sale_at
        int max_per_user "4"
        int shoppers "how many inside at once"
    }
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

One seat through a busy evening:

| Time | What happens | `status` | `order_id` | `held_until` |
|---|---|---|---|---|
| 9:59 | | available | | |
| 10:01 | Ana holds it | held | Ana's | 10:09 |
| 10:09:01 | Ana is gone. Nothing has changed in the row, but it counts as free | held | Ana's | 10:09 |
| 10:09:02 | Budi holds it | held | Budi's | 10:17 |
| 10:10 | the job marks Ana's order as expired. The seat isn't hers any more, so it isn't touched | held | Budi's | 10:17 |
| 10:12 | Budi presses "pay" | held | Budi's | *empty* |
| 10:12:03 | the money is there | sold | Budi's | *empty* |

The third line is the important one: **time passing changes nothing in a database.** Either something has to run at that moment, or every question has to take the time
into account. Here every question does.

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

One transaction:

1. If you have an old order whose time is over, close it.
2. Insert the new order. The unique index stops you here if another one is open.
3. Count your tickets, this order included. More than 4? Roll back.
4. Lock the seats, and take only those that are free right now:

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

5. Got 2 rows? They're yours: write the order's id into them. Got fewer? Roll back: all or nothing, and the order from step 2 is gone too.

How long do the losers wait? Measured with 80 connections that want the same seat, five rounds, on this laptop:

| The winner is busy for | Plain `FOR UPDATE`: "no" after | `SKIP LOCKED`: "no" after |
|---|---|---|
| 5 ms | 20 ms (median) | 10 ms |
| 50 ms | 76 ms | **8 ms** |

With the plain lock, everybody waits for the winner: if that one gets slow, all get slow, and each holds a database connection meanwhile. With `SKIP LOCKED` the winner's
speed doesn't matter to anybody else. That is worth more than the few milliseconds.

- **`SKIP LOCKED`**: if someone is taking the seat right now, it's as good as gone. With a normal `FOR UPDATE`,
  thousands of people wait in a row to hear "no", each with a database connection.
- It also can't deadlock (me A then B, you B then A), because nobody ever waits.
- **An expired hold is free in the query itself.** The cleanup job can be late or dead and it doesn't matter.
- "Best seats" picks at random from the first 20 places that fit. If everyone got *the* best one, all but one would fail.

**Best seats, step by step.** "2 together in section A" reads the free seats in order and slides a window of two over them:

```
row 1:  1 2 x 4 5 6        (x = taken)
places: 1-2, 4-5, 5-6      not 2-4: a hole. Not 6 with row 2: another row
```

One of the first 20 places is chosen at random and held like any exact seat. If somebody was faster, look again, up to 5 times. Say 10 people ask in the same moment, and there are
20 places: the chance that one of the 9 others chose yours is about 37%. Five times in a row: under 1%. And one of those who collide always wins.

What it doesn't do: avoid leaving single seats behind. After many pairs a row looks like `x x 3 x x 6`, and nobody wants to sit alone. Real ones refuse choices that leave
one seat over, until the last hour.

**Other ways to do it**

| Way | Good | Bad |
|---|---|---|
| `FOR UPDATE` | the simplest | everybody waits for everybody. Two seats in different order: deadlock |
| `UPDATE … WHERE status = 'available'`, count the rows | short, and correct | also waits for a row that is being changed |
| A version number per seat, checked when saving | no locks while you think | under a crowd nearly everybody works for nothing |
| One queue per event, one worker | no races at all | people wait for an answer, and a dead worker stops the sale |
| **`FOR UPDATE SKIP LOCKED`** | "no" at once | "no" sometimes too early: the winner may still roll back |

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

**Where can it die?** Take the three steps and cut anywhere:

| We die | In Postgres | At the payment company | A minute later |
|---|---|---|---|
| before the first commit | `pending` | nothing | nothing to do. Press "pay" again |
| after it, before the call | `paying` | nothing | the key is voided, back to `pending`. The seats are still held if there's time left |
| during the call | `paying` | maybe a charge | the job asks: `succeeded` → `paid`, unknown there → voided |
| after the charge, before the last commit | `paying` | charged | `paid` |
| after the last commit | `paid` | charged | nothing to do |

In every line the seats and the money agree in the end. That is the whole reason for the state `paying`: it is a note to ourselves, "there may be money on its way".

**Why `payment_attempt`?** The key is `order-7-1`, then `order-7-2`. If the key were only `order-7`, a second card after "declined" would get the old answer,
"declined", for ever. If it were random for each click, five clicks would be five charges. *One key for each time the customer means it.*

**The seats have the last word.** The first step asks the order: "are you in time?" But the seats are asked too: if fewer than expected still belong to the order, it stops
*before* the charge. Two clocks may disagree, a row can't.

**Two bugs worth knowing**, both found by reading this again:

- After a successful payment the waiting room is told that a place is free. With Redis down, that raised an error, and somebody who had just paid saw "500". What comes after
  the money must never make it look as if the payment had failed.
- The job settled one payment after the other. If the payment company had no answer about the first, it stopped there, every minute, and all the others stayed `paying`. A list of
  independent things needs its error handling *inside* the loop.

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

**What is in Redis**, with room for 2:

| Moment | `line` | `inside` |
|---|---|---|
| 9:58, a, b, c and d have joined | c 0.12, a 0.35, d 0.60, b 0.91 | |
| 10:00:00, d asks first | d 0.60, b 0.91 | c until 10:00:30, a until 10:00:30 |
| 10:00:05, a asks | d, b | c until 10:00:30, a until **10:10:05** |
| 10:00:20, e joins | d, b, e 1798081220 | the same |
| 10:00:31, b asks. c never came | b, e | a until 10:10:05, d until 10:01:01 |

- The lottery numbers are between 0 and 1, and a time in seconds is always more. So whoever comes late stands behind everybody who was early, without any extra rule.
- **Nobody opens the door.** There is no job that lets people in. Everyone who asks "is it my turn?" also moves the line. As long as anybody is waiting, somebody asks.
- A place is only given up by paying, by time, or by not showing up. Cancelling an order keeps it, because you want to choose other seats.
- Paying needs no turn. A turn is for choosing. Whoever holds seats may finish.

**When a payment gets no answer, the place is given up at once.** That wasn't so at first, and the demo ran into it: the payment company was silent for some orders, their owners stayed "inside" for up to ten
minutes, and when it had happened 20 times, all 20 places were taken by people who could only wait. 16 seats were free, 241 people stood in the line, and nothing moved. *A limit on how many may be inside is only as good
as the rule for when they leave.*

**Ask again in time.** Before the sale the answer was "ask again in 30 seconds", and a called person has 30 seconds to show up. Whoever asked right before 10:00:00 and was then called at once came back a
moment too late and had lost a place at the very front. Now it is 15. Two times that depend on each other should be written next to each other.

### 6.5 The seat map: [`seat_map.rb`](app/services/seat_map.rb)

One second old at most, for everybody. When it's stale, **one** caller rebuilds it and the rest get the old one;
otherwise everyone rebuilds in the same moment, every second (a **cache stampede**).

```mermaid
sequenceDiagram
    participant A as 1st caller
    participant B as 5,000 others
    participant R as Redis
    participant P as Postgres
    Note over R: the "fresh" mark has just run out. The map itself is still there
    A->>R: SET building NX
    R-->>A: ok, you do it
    B->>R: SET building NX
    R-->>B: no, someone does it already
    B->>R: then the old one, please
    A->>P: read all seats, once
    A->>R: new map, and "fresh" for 1 second
```

Two keys make this possible: the map lives for 60 seconds, the mark "fresh" for one. With a single key that expires, there would be no old map to hand out while the new one is made. If the
one who rebuilds dies, its mark ends after 5 seconds and the next caller does it.

The map tells the truth in the same way as the hold: a seat whose hold has expired is shown as free, although nobody has cleaned up.

Not covered: the very first moment, when there is no old map at all. Then everybody builds one. In production you'd build it once before the sale opens.

### 6.6 Four tickets per person: `check_limit!`

"Count my tickets, then insert" fails with two tabs: both count 0. A unique index allows one open order per person, and
the count comes **after** our own insert. If another order of yours is being paid at that moment, the index makes the
insert wait for it, so the count sees it.

```mermaid
sequenceDiagram
    participant T1 as Tab 1, paying for 3 seats
    participant P as Postgres
    participant T2 as Tab 2, wants 3 more
    T1->>P: order 1: paying → paid (not committed yet)
    T2->>P: INSERT order 2 (pending)
    Note over T2,P: the index says: maybe a second open order. Wait and see
    T1->>P: COMMIT
    P-->>T2: order 1 isn't open any more, go on
    T2->>P: how many tickets do I have? 3 + 3
    T2->>P: more than 4: ROLLBACK
```

Had tab 2 counted *before* its insert, it would have seen what tab 1 had not yet committed: nothing. The order of two lines decides whether the limit holds.

### 6.7 Every race, and who decides it

| Two things at once | Decided by |
|---|---|
| two people, one seat | the row lock. The second one skips |
| A then B, and B then A | nobody waits, so there is no deadlock |
| paying, and the time running out | one `UPDATE … WHERE status = 'pending' AND expires_at > now()`. Whoever comes second changes nothing |
| paying, and cancelling | the same: only one can move the order out of `pending` |
| pressing "pay" five times | the same |
| the late answer, and the job | `WHERE status = 'paying' AND payment_attempt = 1`. The first one counts |
| the late *charge*, and the job | the key at the payment company: charged or voided, never both |
| two tabs | the unique index on open orders |
| two people, the last place inside | the Lua script runs as one step |

Nearly every line is the same pattern: **a condition and a change in one statement, and then look whether it changed anything.** Reading first and writing afterwards leaves a gap in which the world moves on.

### 6.8 The demo in numbers

`bin/rails demo:on_sale` lets 300 people loose on 100 seats, 20 inside at a time. One of four payments never gets an answer.

| | |
|---|---|
| All done after | 6.7 s, 2,353 requests |
| Paid at once / no answer at first / sold out | 55 / 13 / 232 people |
| After asking the payment company | 100 seats, 100 tickets, 68 orders, charged exactly right |
| Errors of our own | 0 |

2,040 of the 2,353 requests were only "is it my turn?". That is with a client that asks every half second. It shows why `ask_again_in` exists.

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| The payment company doesn't answer | the order stays "paying", the seats stay held, the place in the waiting room goes to the next, and the job asks a minute later |
| It is down for an hour | seats pile up in "paying", and in the end none are left to hold. Stop the sale (move `on_sale_at`), don't let people run into it |
| Our server dies in the middle of a charge | same: the job finds the order |
| The payment succeeds twice, or its answer comes late | only the first result for this attempt changes anything |
| The expiry job doesn't run | nothing: an expired hold already counts as free |
| The settle job doesn't run | paid orders stay "paying". Nobody loses a seat, but people wait: watch the oldest one |
| Redis is down | the line and the map stop, and nobody can order. Holding and paying are still right, but without the line it is better to stay closed |
| Redis loses the line | everybody joins again; the lottery is gone. Say so on the page |
| Redis fails right after a payment | the payment counts. Only the place inside is free later than it could be |
| Postgres is down | the sale stops, and no seat is sold wrongly |
| The clock of a server is wrong | the end of a hold is written with the server's clock and checked with the database's, so holds get longer or shorter, but never overlap. The line uses the server's clock: a wrong one is unfair, not dangerous |

**What to watch during a sale**

| Number | Means |
|---|---|
| age of the oldest `paying` order | over 2 minutes: the settle job or the payment company has a problem |
| people inside, against seats sold per minute | full, but nothing is sold: something holds the places (see 6.4) |
| share of `409 seats_taken` | very high: let fewer people in, or the map is too old |
| seats held but not paid | high near the end is normal: they come back in waves, 8 minutes later |

## 8. Scaling further

1. **The seat map on a CDN**, with a 1-second cache. Then the crowd doesn't reach Rails at all: a CDN with 200 locations asks us 200 times a second, not 250,000. Better still, split it:
   the hall (rows, numbers, prices) never changes and can be cached for a day, and what's left is one bit for each seat, 2.5 KB for 20,000.
2. **The waiting room as its own small service**, giving out a signed pass. It has to survive what the shop doesn't. The shop then only checks a signature and needs no Redis to know who may come in.
   And the line can be split: with a random place, it doesn't matter in which of 10 lines you stand, if each lets in a tenth.
3. **Big events get their own database.** Events share nothing, so `event_id` is a perfect shard key.
4. **Push the place in line** (server-sent events) instead of polling.
5. **Let in by what is left**, not by a fixed number. When 50 seats remain, 1,000 people inside are 950 disappointments.

What doesn't have to scale is the sale itself. The best trick in this design is to make the hard part small.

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

**Where do you start in an interview?** With the two sentences that decide everything: "looking may be a second old, buying may not", and "10,000 orders are easy, 500,000 people aren't". Then the
hold, then the payment, then the line. Most people draw the line first and never get to the payment, where the hard questions are.

**Why not just a queue of orders, handled one by one?** It works for "any seat". With exact seats people need an answer now, to choose others. Seats
are also independent: there is no reason to make seat 41 wait for seat 900.

**How many should be let in at once?** Seats left ÷ seats per order, or fewer. Letting in 5,000 people for the last 50 seats only makes 4,950 of them angry. This app uses a
fixed number per event.

**Can a hold be extended?** Better not: someone would keep seats for hours. While a payment runs, the clock stands still; that is the only exception.

**What about bots?** The lottery takes away the advantage of speed. The rest is outside this design: one account per phone number, tickets with a name on them, and checking
orders before sending the tickets.

**The payment succeeded but the seats are gone?** That is what `paying` prevents: `held_until` is empty, so nobody can take them. If it happened anyway, through a bug, you refund:
the one mistake that can be repaired.

**Why 8 minutes to pay?** Long enough to find a card and confirm it with the bank, short enough that seats come back while people are still there. It must be shorter than the 10 minutes
inside, otherwise your turn ends before your order.

**Why not optimistic locking, as in [jira](../jira/README.md)?** There, two people rarely change the same card, so checking at the end nearly always works. Here a thousand want the same seat on purpose. When a conflict
is the normal case, find out first.

**Redis dies at 10:03. What do you do?** Close the sale and say so. Orders that are held can still be paid. When Redis is back, everybody joins again, and the lottery is lost. That is a bad evening, but no seat is wrong and no
money is lost, and that was the order of importance.

**How do you test it?** Threads that start at the same moment and want the same seat (`race` in the specs), a fake payment company that takes the money and stays silent, and in the end always the same sum: seats
sold = tickets paid = money taken.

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
