# Nearby

"Design Uber", or the question inside it: "find the drivers near me". Hundreds of
thousands of drivers send their place every four seconds, riders ask who is near,
and at the end exactly one driver drives to exactly one rider.

The interesting parts:

- **"Near" isn't a key.** A database finds what is equal or in a range, on one
  axis. Geohash cells and a quadtree make it searchable, each with its own price.
- **Two kinds of data.** Places are written all the time and worthless after ten
  seconds: Redis. A trip is written six times and must never be wrong: Postgres.
- **One driver, two riders**, at the same moment. An index in Postgres decides, not
  the code.
- **Who goes to whom?** "Everybody gets their nearest driver" is not the best answer.
- **Phones** that are silent, late, out of order, and tapped twice.

```mermaid
flowchart LR
  D["drivers' phones"] -- "every 4 s: I am here<br/>answer: your trip" --> A[API]
  R["riders' phones"] -- "I need a ride<br/>how far is it?" --> A
  A -- "places" --> K[("Redis<br/>a hash for each cell")]
  A -- "trips" --> P[("Postgres<br/>one trip for each driver")]
  M["matchers<br/>once a second"] -- "who is near?" --> K
  M -- "offer" --> P
```

## Run

Needs Postgres and Redis.

```bash
cd nearby
bin/setup --skip-server
bin/rails server           # :8130
bin/cluster                # in another terminal: a matcher and a city of 200 drivers
bundle exec rspec
bundle exec ruby script/demo.rb                       # phones, and everything stops once
RAILS_ENV=test bin/rails runner script/bench.rb       # the numbers below
```

Open http://localhost:8130, tap where you are and where you want to go. The lines are
the cells that the search read. `/docs` shows the API (development only).

## Finding who is near

A geohash turns a place into a short name. [cells.rb](app/services/cells.rb) uses six
letters, about 1.2 × 0.6 km. The driver is in the hash `cell:qqguyu`; a search reads the
cells around it. Three mistakes are easy to make:

- **Looking only in one's own cell.** The driver across the street may be in the next.
- **Stopping at the first ones found.** In the corner of a cell there may be somebody
  further away than a driver in a cell not read yet. So a circle grows, 500 m, 1 km,
  2 km, and only who is inside the circle counts.
- **Forgetting that the world is round.** A degree of longitude is 111 km in Jakarta and
  38 km in Tromsø, and at the date line 180 is next to -180.

The specs compare grid and quadtree with looking at everybody, at all these places.

### Grid or quadtree

50,000 drivers, the 10 nearest, microseconds for each ([bench.rb](script/bench.rb)):

| | a move | a search, evenly spread | a search, city | at the airport |
|---|---|---|---|---|
| look at everybody | 0.1 | 19,800 | 23,000 | 21,000 |
| grid | 1 | 65 | 500 | **3,500** |
| quadtree | 7 | 62 | 63 | 77 |

A quadtree cuts full squares into smaller ones, so the 3,000 cars waiting at the airport
don't matter. But it lives in the memory of one process, and all updates have to get
there. A cell is just a key: any process can write it, Redis can be split by it. So
the grid is used here, and the airport is what to watch. Uber's answer is a grid,
too (H3, with hexagons: all neighbors are equally far away).

## Places

- **Moving is one script** ([move.lua](app/services/move.lua)). Leaving one cell and
  entering another in two steps would show a driver twice, or not at all.
- **Messages overtake each other.** Each has a number from the phone, and older ones are
  ignored. For "how long ago" only Redis's clock counts: phones' clocks are wrong.
- **Who is silent for 15 seconds is gone**, without having to say so.
- **Losing Redis costs four seconds.** Then every phone has sent its place again. No
  backup, no replica needed for the data.
- **Overload looks like a city without drivers.** On a computer with too little CPU the
  demo's phones got through every 5 seconds instead of every 0.6, drivers counted as
  gone, and riders waited 5 seconds instead of 0.7 although nearly everybody was free.
  Nothing was wrong in the books. So watch how old places are, not only errors.
