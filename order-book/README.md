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

```mermaid
flowchart LR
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

## Run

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

| | |
|---|---|
| `POST /v1/accounts` `{"name"}` | an account with 10,000,000 and 1,000 of each share. The token is shown once |
| `GET /v1/account` | what you have, what is held, open orders |
| `POST /v1/orders` `{"symbol", "side", "kind", "price", "quantity", "client_id"}` | `201`, or `200` for one that was there already |
| `GET`, `DELETE /v1/orders/:id` | look at it, cancel it |
| `GET /v1/market/KOPI` | the best 10 prices of both sides, the last trades |

`504` means: nobody knows whether it was done. Ask again with the same `client_id`.

## The book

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

## One thread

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

## Coming back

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

**A change of the rules is dangerous.** Fix a bug in the engine, and the old journal
replays differently: trades that happened disappear. `bin/snapshot --verify` finds
that. A real one gives every rule a version, and "from now on version 2" is a
command in the journal.

## Trying again

The answer may get lost although the order was taken. With the same `client_id`, asking
again returns the order as it is now. The ids are part of the state, so this works
after a crash, too. Finished orders are forgotten after 1,000 more, and their ids with them.

## The demo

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

## What a real one does differently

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
