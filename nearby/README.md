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

**In one minute:** drivers' places go to Redis, filed by small squares of the map, because they change all the time and may be lost. Trips go to Postgres, because they may not. Once a second a matcher
takes everybody who waits, finds the free drivers around them, and works out the best pairs for all at once. A unique index makes sure that a driver never has two trips.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [architecture](#3-architecture) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) · [scaling](#8-scaling-further) ·
[trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**

- Drivers send where they are. Riders see free cars around them.
- A rider asks for a ride and gets one driver, who may say no.
- Both see each other's progress, and may cancel.
- Nobody found after two minutes: say so.

**How well**

- **Never two riders for one driver, nor two drivers for one rider.**
- A search takes milliseconds, also downtown.
- An offer within about a second.
- Places may be a few seconds old. A lost place doesn't matter, a lost trip does.

**Left out on purpose:** streets and traffic, prices, payment, chat. For many cities and trips that survive any crash, see [rides](../rides/README.md).

## 2. Estimates

One big country, 1 million drivers online, 10 million trips a day:

| | |
|---|---|
| Places | 1M / 4 s = **250,000 writes/s** |
| Trips | 10M / 86,400 s ≈ 116/s, perhaps 500/s in the evening |
| Changes of a trip | about 6 each: 3,000/s at peak |
| Memory for places | 1M × ~300 bytes (one entry per driver, one in a cell) = 300 MB |
| Trips in Postgres | 10M × ~250 bytes = 2.5 GB a day |

**What follows from this**

- 80 times more writes of places than of trips, and a place is worthless after 15 seconds. That's why they don't share a database.
- 250,000/s is too much for one Redis. But nobody in Jakarta looks for a driver in Medan: split by city.
- A driver's phone asks 15 times a minute anyway, so the answer can carry the offer. No second connection.

## 3. Architecture

```mermaid
flowchart LR
  D["drivers' phones"] -- "every 4 s: I am here<br/>answer: your trip" --> A[API]
  R["riders' phones"] -- "I need a ride<br/>how far is it?" --> A
  A -- "places" --> K[("Redis<br/>a hash for each cell")]
  A -- "trips" --> P[("Postgres<br/>one trip for each driver")]
  M["matchers<br/>once a second"] -- "who is near?" --> K
  M -- "offer" --> P
```

From tapping "ride" to a driver:

```mermaid
sequenceDiagram
  participant R as rider's phone
  participant A as API
  participant P as Postgres
  participant M as matcher
  participant K as Redis
  participant D as driver's phone
  R->>A: I need a ride
  A->>P: insert trip, searching
  loop once a second
    M->>P: who waits?
    M->>K: free drivers around them
    M->>M: best pairs for all
    M->>P: trip is offered to driver 7 (the index allows one)
    M->>K: hide driver 7
  end
  D->>A: I am here
  A-->>D: you have an offer, 10 s
  D->>A: accept
  A->>P: lock the trip, still offered to 7? accepted
  R->>A: how far is it?
  A-->>R: accepted, and where the car is
```

| Part | How many | If it dies |
|---|---|---|
| API | as many as needed | phones try again |
| Matcher | two or more, all doing the same | the other goes on |
| Redis | one here | in 4 seconds all phones have sent their places again |
| Postgres | one | nothing new starts. Rides that go on, go on |

## 4. API

The contract is [`docs/openapi.yaml`](docs/openapi.yaml).

| | | |
|---|---|---|
| `POST` | `/v1/riders`, `/v1/drivers` | the token is shown once |
| `PUT` | `/v1/driver/location` | every 4 seconds. The answer has the driver's trip |
| `POST` | `/v1/driver/offline` | done for today |
| `GET` | `/v1/nearby?lat=&lng=` | cars on the map, rounded to about 100 m |
| `POST` | `/v1/trips` | ask for a ride |
| `GET` | `/v1/trips/:id` | |
| `POST` | `/v1/trips/:id/cancel` | rider |
| `POST` | `/v1/trips/:id/accept`, `/decline`, `/start`, `/complete` | driver |

```
PUT /v1/driver/location {"lat": -6.2001, "lng": 106.8166, "number": 1712}
200 {"recorded": true, "trip": {"id": 31, "status": "offered", "pickup": {…}, "pickup_meters": 420, "offer_expires_at": "…"}}
```

| Status | Means |
|---|---|
| `201`, `200` | a new trip, or the one you have already (a second tap) |
| `409` | too late: `the trip is cancelled` |
| `404` | no such trip, or not yours |
| `503` | without Redis: no map. Trips that exist go on |

`number` rises with each message of a phone, so that an old message that arrives late is ignored.

## 5. Data model

[The migrations](db/migrate/):

```mermaid
erDiagram
    people ||--o{ trips : "rider"
    people |o--o{ trips : "driver"
    trips ||--o{ offers : ""
    people ||--o{ offers : "was asked"
    people {
        string role "rider or driver"
        string token_digest UK
    }
    trips {
        string status
        bigint rider_id FK
        bigint driver_id FK "also while it is only offered"
        float pickup_lat
        float pickup_lng
        int pickup_meters
        datetime offer_expires_at
        datetime searching_since "for the two minutes"
    }
    offers {
        bigint trip_id FK
        bigint driver_id FK
        string outcome "open, accepted, declined, expired, …"
    }
```

| Index or rule | What it is for |
|---|---|
| unique `driver_id` where offered, accepted or riding | **one trip for each driver** |
| unique `rider_id` where the trip isn't over | two taps, one trip |
| `id` where searching or offered | the matcher's question, small however many trips there were |
| unique `(trip_id, driver_id)` on offers | nobody is asked twice |
| check: a driver, or a status without one | no "accepted by nobody" |

In Redis:

| Key | Type | Content |
|---|---|---|
| `cell:qqguyu` | hash | driver → lat, lng, time. Only free drivers |
| `driver:7` | hash | cell, number of the last message, free, lat, lng, time |

## 6. Deep dives

### 6.1 Finding who is near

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

#### Grid or quadtree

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

### 6.2 Places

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

### 6.3 Trips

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

**A bug worth knowing.** "Give up after two minutes" was counted from the moment the rider asked. A driver accepted, was on the way for three minutes and then cancelled. The trip went back to `searching`, was older than two minutes, and ended
as `no_driver` in the same second. Now the time starts again ([trips.rb](app/services/trips.rb)). When a state can be entered twice, `created_at` is the wrong clock.

### 6.4 Who goes to whom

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

### 6.5 The demo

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

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| Redis is gone | no new matches and no map. Accepted rides go on. Back to normal 4 seconds after it returns |
| Redis is wrong about "free" | the offer fails at the index, and the driver is hidden |
| Both matchers make the same offer | one changes the row, the other finds nothing to change |
| A matcher dies between two offers | the rest is matched a second later |
| A driver's phone is silent | gone from the map after 15 s. An open offer ends after 10 s |
| A driver accepts twice, or the answer gets lost | accepting again says yes again |
| Accept and cancel at the same moment | both lock the row. The second one sees what the first did |
| The server is too slow | drivers look silent though they aren't. Watch how old places are |

## 8. Scaling further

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

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| Grid, not quadtree | works in any key-value store, over many processes | crowded cells are slow |
| Places only in Redis | hundreds of thousands of writes a second | a few seconds of blindness after a crash |
| The index decides | no lock service, no race | the matcher must accept being told no |
| Collect for a second | better pairs, all are served | one second more to wait |
| Phones ask, nobody pushes | no open connections, simple servers | an offer can be up to 4 s late |
| Ask one driver at a time | drivers don't race each other | 10 s are lost when one doesn't look |

## 10. Questions to expect

**Why not PostGIS?** It answers "who is near" well. 250,000 updates a second of an index on disk is what it doesn't like. For things that don't move (restaurants) it's the right choice.

**Why not `GEOADD` and `GEOSEARCH` in Redis?** They do the same with one sorted set. All drivers of a city are then one key, which can't be split, and expired drivers have to be removed by hand. Fine for a first version.

**How do you choose the size of a cell?** So that a usual search reads a few cells with a few dozens of drivers. Too small: hundreds of cells for one search. Too big: thousands of drivers read for ten.

**Two riders tap at the same moment, and there is one driver.** Both may see the driver as free. Both `UPDATE`s set `driver_id = 7`, and the unique index lets one commit. The other rider gets the next driver a second later.

**Why not offer to five drivers at once?** Faster, but four of five tap "yes" and hear "too late". They learn to ignore offers.

**How does the rider see the car move?** They ask every few seconds. With a WebSocket it's smoother, the data is the same.

## 11. Run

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

To read the code: [cells.rb](app/services/cells.rb), [locations.rb](app/services/locations.rb) with [move.lua](app/services/move.lua), [trips.rb](app/services/trips.rb),
[matcher.rb](app/services/matcher.rb), then [assignment.rb](app/services/assignment.rb).
