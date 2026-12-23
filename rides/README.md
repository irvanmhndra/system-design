# Design Uber at scale

Ride hailing in Jakarta, Bandung and Surabaya, built the way the big ones are, small
enough to read in an evening:

- **A hex grid** (like Uber's H3) says where things are. Cells have six neighbours, all
  at the same distance, so "the drivers within 2 km" is a ring of cells.
- **Every city is its own shard**, and Jakarta, too big for one, is two: west and east.
  A rider near the line is searched on both sides (scatter-gather), and drivers cross it
  all day.
- **Every trip is a durable workflow**, as with Temporal or Cadence (which Uber built for
  exactly this). The trip is plain code that reads top to bottom: find a driver, offer,
  wait for an answer, ride, charge. Workers, the engine, shards and the wallet die in the
  middle of it, and the trip carries on where it was.

**In one minute:** the map is cut into hexagons, and groups of them belong to shards. A shard knows which drivers are where, from memory. A trip is a small program, run by a workflow engine that writes down the result of every step. When anything dies, the
program is run again from the start with the written results, and so arrives at the place where it was.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [architecture](#3-architecture) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) · [scaling](#8-scaling-further) ·
[trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**

- Drivers send where they are, in three cities.
- A rider gets the nearest free driver, who has 8 seconds to say yes. Then the next one.
- Pick up, drive, drop off, charge.
- Look inside: every trip's history, step by step.

**How well**

- **Every trip comes to an end**, whatever dies in the middle.
- **One driver per trip, one trip per driver, one charge per ride.**
- A dead shard stops one part of one city, not everything.
- More cities mean more shards, not bigger ones.

**Left out on purpose:** choosing the best pairs for all at once ([nearby](../nearby/README.md) does that), prices that change, real streets.

## 2. Estimates

A country with 1 million drivers online and 10 million trips a day:

| | |
|---|---|
| Pings | 1M / 4 s = **250,000/s** |
| Memory for places | 1M × ~300 bytes = 300 MB for the whole country |
| Trips | ~116/s on average, 500/s in the evening |
| Events in a trip's history | ~18 → 2,100/s, 9,000/s in the evening |
| Histories | 10M × 18 × 150 bytes = 27 GB a day |
| Trips going on at once | 500/s × 20 min = 600,000 |

**What follows from this**

- Memory is no problem. The number of pings is, so shards are for traffic. 25 shards get 10,000 pings a second each.
- 600,000 programs that mostly wait: they can't be 600,000 threads. A waiting trip has to cost nothing but disk. That is what the engine is for.
- 9,000 events a second with an fsync each is too much for one engine. Split by trip id. No trip needs another one.

## 3. Architecture

```mermaid
flowchart LR
  P[phones: drivers and riders] -- "ping: where I am" --> S1[shard jakarta-west]
  P --> S2[shard jakarta-east]
  P --> S3[shard bandung]
  P --> S4[shard surabaya]
  P -- "start a trip, answer an offer" --> E[workflow engine]
  W[workers a, b, c] -- "take work, return decisions" --> E
  W -- "find, offer, assign, release" --> S1 & S2 & S3 & S4
  W -- charge --> Wa[wallet]
```

The whole trip, as code:

```ruby
# lib/rides/trip.rb, shortened: this is the whole trip, and it survives any crash.
ATTEMPTS.times do
  found = w.activity("find_driver", from, tried, rings) or next w.sleep(1.5)
  next unless w.activity("offer", found, w.id)

  answer = w.wait_signal("answer:#{found['driver']}", timeout: 8) # nil if the timer won
  break driver = found if answer&.fetch("accept", false) && w.activity("assign", found, w.id, forever: true)

  release(w, found)
end
return { "status" => "no_driver" } unless driver

dropped = w.wait_signal("dropped:#{driver['driver']}", timeout: 40)
w.activity("release", driver, w.id, forever: true)
w.activity("charge", w.id, rider, fare, forever: true)
```

How that code runs, although nobody holds it in memory:

```mermaid
sequenceDiagram
  participant E as engine
  participant A as worker a
  participant B as worker b
  participant S as shard
  E->>A: trip t-5, history: started
  A-->>E: next: find_driver
  E->>B: do find_driver
  B->>S: who is near?
  B-->>E: driver 8, 0.6 km
  Note over E: written to the history
  E->>A: trip t-5, history: started, find_driver → driver 8
  Note over A: runs the code from the top. find_driver returns at once
  A-->>E: next: offer to driver 8
  Note over A: killed. Nobody notices
  E->>B: trip t-5, the whole history
  B-->>E: next: wait 8 s for an answer
```

| File | |
|---|---|
| `lib/rides/hex.rb` | Pointy-top hexagons in axial coordinates on a flat projection: a cell for a point, its neighbours, the disk of cells within k steps. Two sizes: 8 km cells say which shard owns a place, 0.5 km cells file drivers. |
| `lib/rides/map.rb` | The three cities, which shard owns a place, which shards to ask near a point, and each driver's home shard. |
| `lib/rides/dispatch.rb` | A shard. Where drivers are (soft state, rebuilt from pings) and, for the drivers that live here, their offer and trip (journaled). |
| `lib/rides/workflow.rb` | Runs workflow code against its history: what is in the history is replayed, the first step that isn't becomes a command. |
| `lib/rides/engine.rb` | Histories, decisions and activities handed out on leases, retries with backoff, durable timers, signals. No sockets and no threads, so the simulation drives it. |
| `lib/rides/trip.rb` | The trip workflow and its activities. |
| `lib/rides/wallet.rb` | Charges, once per trip, however often it is asked. |
| `lib/rides/city.rb` | Pretend phones: drivers move, ping, answer offers (or don't); riders ask for rides. |
| `lib/rides/check.rb` | Afterwards: every ride by the driver its workflow names, nobody on two trips at once, every completed trip charged once and only those. |
| `lib/rides/servers.rb` | Shards, engine, wallet, workers and phones as processes over TCP. |
| `spec/simulation_spec.rb` | Everything in one process with a fake clock, while the engine, workers, shards and the wallet crash at random; then the checks. |

## 4. API

Over TCP, one JSON object each way.

| Who | Request | |
|---|---|---|
| **Shard** | `ping`, `leave` | from phones: I'm here; I drove away |
| | `nearest` | place, how many rings, whom not to ask |
| | `poll` | a driver's phone: is there something for me? |
| | `offer`, `assign`, `release` | keep a driver for this trip; it's theirs; let them go |
| **Engine** | start | id, type, input. The same id again does nothing |
| | signal | "driver 8 said yes" |
| | take a decision, decide | worker: give me a history; here is what comes next |
| | take an activity, finish it | worker: give me something to do; here is the result |
| **Wallet** | `charge` | key (the trip), rider, amount |

What the code of a workflow may use ([workflow.rb](lib/rides/workflow.rb)):

| | |
|---|---|
| `w.activity(name, …)` | have it done by a worker, up to 12 tries |
| `w.activity(name, …, forever: true)` | until it works |
| `w.wait_signal(name, timeout:)` | wait for somebody, or for the time to be over |
| `w.sleep(seconds)` | |
| `w.version(change, n)` | old trips take the old way, new ones the new way |

## 5. Data model

Each process has a journal, one line per record. A trip's history in the engine:

| # | Event | |
|---|---|---|
| 1 | `started` | from, to, rider |
| 2 | `activity_scheduled` 1 | `find_driver` |
| 3 | `activity_completed` 1 | driver 8, 0.6 km |
| 4 | `activity_scheduled` 2 | `offer` |
| 5 | `activity_completed` 2 | true |
| 6 | `timer_started` 3 | `answer:…`, in 8 s |
| 7 | `signal` | `answer:…`, accept |
| 8 | `timer_cancelled` 3 | |
| 9 | `activity_scheduled` 4 | `assign` |
| … | | |
| 18 | `completed` | driver, fare |

The number after the name is the *step* in the code. That's how a run finds its results again.

| Who keeps what | In the journal | Only in memory |
|---|---|---|
| Shard of the place | | where drivers are. Back after half a second |
| Home shard of the driver | the offer, the trip | when the phone was last heard |
| Engine | histories, timers | who has which work at the moment |
| Wallet | charges, by trip | |

A driver, seen from the home shard:

```mermaid
stateDiagram-v2
    [*] --> free
    free --> offered : offer (kept 15 s at most)
    offered --> on_trip : assign
    offered --> free : release, or the 15 s are over
    on_trip --> free : release
```

## 6. Deep dives

### 6.1 Hexagons, not squares

A square has 4 neighbours at distance 1 and 4 at 1.41, so a
ring of squares is a lumpy circle. A hexagon's 6 neighbours are all at the same distance
(0.87 km for the 0.5 km cells), and k rings hold 1, 7, 19, 37 cells. The search starts with
4 rings (about 3.5 km) and widens to 7 and 10 when nobody is free.

### 6.2 Sharding by place, and the line through Jakarta

A city is a natural shard: a rider in
Bandung never needs a driver in Surabaya. Jakarta is split at the longitude of its 8 km
cells. Near the line, the nearest driver may be on the other side, so a search asks every
shard whose cells are within its rings, and takes the nearest of all the answers; one shard
that doesn't answer leaves a smaller choice rather than an error. In the demo 8 to 12 trips a
run asked both sides.

### 6.3 Where a driver is, and what a driver is doing, belong to different shards

The first
version kept both in the shard of the place. Then a driver with an offer crossed the line:
the new shard had never heard of the offer, the old one forgot the driver, and the trip
was lost. The simulation showed it without any chaos at all. Now the place's shard keeps
only "who is where" (and a driver who crosses says goodbye to the old one), while the offer
and the trip are kept by the driver's home shard, chosen from the driver's id. That one
never changes, however far the driver goes.

### 6.4 Soft state may be forgotten; a promise may not

Where drivers are lives only in memory:
after a restart a shard knows it again within a ping (0.5 s). The first version kept offers
and assignments in memory too, and the simulation found this: a worker assigns driver 8 to
a trip, the shard says yes, the answer is lost, the shard restarts, the worker asks again,
and the shard, which has forgotten, says no. The workflow takes another driver, and two
drivers come for the same rider. Offers and assignments are now written to the shard's
journal before it answers, and asking again gets the same yes.

### 6.5 Durable execution is replay

A workflow is never "running" anywhere. When something
happens (an activity finished, a timer fired, a driver answered) a worker gets the whole
history and runs the code from the top. `w.activity("offer", ...)` finds its result in the
history and returns it at once; the first step with no result is sent back to the engine as
a command, and the code is stopped there (a Fiber). That is why a worker can die at any
point: the next one replays to the same spot. It is also why workflow code must be
deterministic: no clock, no random, no I/O except through activities. The runner checks
that each replayed step is the one in the history, and refuses to go on otherwise, and
`w.version` lets new code take a different path only in workflows started after it.

### 6.6 A signal and a timer race, and the history says who won

"Wait 8 s for the driver to
answer" is a durable timer and a signal. Whichever is first in the history wins, every
time the code is replayed. A driver who said yes a moment after the timer fired still lost,
and the trip has already gone on to someone else. An answer that arrives before anybody
waited for it is kept and taken when the code gets there.

### 6.7 At least once, made exactly once

An activity is handed out on a 3 s lease. A worker
that doesn't finish in time loses it, and another gets it, so an activity may run twice:
the wallet may be asked to charge twice. Two things make that safe. The engine refuses the
late worker's answer once another has the lease (a token), so the history has one result.
And the wallet charges by the trip's id, answering again what it answered before. In the
demo the wallet lost the answer to about 1 charge in 3 on purpose; 16 to 30 charges a run
were asked again, and none was taken twice.

### 6.8 A circuit breaker for the phones

A frozen shard makes every phone wait its whole
timeout. The phones leave a shard that failed alone for a second, then try again. The
first version also counted its own "leaving you alone" refusals as failures, so a shard
that failed once was never asked again: after the demo froze Bandung for 2 s, no Bandung
driver was ever seen again, and 17 of 55 trips found nobody. Now 2 to 4 do.

### 6.9 A rider's phone asks again too

Starting a workflow is idempotent by its id, so a phone
whose request got no answer (the engine was down) simply sends it again with the same id,
rather than losing the rider.

### 6.10 `exit` inside a signal handler

`bin/shard` once stopped on TERM by calling `exit` from
the thread that handled it, which only ends that thread: the process lived on and kept its
port. A spec sends TERM to each process now; they push to a queue that the main thread
waits on.

### 6.11 When to give up

A bug worth knowing. Every activity had 12 tries, with 17 seconds of pauses between them. That's right for "find a driver": the rider wants to know. For "take the fare" it was wrong. A wallet that was away for a minute ended rides as `failed`: driven and
never charged. And a driver whose shard was away at the end of the ride was never let go, and got no trip any more. The demo's outages were too short to show it.

| Step | Tries | Why |
|---|---|---|
| `find_driver`, `offer` | 12 | somebody is waiting, and nothing has happened yet |
| `release` after a no | 12 | the offer ends by itself after 15 s |
| `assign` after a yes | for ever | only the shard knows whether the driver is ours |
| `release` after the ride | for ever | nothing else ever frees the driver |
| `charge` | for ever | the ride has happened |

**Before the point of no return you may give up. After it you may only be late.**

### 6.12 Numbers

`ruby script/demo.rb`, three runs: 30 s of riders, 25 drivers per city, real processes.
The wallet loses 30% of its answers. Then, in order: the wallet and the engine are
killed with `-9`, worker a is killed, worker b is frozen for 4 s, shard jakarta-east is
killed and shard bandung frozen for 2 s.

| | run 1 | run 2 | run 3 |
|---|---:|---:|---:|
| trips | 55 | 59 | 59 |
| completed / no driver / lost / failed | 52 / 3 / 0 / 0 | 57 / 2 / 0 / 0 | 55 / 4 / 0 / 0 |
| time to a driver, median / 9 in 10 | 3.1 / 7.0 s | 3.3 / 7.7 s | 4.2 / 11.5 s |
| trips that asked both Jakarta shards | 8 | 12 | 11 |
| drivers crossing a shard line | 13 | 10 | 11 |
| leases that ran out (decisions / activities) | 1 / 3 | 4 / 6 | 3 / 5 |
| charges asked again, taken twice | 30, 0 | 28, 0 | 16, 0 |

Every run: every ride by the driver its workflow names, nobody on two trips at once, every
completed trip charged exactly once, no trip without an end.

The simulation (`spec/simulation_spec.rb` and 20 seeds of its hardest level): 2,700 trips,
2,530 completed and 170 without a driver, while shards crashed 938 times, the engine 779
times and workers 4,175 times. No problem found by the checks.

`ruby script/bench.rb`, Apple M-series laptop:

| | |
|---|---:|
| one decision, 10 steps in the history | 0.03 ms |
| one decision, 100 steps | 0.10 ms |
| one decision, 1,000 steps | 1.03 ms |
| engine with fsync: workflows of 10 activities | 23 a second (508 events) |
| engine without fsync | 275 a second (6,064 events) |

Replaying costs in proportion to the history, on every decision: a workflow that loops for
days must start over as a fresh run now and then (Temporal's continue-as-new). The engine
is one process with one journal, and with fsync each decision and each activity result
waits for the disk.

Tests: 69 specs, and 37 of 37 deliberate bugs caught (an assign without an offer, a
signal that beats an earlier timer, a stale decision accepted, a search that asks one shard,
a wallet that charges twice, …).

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| A worker | its work is given to another after 2 to 3 s |
| All workers | trips stand still, and go on when one is back |
| The engine | nothing moves. After the restart, timers that should have fired fire now |
| The shard of a place | no new drivers there for a moment. Places are back after half a second |
| The home shard of a driver | an offer, a yes and the end of a ride wait for it |
| The wallet | the ride is over, the fare is taken later |
| The answer to a charge is lost | asked again, the wallet knows the trip |
| The code was changed and doesn't fit an old history | that trip stops with a message, and is tried again until the right code is there |

## 8. Scaling further

- **Real H3**: hexagons on a sphere (an icosahedron), with 16 resolutions and parents. Here
  they are flat, which is fine for one country.
- **Batch matching**: collecting riders and drivers for a few seconds and matching them all
  at once, instead of the nearest driver for each rider in turn. See `../nearby`.
- **A replicated engine**: one engine with one disk is a single point of failure. Temporal
  keeps histories in Cassandra or a SQL database and shards workflows over many engines;
  see `../raft` for a replicated log.
- **A queue between phones and shards** (Kafka): pings go straight to the shards here.
- **Journals that stay short**: they grow forever.
- **Parallel steps in one workflow**, child workflows, queries and cancellation.
- **Roads**: distances are straight lines, and so are fares and ETAs. No surge pricing.
- **Authentication** between the processes and for the phones.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| Hexagons | all neighbors equally far | harder to calculate than squares, and big ones can't be cut exactly into small ones |
| Shards by place | a search asks one shard, seldom two | drivers cross borders, and downtown is hotter than the suburbs |
| The driver's state by driver, not by place | nothing is lost at a border | a trip talks to two shards |
| Workflow engine | the whole trip on one page, survives anything | one more system, and rules for how code may be written |
| Run again from the start | no state to store besides the history | long histories get slow |
| Nearest driver, one after the other | simple | not the best for all together |

## 10. Questions to expect

**Why hexagons?** Because "within k steps" is nearly a circle. With squares the corners are 41% further away than the sides.

**Why not just states in a table, as in [nearby](../nearby/README.md)?** For one short flow, a table is simpler, and right. A workflow engine pays off when flows get long, wait for days, or call many services: the table then grows a worker, a retry
column and a timeout job for each step.

**How is this different from a queue with retries?** A queue repeats one task. Here the *program* survives, with its variables and its place in the code.

**What must never be in workflow code?** The time, random numbers, network calls, anything that could be different the second time. All of that belongs in activities.

**Jakarta gets too big for two shards. What now?** Cut the cells into three groups. New pings go to the right shard at once, and since places live only half a second, nothing has to be moved. The home shards are chosen by a hash of the
driver, so *those* need care: move the journal, or keep the old home until the trip is over.

**How would you bring the engine to several machines?** Split workflows by id over many engines, and give each a copied log, as with [raft](../raft/README.md).

## 11. Run

Needs nothing but Ruby.

```bash
cd rides
bundle install
bin/cluster                # 4 shards, the engine, the wallet, 3 workers, the phones, the page on :8250
bundle exec rspec
ruby script/demo.rb        # 30 s of riding while everything gets killed and frozen
ruby script/bench.rb       # what replaying and the engine cost
```

Open http://localhost:8250. The maps show the shards' hexagons and every driver: free,
busy, or not heard from. "Ride here" asks for a ride in that city; pick a trip to see its
history, which is all the workflow remembers. "Kill" stops a worker, and `bin/cluster`
starts it again 2 s later, as a supervisor would. `kill -9` or `kill -STOP` the engine,
a shard or the wallet (`bin/cluster` prints their pids) and watch the trips wait and go
on.

To read the code: [trip.rb](lib/rides/trip.rb), [workflow.rb](lib/rides/workflow.rb), [engine.rb](lib/rides/engine.rb), then [dispatch.rb](lib/rides/dispatch.rb) and [hex.rb](lib/rides/hex.rb).
