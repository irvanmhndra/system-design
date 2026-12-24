# Order book

"Design a stock exchange". People send orders to buy and to sell, the exchange puts
them together. The rules are simple and strict: the best price first, and at the same
price whoever came first. What is hard: everybody wants the same few things at the same
moment, order matters down to the last one, and nothing that was said may be taken back.

Most designs in this repository spread work over many processes. This one does the
opposite: **one thread decides everything**, and that is why it is fast.

- **The book**: adding, trading and cancelling without searching.
- **One thread instead of locks.** No deadlocks, no question who was first.
- **Write first, then do.** Every command is in a journal on the disk before
  anything happens. The state in memory is only what follows from it.
- **The same commands, the same state.** Always, so a crash costs nothing but time.
- **One fsync for many.** Waiting for the disk is what costs; sharing it is the cure.

**In one minute:** all commands go into one queue. One thread takes everything that waits, writes it to a journal, waits once for the disk, then carries the commands out in memory one after the other and answers. The state is never saved as such:
play the journal again and you have it back.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [architecture](#3-architecture) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) · [scaling](#8-scaling-further) ·
[trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**

- Buy and sell orders with a price, or at any price. Cancel.
- Put them together: best price first, then who came first.
- Show the best prices and the last trades.
- Know what everybody has, and what is reserved.

**How well**

- **Fair**: the order of arrival decides, down to the last one.
- **An answer is final**, also when the power fails a millisecond later.
- No money and no shares appear or vanish.
- An answer in milliseconds here, in microseconds in a real one.

**Left out on purpose:** opening auctions, settlement, real money, short selling.

## 2. Estimates

A busy exchange:

| | |
|---|---|
| Commands | 100,000/s for all shares at peak, 9 of 10 are "place" and "cancel" without a trade |
| One hot share | 10,000/s in a bad minute |
| Journal | 100,000 × 150 bytes = 15 MB/s, about 350 GB in a trading day of 6.5 hours |
| Orders waiting | 1M × 200 bytes = 200 MB. Fits in memory easily |
| Time for one command | 3.5 µs in plain Ruby (285,000/s) |
| One fsync | 3 to 5 ms on this laptop |

**What follows from this**

- Everything fits into the memory of one machine, and one thread is fast enough. So don't distribute it.
- Waiting for the disk takes a thousand times longer than the work. Share it: 131 orders with one fsync.
- Orders per share can't be split up, because their order is the whole point. Shares can.

## 3. Architecture

```mermaid
flowchart TB
  C1[request] --> Q[["queue"]]
  C2[request] --> Q
  C3[request] --> Q
  Q -- "all that is waiting" --> J["1. journal + fsync"]
  J --> E["2. engine<br/>one command after the other"]
  E --> A["3. answers"]
  J -.-> D[("disk")]
  D -. "bin/snapshot,<br/>another process" .-> S[("snapshot")]
  D -. "start: snapshot + the rest" .-> E
```

Two orders that arrive at nearly the same moment:

```mermaid
sequenceDiagram
  participant A as Ann
  participant B as Bob
  participant Q as queue
  participant S as the one thread
  participant D as disk
  A->>Q: sell 10 at 1,500
  B->>Q: buy 10 at 1,502
  S->>Q: everything that waits
  Note over S: numbers 41 and 42. From here on the order is fixed
  S->>D: both lines, one fsync
  S->>S: 41: Ann's order waits in the book
  S->>S: 42: Bob buys 10 from Ann, at 1,500
  S-->>A: open
  S-->>B: filled, average price 1,500
```

Ann's answer says "open", although she had sold everything a microsecond later. It was true at command 41. Her next question shows it.

| File | Job |
|---|---|
| [api.rb](lib/exchange/api.rb) | HTTP. Checks everything *before* it gets into the journal |
| [sequencer.rb](lib/exchange/sequencer.rb) | the queue and the one thread |
| [journal.rb](lib/exchange/journal.rb), [snapshot.rb](lib/exchange/snapshot.rb) | the disk |
| [engine.rb](lib/exchange/engine.rb), [book.rb](lib/exchange/book.rb) | the rules. No clock, no file, no random number |

## 4. API

| | |
|---|---|
| `POST /v1/accounts` `{"name"}` | an account with 10,000,000 and 1,000 of each share. The token is shown once |
| `GET /v1/account` | what you have, what is held, open orders |
| `POST /v1/orders` `{"symbol", "side", "kind", "price", "quantity", "client_id"}` | `201`, or `200` for one that was there already |
| `GET`, `DELETE /v1/orders/:id` | look at it, cancel it |
| `GET /v1/market/KOPI` | the best 10 prices of both sides, the last trades |

`504` means: nobody knows whether it was done. Ask again with the same `client_id`.

```
POST /v1/orders {"symbol": "KOPI", "side": "buy", "kind": "limit", "price": 1505, "quantity": 12, "client_id": "a-17"}
201 {"order": {"id": 42, "status": "filled", "filled": 12, "average_price": 1501.0, …},
     "trades": [{"id": 9, "price": 1501, "quantity": 10, "taker": "buy", …}, {"id": 10, "price": 1501, "quantity": 2, …}]}
```

| Status | Means | The client |
|---|---|---|
| `201` | it's in the journal and done | |
| `200` with `repeated` | you sent this before, here is how it is now | |
| `422 too_little`, `would_trade`, `not_enough`, `too_late` | the engine refused it, nothing changed | shows it |
| `503 busy` | 5,000 are waiting, nothing was done | tries again later |
| `504 unknown` | **maybe** done | asks again with the same `client_id` |

## 5. Data model

The truth is one file. A line for each command, with a checksum:

```
5f0c1a9e {"do":"open","name":"Ann","digest":"9b1…","sequence":1,"at":1798000000000}
a41b77d2 {"do":"place","account":1,"symbol":"KOPI","side":"sell","kind":"limit","price":1501,"quantity":10,"client_id":"a-1","sequence":2,"at":…}
0c9e5512 {"do":"cancel","account":1,"order":2,"sequence":3,"at":…}
```

Commands are written down, not results. "Buy 12" is in the journal, "bought 10 from Ann" is not: it follows from everything before.

What follows from it, in memory:

```mermaid
classDiagram
    class Engine {
        sequence
        accounts
        books, one per share
    }
    class Account {
        cash: free and held
        shares: free and held
        orders
        client_ids
    }
    class Side {
        prices, sorted, best last
        levels by price
    }
    class Level {
        price
        quantity
        orders, oldest first
    }
    class Order {
        id = number of its command
        left
        status
    }
    Engine --> Account
    Engine --> Side : buy and sell
    Side --> Level
    Level --> Order
    Account --> Order
```

| What | How | Cost |
|---|---|---|
| best price | last of the sorted array | one step |
| add at a price | hash of levels, then to the end of its orders | one step, or a binary search for a new price |
| next to trade | first of the level's orders | one step |
| cancel | hash lookup by id | one step |

**Free and held.** Bob has 10,000 and wants 5 at 1,000. Now 5,000 are free and 5,000 are held. He gets them at 900: 4,500 are gone, 500 are free again. The sum of free and held only changes when something is really traded.

## 6. Deep dives

### 6.1 The book

```
sell  1,502   Eve 20
      1,501   Ann 10, Bob 5        ← Ann came before Bob
buy   1,499   Dan 30
```

"Buy 12 at 1,505" gets 10 from Ann and 2 from Bob, at **1,501**: the price is that of
the one who waited, and the difference is given back.

[book.rb](lib/exchange/book.rb) keeps the prices in a sorted array and the orders of
one price in a Hash, which remembers the order of insertion. Most orders on a real
exchange are cancelled, and that is where a simple sorted list fails: with 20,000 waiting
orders, a cancel takes 0.2 µs here and 300 µs in the list.

| kind | |
|---|---|
| `limit` | at this price or better; what is left waits |
| `market` | now, at any price, as far as the money goes |
| `ioc` | at this price now; what is left is cancelled |
| `fok` | all of it now, or nothing |
| `post` | only wait; refused if it would trade at once |

- **What an order may cost is held when it comes.** So everything in the book can be paid.
- **Nobody trades with themself.** It would move nothing but the price others see. The
  older order is cancelled.
- **Whole numbers only**, for money and shares.

### 6.2 One thread

Every order changes the same few prices. With locks, threads would wait for each other
nearly always, and pay for the locks on top. Here they put commands into a queue
([sequencer.rb](lib/exchange/sequencer.rb)), and one thread carries them out: 285,000 a
second in plain Ruby. So the engine is never what is slow. The disk is:

| clients at once | orders/s | an answer takes (median) | orders for each fsync |
|---|---|---|---|
| 1 | 371 | 3.0 ms | 1 |
| 8 | 1,481 | 6.0 ms | 4 |
| 64 | 8,490 | 7.3 ms | 33 |
| 256 | 26,880 | 8.6 ms | 131 |

Nobody waits for a batch to fill. While one is being written the next ones arrive, and
all of them are the next batch: the busier it is, the more they share.

(On a Mac, `fsync` alone leaves the data in the drive's own memory. This uses
`F_FULLFSYNC`; without it the first line says 10,000, and it isn't true.)

When 5,000 are waiting, the next one is told so at once, with `503`: nothing was done.

### 6.3 Coming back

The journal has one line for each command, with a checksum. The engine
([engine.rb](lib/exchange/engine.rb)) never looks at a clock, a random number or a
file; the time is part of the command. So replaying the journal leads to exactly the
same accounts, orders and queues.

| the journal | then |
|---|---|
| ends with half a line | cut off: nobody got an answer for it |
| is broken in the middle, or misses a command | it doesn't start. Somebody was told something that is lost, and a person has to look |
| can't be written (disk full, fsync failed) | the exchange stops at once. Memory and disk might differ, and only the disk counts |

**Snapshots** save the replay: 0.07 s instead of 0.6 s for 100,000 commands. Another
process makes them from the journal, so the exchange never stands still for it.
One with a wrong checksum, or one that knows more than the journal, is ignored. They are
only a shortcut.

"Knows more" needs care. After a power cut the journal can be shorter than the snapshot, and then
other commands get the same numbers. One of them can even end at the same byte. Comparing number and
position isn't enough, so a snapshot remembers the last *line* it has seen. A random test found that one.

**A change of the rules is dangerous.** Fix a bug in the engine, and the old journal
replays differently: trades that happened disappear. `bin/snapshot --verify` finds
that. A real one gives every rule a version, and "from now on version 2" is a
command in the journal.

### 6.4 Trying again

The answer may get lost although the order was taken. With the same `client_id`, asking
again returns the order as it is now. The ids are part of the state, so this works
after a crash, too. Finished orders are forgotten after 1,000 more, and their ids with them.

### 6.5 The demo

```
40 traders, 16 seconds
  3 s: killed; back after 0.36 s (19697 commands replayed in 158 ms)
  7 s: killed, with half a line at the end of the journal; back after 0.44 s (41949 commands replayed in 270 ms)
  11 s: a snapshot, then killed; back after 0.23 s (2686 commands replayed in 69 ms)
83280 commands, 49072 orders, 38677 trades; traders asked again 720 times; an answer took 6.7 ms (median)
ok   no money and no shares were made or lost
ok   nobody has less than nothing
ok   all 49072 orders that somebody got an answer about are there, and nothing was taken back
ok   the running exchange said the same as the journal
ok   83280 commands from the beginning, or a snapshot and 19492: the same state
ok   enough happened to mean something
```

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| The process is killed | back in under a second. Whoever had no answer asks again |
| Killed while writing a line | half a line at the end is cut off. Nobody had an answer for it |
| The power fails | the same, because every answer waited for the disk. If pages of the last batch reached the disk in the wrong order, a person has to look first |
| The disk is full, or fsync fails | it stops at once and starts again from what is on the disk |
| The disk is dead | everything is gone. That's why real ones have a second machine |
| Too many orders | `503` at once, instead of longer and longer waiting |
| The clock jumps back | time stands still until it catches up |
| Two are started by mistake | the second one finds the lock and refuses |

## 8. Scaling further

- **A second machine.** The disk of one can die. The journal goes to others before
  anybody gets an answer, and one of them takes over; [kv-store](../kv-store/README.md)
  shows what is hard about that. The engine stays as it is: same commands, same state.
- **More shares than one thread can do**: each thread gets some of them. Then the money of
  an account is the problem, because it is used by all; usually each gets a part of
  it before.
- **An auction in the morning and evening**: orders are collected, and one price is found at
  which most can trade.
- **Limits against accidents**: no trade 10% away from the last price, a pause when it
  falls too fast, a button that cancels everything of one trader.
- **Everybody hears it at the same time**: market data by multicast, with numbers to notice
  what is missing. Here the page asks 2.5 times a second.
- **Settlement**: shares and money really change hands two days later, elsewhere.
- **No Ruby.** Real ones answer in microseconds: no garbage collector, no allocation, one
  processor core that does nothing else.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| One thread | no locks, an order that nobody can doubt | one core is the limit |
| Commands in the journal | small, and complete by definition | every change of a rule must keep old journals right |
| Wait for the disk before answering | an answer is final | milliseconds instead of microseconds |
| Batches that form by themselves | faster when busier | none. That's the nice thing about it |
| Hold the money first | every trade can be paid | money lies still while an order waits |
| Stop on any doubt | never a wrong state | not available until somebody restarts it |

## 10. Questions to expect

**Why not a database?** Every order changes the same few rows, so they'd wait for each other: a few thousand a second at best. The database would do the same as this, with more in between.

**Isn't one thread a bottleneck?** At 285,000 commands a second, no. The disk is slower by far. When it does become one, split by share.

**What does "deterministic" buy?** Recovery, a second machine that follows, tests that repeat exactly, and an answer to "why did this trade happen?" two years later.

**How would you add a replica?** Send it the journal, and answer only when it has it. It runs the same engine. For taking over automatically you need a vote, see [raft](../raft/README.md).

**How do you know that nobody cheats the queue?** The number is given when the thread takes the command from the queue. Everything before that (network, HTTP) isn't fair, and real exchanges give everybody a cable of the same length.

**Where else does this fit?** Seats, auctions, game servers, a bank's ledger: many small changes to a few hot things, where order matters.

## 11. Run

Needs nothing but Ruby. The money is play money.

```bash
cd order-book
bundle install
bin/exchange               # :8140
bin/traders                # in another terminal: people to trade with
bundle exec rspec
ruby script/demo.rb        # 40 traders, and the exchange is killed three times
ruby script/bench.rb       # the numbers below
bin/snapshot --verify      # also while it runs
```

Open http://localhost:8140. Kill `bin/exchange` while you trade and start it again.

To read the code: [book.rb](lib/exchange/book.rb), [engine.rb](lib/exchange/engine.rb), then [sequencer.rb](lib/exchange/sequencer.rb) and [journal.rb](lib/exchange/journal.rb).
