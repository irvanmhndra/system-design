# Unique id generator — "Design Snowflake"

**In one minute.** Every row needs an id, and when many servers make rows, one database can't count for all of them. A snowflake is a 64-bit number made from **time, server and a counter**, so a server makes one in memory in 0.35 µs without asking anybody, and sorting by id sorts by time. Two things can make it repeat itself: **a clock that goes back**, and **two servers with the same number**. For the first, stay in the last millisecond for up to 10 ms and refuse beyond that. For the second, borrow the number from Postgres, with a lease that says **which times you may write into ids**, not how long you may work. The next holder may only use later times, so even a server that was frozen and wakes up can't make a duplicate.

## 1. Requirements

- An id for anything: orders, messages, pictures. Unique among all servers, forever.
- 64 bits, so that it fits into a `bigint`. Sorts by time, roughly.
- Tens of thousands per second for each server; more servers, more ids.
- Goes on when the database is away for some seconds.

Not here: ids that can't be guessed. A snowflake says when it was made and by which server. For a password reset link, use random bits.

## 2. Estimates

| | |
|---|---|
| 41 bits of milliseconds | 2^41 ms = 69.7 years, from 2026 to 2095 |
| 10 bits of worker | 1024 servers |
| 12 bits of sequence | 4096 per millisecond = **4 million a second** for each server |
| Postgres asked each time | 35 µs on this machine, without a network. In a data center rather 0.5 ms |

What follows: the sequence is hardly ever used up, worker numbers are what runs out. In a cluster that starts new containers all day, 1024 is not much, so numbers must come back.

## 3. Architecture

```mermaid
flowchart LR
  C[any service] -- "100 ids, please" --> A["id server, worker 0<br/>a clock and a counter"]
  C --> B["id server, worker 1"]
  A -- "every 3 s: may I go on?" --> P[("Postgres<br/>who has which number")]
  B --> P
```

Giving out an id never touches Postgres. The lease is renewed by a thread in the background.

Often there is no id server at all: `Ids::Worker` is a library, and each service has its own. A server of its own is for languages without the library, and saves worker numbers.

## 4. API

| | | |
|---|---|---|
| `POST /v1/ids?count=100` | `{"ids": ["305441741123584", …]}` | up to 10,000 |
| `GET /v1/ids/:id` | `{"time": "…", "worker": 3, "sequence": 0}` | what is in it |

`503`: this server has no number, or its clock is wrong. Ask another one.

Ids are **strings** in JSON. JavaScript only has doubles, which are exact up to 2^53, and a snowflake passes that 25 days after the epoch: `305441741123584001` turns into `305441741123584000`, and the browser opens somebody else's order.

## 5. Data model

```sql
CREATE TABLE workers (
  id      integer PRIMARY KEY,         -- 0 to 1023
  holder  text,
  epoch   bigint NOT NULL DEFAULT 0,   -- how often it was given out
  till    bigint NOT NULL DEFAULT 0    -- no id of a holder has a later time
);
CREATE TABLE blocks (name text PRIMARY KEY, next bigint NOT NULL);
```

## 6. Deep dives

### The 64 bits

`0 | 41 bits time | 10 bits worker | 12 bits sequence`. The first one stays 0 because `bigint` and most languages are signed. Time is first, so it decides when sorting. "Roughly" by time: two servers in the same millisecond, or with clocks 5 ms apart, are in any order.

Because time is in the id, "everything since yesterday" is a range of the primary key: `WHERE id >= Layout.first_at(yesterday)`. No index on `created_at`.

### A clock that goes back

NTP corrects clocks, virtual machines move. If the clock goes from 105 back to 100 and we just go on, the ids of 101 to 105 are made again.

- **Up to 10 ms:** stay at 105 and count the sequence on. If all 4096 are gone, wait.
- **More:** refuse. How long to wait would be a guess, and another server can answer.

After a restart nobody remembers the last time. The lease does: `after` is a time that no earlier holder went beyond.

### Two servers with the same number

The simple way is a number in each server's config. Then somebody copies a config file, or a container starts before the old one has stopped. `script/demo.rb` does it: **nearly half of 400 ids are duplicates**. Nothing complains until a primary key does, or until it doesn't.

So numbers are borrowed. The usual lease says "you may work for 10 seconds". That isn't enough: a server that is frozen right after checking its lease (garbage collection, a paused machine) wakes up later and goes on, and doesn't know. Raft and lock services solve that with a fencing token that the storage checks. Here there is no storage that could check.

But an id has a time in it. So the lease is about **that** time:

- "You may write times after `after`, up to `till`."
- The number is given to somebody else only when the database's clock is past `till`, and their `after` is the old `till`.

The windows of two holders don't overlap, so neither do their ids. It doesn't matter when the frozen one wakes up: its clock says 10:07, its lease ends at 10:05, it refuses. If its clock is wrong too and says 10:04, it makes a perfectly good id that nobody else can make.

Whose clock is right doesn't matter for uniqueness, only for work: a server whose clock is more than the lease ahead or behind can't make ids at all, which is what you want to hear about.

### Three bugs we made

**A refusal that left something behind.** The generator changed its counter first and checked the clock and the lease after it. When the check refused, the counter had moved but the time hadn't: the next id in the same millisecond began at 1 again, a duplicate. And with a full sequence and a broken clock, the counter stood at 4096, one more than fits, and spilled into the worker's bits. 31 specs were green, and the demo with millions of ids as well. Both came up while writing the same thing in another language. Now the state changes in the last line, when nothing can refuse any more.

