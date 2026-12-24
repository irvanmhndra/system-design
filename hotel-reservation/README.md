# Hotel reservation ("Design Booking.com")

*Reported in an Employment Hero engineering interview.* Two guests press "Book" for the last room in the same second. One must get
it and the other must be told no, every time. And rooms that people hold but never pay for must come back.

**In one minute:** a booking doesn't take room 304, it takes *one Deluxe room for each night*. So stock is a counter per room type and night, and a
booking is one `UPDATE` that only succeeds where enough is left. If one night is full, the whole transaction is undone. An
unpaid booking holds its rooms for 15 minutes, then a job gives them back.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) ·
[architecture](#3-architecture) · [API](#4-api) · [data model](#5-data-model) ·
[deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) ·
[scaling](#8-scaling-further) · [trade-offs](#9-trade-offs) ·
[interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**
- List hotels in a city, with their room types.
- Show which room types are free for a stay, and what it costs.
- Book 1 to 10 rooms of a type; pay (confirm); cancel.

**How well**
- **Never sell a room twice**, however many people book at once.
- Pressing "Book" twice, or a phone that sends the request again, makes one booking.
- Rooms of an unpaid booking are back on sale after 15 minutes.
- What a search shows may be a little old. What a booking decides may not.

The last two lines are the core of the design: **search may be stale, booking must be right**. They are two problems with two solutions.

**Left out on purpose:** the payment itself ([`../payments`](../payments/README.md)), accounts (anyone who knows a booking's random id can
open it), prices that change per night, room numbers.

## 2. Estimates

| | Calculation | Result |
|---|---|---:|
| Stock rows | 5,000 hotels × 20 types × 365 nights | 36.5 million |
| Size | 36.5M × ~60 bytes, with index | ~4 GB |
| Bookings | 100,000 rooms, 70% full, 2 nights each ÷ 86,400 | under 1/s; perhaps 50/s in a sale |
| Searches | 100 to 1,000 per booking | ~100/s, thousands in a sale |

This is a small system: one Postgres holds everything. The difficulty isn't size but **many people wanting the same row** when a
popular hotel opens a holiday weekend. Adding servers doesn't help with that.

## 3. Architecture

```mermaid
flowchart LR
  G[Guest] -- "search" --> H[HotelsController] --> AV[Availability] -- "one GROUP BY" --> PG[(Postgres)]
  G -- "book, with Idempotency-Key" --> RC[ReservationsController] --> CR[Reservations::Create]
  CR -- "one transaction:<br/>take the nights, save the booking" --> PG
  PAY[Payment provider] -- "paid" --> RC2[confirm] --> LC[Reservations::Lifecycle] --> PG
  EX[ExpireReservationsJob, every minute] --> LC
  OP[OpenInventoryJob, daily] -- "a new night on sale" --> PG
```

One database and no cache, queue or lock service: everything that must be right happens in a Postgres transaction.

### A booking

```mermaid
stateDiagram-v2
  [*] --> pending : booked, rooms held for 15 minutes
  pending --> confirmed : paid in time
  pending --> cancelled : guest cancels, rooms go back
  pending --> expired : not paid, rooms go back
  confirmed --> cancelled : guest cancels, rooms go back
```

Every arrow locks the booking first and moves the rooms in the same transaction, so status and stock can't disagree.

## 4. API

| Method | Path | Answers |
|---|---|---|
| GET | `/v1/hotels?city=` | hotels and room types |
| GET | `/v1/hotels/:id` | one hotel |
| GET | `/v1/hotels/:id/availability?check_in=&check_out=&rooms=` | per room type: `rooms_left`, `available`, `total_price` |
| POST | `/v1/reservations`, header `Idempotency-Key` | `201` pending · `200` the same request again · `409 sold_out` · `409 idempotency_key_reused` · `422` |
| GET | `/v1/reservations/:id` | the booking |
| POST | `/v1/reservations/:id/confirm` | paid; again gives the same answer · `409 reservation_expired` |
| POST | `/v1/reservations/:id/cancel` | rooms go back; again gives the same answer |

```
POST /v1/reservations          Idempotency-Key: 6f1c…
{"room_type_id": 3, "check_in": "2027-01-10", "check_out": "2027-01-12", "rooms": 1,
 "guest": {"name": "Ana", "email": "ana@example.com"}}

201
{"id": "0b9e…", "status": "pending", "nights": 2, "total_price": 4800000, "expires_at": "…", …}
```

`check_out` is the morning you leave: 10 to 12 January is two nights, the 10th and the 11th.

## 5. Data model

[`20261012000002_create_hotel_tables.rb`](db/migrate/20261012000002_create_hotel_tables.rb)

```mermaid
erDiagram
  hotels ||--o{ room_types : has
  room_types ||--o{ room_inventories : "one row per night"
  room_types ||--o{ reservations : "booked as"
  hotels {
    bigint id PK
    string name
    string city
  }
  room_types {
    bigint id PK
    bigint hotel_id FK
    string name
    int capacity
    bigint price_per_night "whole rupiah"
    int total_rooms
  }
  room_inventories {
    bigint room_type_id PK
    date date PK
    int total
    int reserved "0 to total"
  }
  reservations {
    uuid id PK
    bigint room_type_id FK
    date check_in
    date check_out
    int rooms
    bigint total_price "fixed when booked"
    string status
    string idempotency_key UK
    datetime expires_at
  }
```

**Why count rooms per night?** The obvious model has a table of rooms and looks for one without an overlapping booking. It is harder to query and to lock, and it
gives the guest something nobody asked for: with rooms 304 and 305 each free on *different* nights, a stay across both looks impossible until you move somebody. Hotels sell a
type and choose the number at check-in, so the model does as well.

| Rule | What it prevents |
|---|---|
| Primary key `(room_type_id, date)` | two counters for one night; and it is the index every query uses |
| `CHECK (reserved >= 0 AND reserved <= total)` | overbooking and negative stock, even with a bug in the code |
| `idempotency_key` UNIQUE | two bookings from one press |
| `total_price` copied into the booking | a later price change that alters an old booking |
| `CHECK` on status and dates | a status that doesn't exist, a stay of zero nights |

Prices are whole rupiah in a `bigint`. Never use a float for money.

## 6. Deep dives

### 6.1 Never twice — `take!` in [`room_inventory.rb`](app/models/room_inventory.rb)

The version that breaks: look, then write.

```mermaid
sequenceDiagram
  participant A as Ana
  participant P as Postgres, 1 room left
  participant B as Budi
  A->>P: how many are left?
  B->>P: how many are left?
  P-->>A: 1
  P-->>B: 1
  A->>P: reserve it
  B->>P: reserve it
  Note over P: two guests, one room
```

The version that works puts the question and the change into one statement:

```sql
UPDATE room_inventories SET reserved = reserved + 1
WHERE room_type_id = 3 AND date >= '2027-01-10' AND date < '2027-01-12'
  AND reserved + 1 <= total;
```

Postgres locks each row that it changes. Budi's statement waits for Ana's transaction, then checks the condition **again on the
new value**: `1 + 1 <= 1` is false, and the row isn't changed. The code compares the number of changed rows with the number of nights. If one is missing, some night was full or
isn't on sale yet, and raising an error undoes the nights already taken.

A test starts 4 threads for the last room, with real commits: exactly one wins, always. Tests normally run inside one transaction that is rolled back, and there this bug
can't be seen.

| Way | How | When |
|---|---|---|
| **Conditional `UPDATE`** (used here) | above | stock is a number; simplest and shortest lock |
| Pessimistic lock | `SELECT … FOR UPDATE`, decide in the app, update | the decision needs more logic than a condition |
| Optimistic lock | a `version` column, try again if it changed | conflicts are rare |
| `SERIALIZABLE` isolation | the database finds the conflict; try again | rules across many rows |
| A lock in Redis | take the lock, then write | rarely: the lock can expire while you still work |

### 6.2 What is free? — [`availability.rb`](app/services/availability.rb)

A stay is only as free as its fullest night. For the 10th to the 12th with 5 and 1 rooms left, the answer is 1:

```sql
SELECT room_type_id, MIN(total - reserved) FROM room_inventories
WHERE room_type_id IN (…) AND date >= '2027-01-10' AND date < '2027-01-12'
GROUP BY room_type_id
HAVING COUNT(*) = 2;   -- every night must be on sale
```

Without the `HAVING`, a stay past the end of the calendar would look free, because the missing night has no row to say no. The answer is a hint; the booking decides.

### 6.3 The same request twice — [`reservations/create.rb`](app/services/reservations/create.rb)

A phone sends the booking, the answer is lost in a tunnel, and the phone sends it again. The client makes one random key per *intent* and sends it with every try.

- Key seen before, same booking → the first result, `200`.
- Key seen before, other dates or rooms → `409`; that is a mistake in the client, and hiding it would confuse somebody.
- Two requests with a new key at the same moment → both try to insert, the unique index refuses one, and that one's rooms are undone with its transaction. It returns the winner's booking.

### 6.4 Holding and letting go — [`lifecycle.rb`](app/services/reservations/lifecycle.rb), [`expire_reservations_job.rb`](app/jobs/expire_reservations_job.rb)

Paying takes minutes. A transaction can't stay open that long: it would block everybody who wants those nights. So the booking is saved at once as `pending`, with a time at which it ends.

**Payment and expiry can meet.** At 14:59.9 the payment arrives and the job starts. Both lock the booking row, one waits, and then sees the new status: paid means the
job leaves it alone, expired means the payment gets `409` and has to be refunded. `confirm!` also checks the time itself, so the result doesn't depend on when the job last ran.

**`SKIP LOCKED`** lets several workers take expired bookings without waiting for each other or doing one twice.

### 6.5 Four bugs worth knowing

**The undo that undid too much.** `confirm!` on a booking past its time first expired it, then raised an error, inside the same transaction. The error rolled back the expiry, and the rooms stayed held.
The error is now raised after the commit.

**A deadlock between the job and a guest.** The job used to expire 100 bookings in one transaction. It gave back the nights 12–13, then wanted 10–11. A guest booking 10–13 had 10–11 and wanted 12–13:

```mermaid
sequenceDiagram
  participant J as Job, one big transaction
  participant P as Postgres
  participant G as Guest, 10 to 14 Jan
  J->>P: give back 12, 13 (locked)
  G->>P: take 10, 11 (locked), now 12
  Note over G: waits for the job
  J->>P: give back 10, 11
  Note over J: waits for the guest
  P-->>G: ERROR: deadlock detected
```

Now each booking expires in its own transaction, so the job never holds one stay while asking for another. The rule: **take locks in one order, or hold one at a time.**

**"Sold out", to the guest who got the room.** Two halves of a double click arrive together and neither finds the key. The first takes the last room; the second waits, finds no room, and
answered `409 sold_out`. The guest then looked for another hotel while holding a booking here. Before saying "sold out", the code now looks once more whether its own key has won.

**Two guests, the same week, a deadlock.** The conditional `UPDATE` locks the nights in the order it reads them. With real statistics
(after autovacuum's `ANALYZE`), Postgres reads a small range by a seq or bitmap scan: in the order the rows lie on disk, and every update moves
a row. Two bookings of the same week could then each hold a night the other wanted, and one guest got an error. The specs never saw it,
because a test database without statistics uses the index, which is in date order. Now `take!` and `give_back!` first lock the nights with
`ORDER BY date FOR UPDATE`, so every transaction takes them in the same order. The spec books a 7-night stay 160 times from 4 threads; before
the fix it failed with `ActiveRecord::Deadlocked` every time.

One thing that is not a bug: until the job has run, an expired booking still counts as reserved, so for up to a minute a room can look taken that isn't.

### 6.6 The calendar — [`open_inventory_job.rb`](app/jobs/open_inventory_job.rb)

Every night the job puts the 365th day on sale for each room type. It inserts and ignores what exists, so it can run twice, or after a week of not running. `total` is copied
from the room type at that moment; if a hotel closes ten rooms for repairs, those nights need changing too, and this app has no screen for it.

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| The app dies during a booking | the transaction is undone: no rooms taken, no booking |
| It dies after the commit, before the answer | the client repeats with the same key and gets its booking |
| The expiry job doesn't run | nothing is oversold; unpaid rooms stay off sale |
| The payment arrives twice | the second does nothing |
| The payment arrives too late | `409 reservation_expired`: refund it |
| Postgres is down | nobody can book. Better than booking wrongly |

## 8. Scaling further

1. **Search from a replica or a cache.** It may be seconds old. Some guests will then get `409` at the end; that is acceptable, two guests in one bed aren't.
2. **Shard by hotel.** No booking spans two hotels, so every transaction stays on one shard. Search across hotels needs its own index.
3. **A search engine** for "hotels near the beach with a pool, free next weekend", updated from the booking events.
4. **A waiting room** for the opening of a holiday weekend: let in as many as the database can take ([`../ticketmaster`](../ticketmaster/README.md)).

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| Count per night | one simple condition, no puzzle with room numbers | a stay of 30 nights locks 30 rows |
| Rooms are taken before payment | nobody pays for a room that's gone | rooms blocked for 15 minutes by people who leave |
| Everything in one Postgres | transactions do the difficult part | that Postgres is the limit |
| `CHECK` in the database as well | a bug becomes an error, not an overbooking | one more place to change |

Hotels often sell more than they have, because some guests don't come. That is `reserved <= total * 1.1`, in the condition and in the `CHECK`, plus a plan for the evening when everybody comes.

## 10. Questions to expect

**Why not lock in Redis?** The stock is in Postgres, and Postgres already locks. A second lock can expire while the first server is still working, and then you need the condition in the `UPDATE` anyway.

**What if the guest wants two room types?** Take them in one transaction, always in the order of their ids, or two guests can deadlock. If one is full, all of it is undone.

**Payment succeeded, but our server was down?** The payment provider repeats its message until we answer. As a second net, compare open bookings with the provider's list before expiring them.

**How do you change the dates of a booking?** Take the new nights and give back the old in one transaction. Nights in both stay as they are, or you could lose a room you already had.

**How do you test "never"?** With threads and real commits, and with the `CHECK`: it turns a missed race into a visible error instead of a wrong number.

## 11. Run

Needs Postgres.

```bash
bin/setup --skip-server && bin/rails db:seed && bin/rails server   # :8096, also runs the jobs
curl "localhost:8096/v1/hotels/1/availability?check_in=$(date -v+10d +%F)&check_out=$(date -v+12d +%F)"   # macOS date
curl -XPOST localhost:8096/v1/reservations -H 'Content-Type: application/json' -H 'Idempotency-Key: k1' \
  -d "{\"room_type_id\":3,\"check_in\":\"$(date -v+10d +%F)\",\"check_out\":\"$(date -v+12d +%F)\",\"rooms\":1,\"guest\":{\"name\":\"Ana\",\"email\":\"ana@example.com\"}}"
bundle exec rspec
```

To read the code, start with `room_inventory.rb`, then `reservations/create.rb`, `lifecycle.rb` and the specs under "concurrency" in
[`reservations_spec.rb`](spec/requests/reservations_spec.rb).
