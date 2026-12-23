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

```ruby
# lib/rides/trip.rb, shortened: this is the whole trip, and it survives any crash.
ATTEMPTS.times do
  found = w.activity("find_driver", from, tried, rings) or next w.sleep(1.5)
  next unless w.activity("offer", found, w.id)

  answer = w.wait_signal("answer:#{found['driver']}", timeout: 8) # nil if the timer won
  break driver = found if answer&.fetch("accept", false) && w.activity("assign", found, w.id)

  release(w, found)
end
return { "status" => "no_driver" } unless driver

dropped = w.wait_signal("dropped:#{driver['driver']}", timeout: 40)
release(w, driver)
w.activity("charge", w.id, rider, fare)
```

## Run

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

## What it is made of

| | |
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

## What there is to see

**Hexagons, not squares.** A square has 4 neighbours at distance 1 and 4 at 1.41, so a
ring of squares is a lumpy circle. A hexagon's 6 neighbours are all at the same distance
(0.87 km for the 0.5 km cells), and k rings hold 1, 7, 19, 37 cells. The search starts with
4 rings (about 3.5 km) and widens to 7 and 10 when nobody is free.

**Sharding by place, and the line through Jakarta.** A city is a natural shard: a rider in
Bandung never needs a driver in Surabaya. Jakarta is split at the longitude of its 8 km
cells. Near the line, the nearest driver may be on the other side, so a search asks every
shard whose cells are within its rings, and takes the nearest of all the answers; one shard
that doesn't answer leaves a smaller choice rather than an error. In the demo 8 to 12 trips a
run asked both sides.

**Where a driver is, and what a driver is doing, belong to different shards.** The first
version kept both in the shard of the place. Then a driver with an offer crossed the line:
the new shard had never heard of the offer, the old one forgot the driver, and the trip
was lost. The simulation showed it without any chaos at all. Now the place's shard keeps
only "who is where" (and a driver who crosses says goodbye to the old one), while the offer
and the trip are kept by the driver's home shard, chosen from the driver's id. That one
never changes, however far the driver goes.

**Soft state may be forgotten; a promise may not.** Where drivers are lives only in memory:
after a restart a shard knows it again within a ping (0.5 s). The first version kept offers
and assignments in memory too, and the simulation found this: a worker assigns driver 8 to
a trip, the shard says yes, the answer is lost, the shard restarts, the worker asks again,
and the shard, which has forgotten, says no. The workflow takes another driver, and two
drivers come for the same rider. Offers and assignments are now written to the shard's
journal before it answers, and asking again gets the same yes.

**Durable execution is replay.** A workflow is never "running" anywhere. When something
happens (an activity finished, a timer fired, a driver answered) a worker gets the whole
history and runs the code from the top. `w.activity("offer", ...)` finds its result in the
history and returns it at once; the first step with no result is sent back to the engine as
a command, and the code is stopped there (a Fiber). That is why a worker can die at any
point: the next one replays to the same spot. It is also why workflow code must be
deterministic: no clock, no random, no I/O except through activities. The runner checks
that each replayed step is the one in the history, and refuses to go on otherwise, and
`w.version` lets new code take a different path only in workflows started after it.

**A signal and a timer race, and the history says who won.** "Wait 8 s for the driver to
answer" is a durable timer and a signal. Whichever is first in the history wins, every
time the code is replayed. A driver who said yes a moment after the timer fired still lost,
and the trip has already gone on to someone else. An answer that arrives before anybody
waited for it is kept and taken when the code gets there.

**At least once, made exactly once.** An activity is handed out on a 3 s lease. A worker
that doesn't finish in time loses it, and another gets it, so an activity may run twice:
the wallet may be asked to charge twice. Two things make that safe. The engine refuses the
late worker's answer once another has the lease (a token), so the history has one result.
And the wallet charges by the trip's id, answering again what it answered before. In the
demo the wallet lost the answer to about 1 charge in 3 on purpose; 16 to 30 charges a run
were asked again, and none was taken twice.

**A circuit breaker for the phones.** A frozen shard makes every phone wait its whole
timeout. The phones leave a shard that failed alone for a second, then try again. The
first version also counted its own "leaving you alone" refusals as failures, so a shard
that failed once was never asked again: after the demo froze Bandung for 2 s, no Bandung
driver was ever seen again, and 17 of 55 trips found nobody. Now 2 to 4 do.

**A rider's phone asks again too.** Starting a workflow is idempotent by its id, so a phone
whose request got no answer (the engine was down) simply sends it again with the same id,
rather than losing the rider.

**`exit` inside a signal handler.** `bin/shard` once stopped on TERM by calling `exit` from
the thread that handled it, which only ends that thread: the process lived on and kept its
port. A spec sends TERM to each process now; they push to a queue that the main thread
waits on.

## Numbers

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

Tests: 68 specs, and 37 of 37 deliberate bugs caught (an assign without an offer, a
signal that beats an earlier timer, a stale decision accepted, a search that asks one shard,
a wallet that charges twice, …).

## Not here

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