**A connection that stays broken.** When the connection to Postgres broke, the background thread printed an error, and then the same error every 3 seconds. A broken connection stays broken; nobody opened a new one. After a restart of Postgres that took one second, every server worked perfectly until its lease ran out, and then never again. Now a dead connection is reset before the next question. "Goes on without the database" is easy to test; "finds back" is what we had forgotten.

### Other ways

| | Size | Order | Needs | Good for |
|---|---|---|---|---|
| one sequence in Postgres | 8 bytes | exact order of numbers | a round trip each time | nearly everything |
| blocks (`blocks.rb`) | 8 bytes | none between servers | the database once per 1000 | short numbers, no clocks |
| snowflake | 8 bytes | by time, roughly | a number for each server, good clocks | many servers, small keys |
| UUID v7 | 16 bytes | by time, roughly | nothing | many servers, if 16 bytes are fine |
| UUID v4 | 16 bytes | none | nothing | things nobody may guess |

**Blocks** take 1000 numbers with one `UPDATE … RETURNING` and give them out from memory. A crash loses the rest of a block, so there are gaps. A Postgres sequence has gaps as well: a transaction that is rolled back doesn't give its number back. Invoice numbers without gaps need a row that is locked until commit.

### What an id does to its index

`script/bench.rb`, 6 million rows, Postgres 18:

| | Size of the primary key | Written to the log |
|---|---|---|
| bigint, counted | 135 MB | 831 MB |
| snowflake | 135 MB | 831 MB |
| UUID v7 | 189 MB | 934 MB |
| UUID v4 | 255 MB | 1,330 MB |

New snowflakes go to the right end of the B-tree, where pages get full. A random id goes anywhere: full pages are split in halves, and nearly every page of the index is changed again after each checkpoint, and then written to the log as a whole. The times of the run were too noisy to compare (another program was busy); the index was only just growing out of the 128 MB of `shared_buffers`, where random ids begin to hurt.

## 7. When something breaks

| What | What happens |
|---|---|
| Postgres is gone | ids for the rest of the lease (up to 10 s), then 503. After it's back, within 3 s |
| An id server dies | ask another. Its number is free after 10 s |
| It is frozen, somebody gets its number, it wakes up | its times are over: it refuses, and borrows another number |
| The clock goes back by 5 ms | nobody notices |
| It goes back by a minute | this server refuses until it is right |
| A clock is a minute ahead | outside the lease: refuses |
| All 1024 numbers are taken | the new server says 503 and asks again every 3 s |
| Postgres loses its last seconds (failover to a copy that is behind) | **duplicates are possible**: the copy may give out a number that was just taken. Use a synchronous copy, or wait one lease after a failover |

## 8. Scaling further

- **Data centers.** Split the 10 bits, 5 for the place and 5 for the server, with one registry in each place. Then no place needs another one.
- **More servers than numbers.** Sonyflake: 10 ms units, 16 bits of server, 174 years, but only 25,600 per second each. Or UUID v7.
- **Sharding.** Instagram puts the shard into the id, so the id says where the row is.
- **Don't let the world count you.** Order numbers 1000 on Monday and 1500 on Tuesday tell everybody your sales. A snowflake doesn't, but it tells when. Show a random public id next to the inner one if that matters.

## 9. Trade-offs

| Choice | We get | We pay |
|---|---|---|
| Time in the id | sorts, small index, ranges | depends on clocks, tells the time to everybody |
| A lease on times | no duplicates, whatever freezes | a registry |
| Refuse when the clock is wrong | never a duplicate | an id server that doesn't work |
| 64 bits | half the size of a UUID | server numbers have to be handed out |

## 10. Questions to expect

- **Why not UUID v4?** Works everywhere without a thought. The index is twice as large and changed all over. If you want a UUID, take v7.
- **Why not one Postgres sequence?** For most apps: do. When there are many databases, or ids are needed before anything is saved, it stops working.
- **Why not Redis `INCR`?** Fast, but it is one server again, and if it loses its last second in a crash, it gives numbers out again.
- **Are snowflakes strictly in order?** On one server yes, between servers no. Something that needs exact order needs one place that decides it.
- **Leap seconds?** Clocks today are smeared: they run a bit slower for a day. If one does jump, it is a clock going back by a second: refused, for a second.
- **What if the 69 years are over?** Then `pack` would need the 64th bit. Somebody will have to think of something in 2095.

## 11. Run

```bash
createdb ids_dev && bin/server                    # :8330, start more with PORT=8331
curl -X POST 'localhost:8330/v1/ids?count=3'

createdb ids_test
bin/rspec
DATABASE_URL=postgres://127.0.0.1/ids_test ruby script/demo.rb    # kills and freezes servers
DATABASE_URL=postgres://127.0.0.1/ids_test ruby script/bench.rb
```

Read `layout.rb`, `snowflake.rb`, `registry.rb`, `worker.rb`; then `blocks.rb` and `uuid7.rb`.

The demo: 3 servers, 12 clients, one server killed, one frozen until its number belonged to somebody else, then woken up.

```text
12833100 ids, 370 answers 503, 498 requests failed
ok  no id was given out twice
with a copied config file: 194 duplicates among 400 ids
```