- **"Free" is a copy.** Redis may be wrong about it for a moment: a request that began
  before the offer writes "free" after it. So Postgres is asked with every
  message, which puts it right, and a wrong offer fails at the index.

## Trips

```mermaid
stateDiagram-v2
  [*] --> searching
  searching --> offered: matcher
  offered --> accepted: driver says yes
  offered --> searching: no, or silent for 10 s
  accepted --> searching: driver gives up
  accepted --> riding
  riding --> completed
  searching --> no_driver: after 2 minutes
  searching --> cancelled: rider
  offered --> cancelled: rider
  accepted --> cancelled: rider
```

```sql
CREATE UNIQUE INDEX one_trip_for_each_driver ON trips (driver_id)
  WHERE status IN ('offered', 'accepted', 'riding');
```

An open offer counts as a trip, so nobody is asked by two riders at once. Whatever
matchers, retries or bugs do, the second one gets an error. The same index for
riders makes one trip out of two taps. Every other change locks the trip and looks
again.

Nobody is asked twice for the same trip. A yes after the 10 seconds still counts if nobody
else has it by then: everybody wants this trip to happen.

## Who goes to whom

```
A is 100 m from Ann and 200 m from Bob. B is 300 m from Ann and 2000 m from Bob.
one after the other:  Ann gets A, Bob gets B    2100 m
both at once:         Ann gets B, Bob gets A     500 m
```

So the matcher collects for a second and solves it for all at once with the Hungarian
algorithm ([assignment.rb](app/services/assignment.rb)). Riders who share no driver are
solved apart; groups of more than 100 are served nearest pair first.

| average way to the rider | one by one | all at once | |
|---|---|---|---|
| 10 riders, 100 drivers | 352 m | 348 m | not worth it |
| 30 riders, 40 drivers | 725 m | 670 m | and all are served, not 98% |
| 40 riders, 30 drivers | 942 m | 658 m | see below |

The last row looks best and is a trap. When drivers are few, the cheapest solution leaves
out whoever lives far away, every second again. The first version here did that.
Now each second of waiting counts like 50 meters: it doesn't change who goes to
whom, only who has to wait. (The table is without it.)

## The demo

`script/demo.rb`: 240 drivers and 90 riders over HTTP, 2 API processes, 2 matchers. A
matcher is killed, one freezes, Redis is replaced by an empty one, an API process is
killed. Then what the phones remember is compared with the database. One run:

```
417 completed, 45 cancelled; 540 offers; phones tried again 13 times
a driver said yes after 0.7 s (median), 3.0 s (95%)
phones sent their places within 0.3 s
ok   no driver had two trips at once
ok   no rider had two trips at once
ok   two taps never made two trips
ok   drivers and database agree about all 417 rides
ok   no offer is left open
ok   with a new, empty Redis it went on: 124 rides were accepted after that
```

## What a real one does differently

- **Streets.** A driver 300 m away across the river needs 15 minutes. Real ones take the
  nearest by air as candidates and ask a routing service for the time.
- **A connection that stays open** (WebSocket, MQTT) instead of asking again and again,
  and pushing offers at once.
- **A city is a shard.** Nobody in Jakarta needs a driver in Surabaya, so each city can
  have its own Redis, matcher and trips. In a Redis cluster, move.lua would need both
  cells on one server; with the city in the key they are.
- **Postgres isn't asked with every message.** At 100,000 a second "do they have a trip?"
  comes from a cache.
- **The way that was driven** is kept, for the price and for disputes: a stream into cheap
  storage, not into this database.
- **A driver who disappears after accepting.** Here the rider sees how old the place is
  and can cancel. Giving the trip away automatically is dangerous: when our own
  servers were down for a minute, *all* drivers look silent.
- **Prices** that rise when drivers are few, and money: see [payments](../payments/README.md).
- **False places.** Some drivers send the airport's place from home. Real ones look at
  speed, sensors and cell towers.
