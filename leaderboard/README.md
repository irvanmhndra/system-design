# Leaderboard — "Design a real-time gaming leaderboard"

**In one minute.** "What is my rank?" means counting everybody above me. Postgres needs 33 ms for that in the middle of a million players, with an index as well, because it has to walk past all of them. A Redis **sorted set** keeps counts inside its tree and answers in 0.4 ms. But Redis may lose its last second, or everything, so **Postgres is the truth**: a result is saved there first, once, however often it is sent, and Redis gets the new **sum** and not the points to add. With "only upwards" (`ZADD GT`), updates may then arrive twice or in the wrong order. Whatever is missing is brought back by a sweep every few seconds, and an empty Redis by a rebuild: 22 s for a million players, while new results come in.

## 1. Requirements

- Game servers send results: match, player, points. The network repeats some of them.
- Three boards: all times, this week, today. Top 10, my rank, my neighbours, me among my friends.
- Equal points: who had them first is in front.
- A new result is on the board within a second.
- **No point is ever lost or counted twice.** A rank may be a few seconds old.

Not here: detecting cheaters. The only rule is that results come from game servers and never from a player's phone.

## 2. Estimates

| | |
|---|---|
| Players | 25 million, 5 million of them each day |
| Results | 10 a day each: 50 M / 86,400 s ≈ 600 a second, 3,000 in the evening |
| Reads | the board after each match, a few more: perhaps 10,000 a second |
| Redis | 28 bytes each here (Redis 8.12, B-tree): 700 MB for all times. Older versions use a skip list and several times as much |
| Postgres | results: 50 M × ~100 bytes = 5 GB a day, by far the largest part |

What follows: one Redis is enough for this. Splitting is for ten times as much. Results can be thrown away (or put into cheap storage) when a retry can't come any more.

## 3. Architecture

```mermaid
flowchart LR
  G[game servers] -- "match, player, points" --> A[API]
  P[players] -- "top 10, my rank" --> A
  A -- "1. save once, add up" --> D[("Postgres<br/>the truth")]
  A -- "2. the new sum" --> R[("Redis<br/>sorted sets")]
  D -. "sweep and rebuild" .-> R
```

```mermaid
sequenceDiagram
  participant G as game server
  participant A as API
  participant D as Postgres
  participant R as Redis
  G->>A: match 7: ann, 30 points
  A->>D: insert result, add to 3 sums
  D-->>A: all 530, week 90, day 30
  A->>R: ZADD GT 530, 90, 30
  A-->>G: ok
  Note over G,A: the answer gets lost
  G->>A: match 7: ann, 30 points
  A->>D: is there already
  D-->>A: all 530, week 90, day 30
  A->>R: the same again: no change
```

## 4. API

| | |
|---|---|
| `POST /v1/matches/:match/results` | `{"player": "ann", "points": 30}`, game servers only. Repeat it until it says 200 |
| `GET /v1/boards/:board/top?count=10` | board: `all`, `week`, `day` |
| `GET /v1/boards/:board/players/:player?around=2` | with neighbours; 404 if not on the board |
| `GET /v1/boards/:board/players?ids=ann,bob` | ranks among these, up to 500 |

`422`: nonsense, don't repeat it. `503` on a result: not saved, send it again. `503` on a board: Redis is being filled. No points are lost, show the old one.

## 5. Data model

| Postgres | |
|---|---|
| `results (match_id, player_id, points)` | the primary key makes "sent twice" harmless |
| `totals (board, player_id, points, reached_at)` | a row for each player on each board; `reached_at` decides between equals |

| Redis | |
|---|---|
| `lb:generation` | which set of keys is the current one |
| `lb:building` | the one that is being filled, if any |
| `lb:<generation>:day-2026-12-25:0` … `:3` | a sorted set for each part of a board |

Board names carry the date, so a new day needs no reset at midnight: the first result begins a new board, and the old one expires.

## 6. Deep dives

### Why a database can't count quickly

One million players, median of many tries:

| My rank | Postgres, no index | Postgres, index | Redis |
|---|---|---|---|
| near the top (100th) | 32 ms | **0.2 ms** | 0.4 ms |
| in the middle | 32 ms | 33 ms | **0.4 ms** |
| near the end | 31 ms | 33 ms | **0.4 ms** |
| top 10 | | 0.2 ms | 0.3 ms |

An index finds *a place* quickly, but doesn't know how many entries lie before it. So it walks: 500,000 entries for the 500,000th. In a sorted set each node also knows **how many are below it**, so counting is a walk from the root down.

The other half of the table matters as much: **for the top 10 and the first few hundred, Postgres with an index is as fast.** If nobody asks for rank 512,331, leave Redis out.

### Equal points

Redis sorts equal scores by the member's name: `aaron` beats `zoe` forever. So both parts go into one number (`value.rb`): 22 bits of points, then 31 bits of *time left*, so that earlier is larger. That is 53 bits, exactly what a double holds without rounding. It costs a limit of 4,194,303 points and a precision of one second. Equal in both is the same rank: 1, 2, 2, 4.

### Sums and not steps

`ZINCRBY board 30 ann` is what everybody writes first. If the answer gets lost and the request is sent again, Ann has 60. And if Redis comes back with what it had a second ago, nobody knows which steps are missing.

So Postgres adds up, once, protected by a primary key, and Redis gets the sum. Two sums can overtake each other: 530 is written, and then a late 500. `GT` only accepts larger values, and sums only grow, so the order doesn't matter. (If points can go down, use a version number in the place of `GT`.)

### Dying in between

Between "saved in Postgres" and "written to Redis", a server can die. An outbox would solve it; here something simpler is enough, because writing a sum again is harmless: every process writes all sums that changed since its last round, and a minute more, every 5 seconds. A repeated request does it as well, since it gets the sums back even when it isn't new.

### An empty Redis

An empty board and a lost board look the same: no players. Showing an empty top 10 after a crash would be an answer, and a wrong one. So `lb:generation` must be there, or the API says 503.

Filling takes 22 s for a million players, and results come in all the time. The order makes it safe:

1. `SET building = new`
2. read all sums from Postgres and write them to `new`
3. switch `generation` to `new`

A writer commits to Postgres first, and looks for `building` afterwards. Either it sees `new` and writes there too, or it looked before step 1, and then its commit is in Postgres before step 2 reads. `GT` does the rest when both happen.

An advisory lock in Postgres lets only one process do it.

### A bug we made

If Redis is lost *again*, in the middle of step 2, the second half is written into the new empty one, and step 3 declares it finished: half a board, forever, with ranks that look perfectly fine. Now step 3 is a script that switches only if `building` is still there. It isn't, when Redis was lost.

### Several parts

A board lives in 4 sorted sets, by a hash of the player, so that it can be on 4 servers. Every question is still answered exactly:

- **rank**: how many are above me, in each part, added up;
- **top 10**: the 10 best of each part, merged;
- **neighbours**: the next 5 of each part, merged. All five may be in the same part, so each is asked for five.

Splitting by points (0–999, 1000–1999, …) would ask fewer parts, but players move between them, and nearly everybody is in the lowest one.

## 7. When something breaks

`script/demo.rb`: two API servers, eight game servers that send some results twice. One API server is killed, Redis is replaced by an empty one:

```text
39793 results for 3000 players, 391 requests repeated after an error
ok  Postgres has every point that was sent, once
ok  Redis has the same points as Postgres
ok  every rank is right
```

| What | What players notice |
|---|---|
| Redis is away or empty | no board until it is filled; results are saved |
| Redis comes back a second older | a few points are missing for 5 s |
| An API server dies after saving | the rank comes up to 5 s later |
| Postgres is away | boards work, results are refused and sent again |
| Redis has no memory left | `maxmemory-policy` must be `noeviction`: otherwise it throws whole boards away |

## 8. Scaling further

- **Ranks for hundreds of millions.** Nobody cares whether they are 48,112,907th. Count players per range of points, and say "top 12%". It is one small table.
- **Cache the top 10** for a second in each API server. It is the same for everybody.
- **Write less.** In the evening, collect sums for 100 ms and send the last one of each player.
- **Live boards**: push changes of the top 10 through a WebSocket. Not each player's rank: one result in the middle changes thousands of them.
- **Seasons**: write the final board to Postgres once, and read it from there.

## 9. Trade-offs

| Choice | We get | We pay |
|---|---|---|
| Postgres first, then Redis | no point lost | 1.5 ms for a result instead of 0.1 |
| Sums with `GT` | order and repeats don't matter | points can't go down |
| A sweep, no outbox | no extra table | sums are written a few times for nothing |
| 503 instead of an empty board | nobody sees something wrong | no board for up to 22 s |
| Points and time in one number | one sorted set does it | 4 million points, whole seconds |

## 10. Questions to expect

- **Why not only Redis, with its file on disk?** With `appendfsync everysec` it may lose a second of results. For a game without prizes, fine.
- **Why not a materialized view?** For a board that is refreshed every minute, it is the best answer: ranks for everybody with one query, no Redis at all.
- **How does "this week" work?** As a board of its own, with its own sums. Every result is added three times.
- **Whose midnight?** UTC, for everybody. With local days, a player in Tokyo gets hours before anybody in Los Angeles.
- **Friends?** Ask for their values and sort in the app. A board for each group of friends would be written to by every friend's result.

## 11. Run

```bash
redis-server --port 8349 --save "" &
createdb leaderboard_dev && bin/server              # :8340
curl -X POST localhost:8340/v1/matches/m1/results -d '{"player":"ann","points":30}'
curl localhost:8340/v1/boards/day/top

createdb leaderboard_test && bin/rspec              # needs the Redis on 8349, keys lbtest:*
ruby script/demo.rb                                 # starts its own Redis on 8348
ruby script/bench.rb                                # empties the Redis on 8349
```

Read `value.rb`, `store.rb`, `ranks.rb`, `service.rb`.
