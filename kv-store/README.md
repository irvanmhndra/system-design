# Distributed key-value store ("Design DynamoDB / Cassandra")

**Dynamo-style**: leaderless, like the Dynamo paper (2007) and Cassandra, the opposite of `../raft`. Any node takes
reads and writes, and conflicts are kept and resolved afterwards instead of being prevented.

Every other app here has one Postgres that is always right. What if the data doesn't fit on one machine? What if a
machine dies, and nobody should notice? Then there is no "always right" any more, and this app is about what you do
instead. It's a database written from scratch: plain Ruby, no Rails, no Postgres, no Redis.

```bash
bundle install
ruby script/demo.rb     # 30 seconds: five nodes, two get killed, the network splits, a sixth joins
```

**In one minute:** hash the key, walk around a ring, and the next three nodes own it. A write is confirmed when two of them have it on disk, a read asks until two have answered, so the two always share
a node. When an owner is down, the next node steps in and gives the data back later. When two people write at once, both values are kept, because each one records what its author had seen. Differences
that nobody noticed are found by comparing hash trees in the background.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [design](#3-high-level-design) · [API](#4-api) · [data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) · [scaling](#8-scaling-further) · [trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

- `get`, `put` and `delete` by key. Nothing else: no search, no joins.
- **More data and more traffic = add machines.** Every machine does the same job, there is no master.
- **One dead machine is normal.** Reads and writes go on, and nothing that was confirmed is lost.
- The client chooses per request: always an answer, or no answer rather than an old one.
- Two people writing at once: never throw one of them away silently.

Out of scope: login and encryption between nodes (they trust each other here), transactions over several keys.

## 2. Estimates

1 billion keys of 1 KB, 100,000 reads/s and 20,000 writes/s:

| | |
|---|---|
| Data | 1 TB × 3 copies = **3 TB**. With room to grow, 10 nodes with 500 GB each |
| Reads | 100,000 × 3 nodes asked (2 must answer) = 300,000/s = 30,000 per node |
| Writes | 20,000 × 3 copies = 60,000/s = 6,000 per node, and as many fsyncs without group commit |
| Failures | A machine fails every ~3 years, so with 1,000 machines **one every day** |

## 3. High-level design

```mermaid
flowchart LR
    client["Client"]
    subgraph ring["Ring: any node can answer any request"]
        n1["n1<br/>coordinator"]
        n2["n2 (owner)"]
        n3["n3 (owner)"]
        n4["n4 (owner, down)"]
        n5["n5 (steps in)"]
    end
    client -- "(1) PUT cart" --> n1
    n1 -- "(2) save, give it a dot" --> n2
    n1 -- "(3) copy" --> n3
    n1 -. "no answer" .-> n4
    n1 -- "(4) copy" --> n5
    n5 -. "(5) later: give it back" .-> n4
    n1 -. "gossip" .- n5
```

The key's hash decides the partition (256 of them), the ring decides the three owners. The write is confirmed after
W = 2 copies are on disk, the third one follows.

### Inside a node

```mermaid
flowchart LR
    put["put"] --> log["Log (WAL)<br/>append + fsync"]
    put --> mem["Memtable<br/>in memory"]
    mem -- "1 MB: flush" --> t3["Table 3 (new)"]
    t3 --- t2["Table 2"] --- t1["Table 1 (old)"]
    t1 & t2 & t3 -- "compact" --> merged["One table"]
    get["get"] --> mem
    get -- "new to old,<br/>bloom filter first" --> t3
```

### Two people at the same time

```mermaid
sequenceDiagram
    participant A as Ana
    participant N as Cluster
    participant B as Budi
    A->>N: GET cart
    N-->>A: [milk], context X
    B->>N: GET cart
    N-->>B: [milk], context X
    A->>N: PUT [milk, eggs], context X
    B->>N: PUT [milk, rice], context X
    Note over N: Budi hadn't seen the eggs: keep both
    A->>N: GET cart
    N-->>A: [milk, eggs] and [milk, rice], context Y
    A->>N: PUT [milk, eggs, rice], context Y
    Note over N: Y covers both: one version again
```

## 4. API

| | |
|---|---|
| `GET /kv/:key` | `{ values, context }`. More than one value: you decide. 404 also has a context |
| `PUT /kv/:key` `{ value, context }` | Any JSON value. `context` = what you've read |
| `DELETE /kv/:key?context=` | |
| `?r=` `?w=` `?strict=true` | How many nodes, and whether only real owners count |
| `GET /owners/:key`, `GET /cluster` | Who has it, who is alive |
| `POST /cluster/leave`, `DELETE /cluster/:id` | This node leaves; a dead one is removed |

```
GET /kv/cart
200 {"key": "cart", "values": [["milk"]], "context": "eyJuMS0zZ…"}

PUT /kv/cart {"value": ["milk", "eggs"], "context": "eyJuMS0zZ…"}
200 {"versions": 1, "context": "eyJuMS0zZ…"}          one version: yours replaced the old one
200 {"versions": 2, "context": null}                  someone else wrote too. Read again before the next write
```

| Status | When |
|---|---|
| `400` | bad key or context, body over 1 MB, a delete without a context |
| `404` | never there, or deleted |
| `409` | too many versions side by side: read, then write with the context |
| `503` | not enough nodes answered |

`503` on a write means **not sure**, not "not saved": copies that exist aren't undone. Just send it again.

## 5. Data model

[`record.rb`](lib/kv_store/record.rb)

```
"cart" → [ { dot: ["n1", 7], context: { "n1": 5, "n2": 3 }, value: [...] }, ... ]
```

The **dot** is the name of a write. The **context** is what its author had seen: "all of n1's writes up to 5, all of
n2's up to 3".

**The rule:** A disappears if the context of B covers A's dot. Worked through:

| Step | Dot | Context | Kept |
|---|---|---|---|
| Ana writes `[milk]` | n1:1 | nothing | n1:1 |
| Ana reads (sees n1:1) and writes `[milk, eggs]` | n1:2 | n1 up to 1 | n1:2. It covers n1:1 |
| Budi had also read n1:1, and writes `[milk, rice]` | n1:3 | n1 up to 1 | n1:2 **and** n1:3. Neither covers the other |
| Ana reads both and writes `[milk, eggs, rice]` | n2:1 | n1 up to 3 | n2:1. It covers both |

In row 3 both writes went through n1, one after the other. A plain counter per node would say that number 3 is newer than number 2, and the eggs would be gone.

On disk, a node's folder looks like this:

| File | What it is |
|---|---|
| `000007.log` | writes since the last flush: checksum, lengths, key, value |
| `000004.table`, … | sorted, never changed: blocks of 4 KB, an index of their first keys, a bloom filter, a footer |
| `MANIFEST` | which tables and which log count. Replaced in one step, so a crash leaves the old or the new list |
| `identity.json` | the name for dots, and the numbers that are reserved |
| `members.json` | who belongs to the cluster |

## 6. Deep dives

### 6.1 Who has which key? [`ring.rb`](lib/kv_store/ring.rb)

`hash % nodes` moves 80% of all keys when a fifth node comes. With **consistent hashing**, only the share of the new node
moves: 1 in 5. Every node stands at 128 places on the circle; with one place each, the shares are very uneven.

### 6.2 How many must answer? [`coordinator.rb`](lib/kv_store/coordinator.rb)

With 3 copies, 2 confirmations and 2 answers, reader and writer always meet in at least one node: **R + W > N**.

| | Good for |
|---|---|
| R 2, W 2 | The usual choice. One node may be down |
| R 1, W 3 | Fast reads, but one dead node stops all writes |
| R 1, W 1 | Fastest. You may read something old |

```mermaid
sequenceDiagram
    participant C as Client
    participant N as Coordinator n1
    participant A as n2 (owner)
    participant B as n3 (owner)
    participant D as n4 (owner, was away)
    Note over A,D: W = 2 was enough: n2 and n3 have version 8, n4 still has 7
    C->>N: GET cart, R = 2
    par ask all three
        N->>B: read
        N->>D: read
        N->>A: read
    end
    D-->>N: 7
    B-->>N: 8
    N-->>C: 8. It has seen 7, so 7 is dropped
    A-->>N: 8 (late)
    N->>D: here is 8 (read repair)
```

Whichever two answer first, at least one of them has the last confirmed write.

### 6.3 CAP, live

The network splits, and only one of a key's three owners is on your side. There are two answers, and no third one:

- **Available** (default): the next nodes on the ring step in ("sloppy quorum"). Every write works. But a read on the
  other side doesn't see it, even with R + W > N, because those were *other* nodes.
- **Consistent** (`?strict=true`): only owners count. This side gets a `503`, the other side goes on.

The demo shows both. When the network is back, both versions are there. (`strict` protects against old reads. It's not
a lock: two strict writes at the same time still give two versions. For "only one may win" you need consensus, like Raft.)

### 6.4 Which write is newer?

Not the one with the later timestamp: clocks on two machines differ, and "last one wins" throws one away (Cassandra
does that). The question is **did B's author know about A?** If A's dot is in B's context, B replaces A. If not, both stay.

A classic vector clock isn't enough: two clients writing through the same node look like one after the other. That's what
the separate dot is for ("dotted version vector").

### 6.5 Four ways to repair

| | Finds | When |
|---|---|---|
| Stepping in: [`handoff.rb`](lib/kv_store/handoff.rb) | Writes during a short outage | The node is back |
| Read repair: [`coordinator.rb`](lib/kv_store/coordinator.rb) | Old copies of popular keys | Someone reads |
| Merkle tree: [`repair.rb`](lib/kv_store/repair.rb) | Everything else | Always, in the background |
| Removing a dead node | A whole missing copy | An operator says so |

Comparing two nodes with a **Merkle tree** costs one hash per partition when they're equal. Only where the hashes differ
do they go down: partition, bucket, key.

```mermaid
flowchart TB
    r["root of partition 17<br/>n2: 9f3 · n3: 1c8 — different"] --> b0["bucket 0<br/>same"] & b1["bucket 1<br/>different"] & b2["bucket …<br/>same"]
    b1 --> k1["apple: same"] & k2["cart: different<br/>→ exchange only this"]
```

### 6.6 Who is alive? [`membership.rb`](lib/kv_store/membership.rb)

Twice a second every node swaps its table with a random other one (**gossip**). If somebody's heartbeat hasn't moved for 3
seconds, they count as down.

**Down doesn't mean gone.** Down only changes whom to ask. Who *owns* the keys changes when an operator says so.
Otherwise each restart would send gigabytes around.

### 6.7 A new node joins: [`transition.rb`](lib/kv_store/transition.rb)

1. Everyone hears about it. New writes go to old *and* new owners, and need one more confirmation.
2. It copies the old data, from two owners of each partition. (Each write is on two of three.)
3. Only now does it answer reads. The old owners give their part away.

```mermaid
stateDiagram-v2
    [*] --> joining : asks any member
    joining --> normal : has copied everything
    normal --> leaving : operator, node is alive
    leaving --> left : has given everything away
    normal --> left : operator, node is dead
    note right of joining : gets writes, answers no reads
```

Skip step 1 or 3, and for a short time reads miss confirmed writes. Only one join or leave at a time.

### 6.8 Deleting is a write

If a delete just removed the key, a node that was away would come back with the old value, and "repair" would spread it
again. So "deleted" is a version too (a **tombstone**), kept for 10 days. **A node that was away longer must be wiped**,
or deleted things come back.

### 6.9 One disk: [`storage.rb`](lib/kv_store/storage.rb)

Only appends, never changes in place (**LSM tree**; Postgres uses a B-tree). Fast writes, but a read may have to look into
several tables. Bloom filters skip ~99% of the useless ones, and compaction keeps the number small.

- **Group commit**: fsync is slow, so many writers share one ([`wal.rb`](lib/kv_store/wal.rb)).
- **After a failed fsync, never confirm anything again.** Trying once more can wrongly report success. Postgres had this
  bug for 20 years.
- **Keys are ordered by hash**, so one partition is one piece of each file. Moving it doesn't read the rest.

### 6.10 Two ports per node

Clients and nodes have separate ports and threads. And a node never calls a third one while answering another node. So
nodes can't wait for each other in a circle.

### 6.11 Bugs found on the way

- **A node that stepped in twice lost a write.** It keeps key K for someone, gives it back, forgets it, and later keeps K
  again. Its new dot 9 now claims "I know all my earlier writes to K", but it has forgotten number 5. Fixed by going on
  under a new name after forgetting ([`identity.rb`](lib/kv_store/identity.rb)). Without that line, the
  [random spec](spec/random_spec.rb) loses items too.
- **The context of a write may not always be returned.** If there's a second version the writer hasn't seen, that context
  covers it, and the next write would delete it silently.
- **Green specs that proved nothing.** I broke the code in 11 places on purpose, and 5 went unnoticed. Each now has a spec.
- **"n1 is down", but it wasn't.** The demo opened a connection per request, and the Mac ran out of ports.

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| One node dies | after 3 seconds everyone knows. Before that, a call to it times out after a second, and a neighbour is asked |
| Two of a key's three owners die | others step in for writes. Reads may miss old data until one owner is back; `strict` says `503` |
| Power fails in the middle of a write | the half record at the end of the log has a wrong checksum and is cut off. It was never confirmed |
| Power fails in the middle of a flush or merge | the old `MANIFEST` counts, the unfinished file is deleted |
| One disk returns wrong bytes | the block's checksum doesn't match. The node says "ask someone else" |
| An `fsync` fails | the node never confirms a write on that log again |
| The network splits | both sides go on, or one side refuses: see 6.3 |
| The coordinator dies during a request | the client gets no answer and asks another node. The write may exist already, so send the same context again |

## 8. Scaling further

What's missing for real use:

1. **Flush in the background.** Here a write waits while the memtable is saved.
2. **Streams instead of batches of 100** when nodes copy terabytes, and a speed limit so that clients don't suffer.
3. **A replaced disk**: remove the node and let it join under a new name. Starting it empty under the old one works, but
   until it's repaired it answers reads with nothing.
4. **Hot keys**: one celebrity's key is on three nodes, no matter how many you have. Cache it in front, or split it.
5. **Racks and zones**: the three owners should not share a power cable.
6. **Compression** and a cache for blocks.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| No leader | any node can answer, no pause when one dies | conflicts exist, and the application has to deal with them |
| Keep both values | nothing is lost silently | every reader must be ready for two answers |
| R 2, W 2 of 3 | sees the last write, survives one dead node | every request waits for the second fastest node |
| Stepping in for a dead owner | writes nearly always work | a read may miss them until they are given back |
| LSM tree | fast writes, simple crash safety | reads look in several places, merging costs disk work later |
| Tombstones for 10 days | deleted things stay deleted | deletes take space, and a node may not be away for longer |
| Dead isn't gone | restarts are cheap | a human (or a careful robot) has to decide |

## 10. Questions to expect

**When this, and when Postgres?** This, when the data doesn't fit on one machine, access is by key, and "always an answer" matters more than "always the last one": carts, sessions, likes. As soon as you need
"only if there is still one left", take a database with transactions.

**Is R + W > N "strong consistency"?** No. It means that a read sees every write that was *confirmed* before it began, as long as only owners answer. A write that failed halfway can be seen, vanish, and be seen again.

**How do you merge two shopping carts?** Take everything that is in either. Then a removed item can come back, which Amazon's paper admits. To do it right, store "added" and "removed" as separate entries
(a CRDT).

**Why three copies?** With two, W = 2 stops at the first failure, and W = 1 may lose data. Three is the smallest number at which one node can be missing for both reads and writes.

**Why 256 fixed partitions, and not just the ring?** Hash trees, handoff and moving all work on "a piece of the data". Fixed pieces have a name that all nodes agree on.

**What does DynamoDB do today?** Not this. The service uses a leader per partition with a consensus protocol, which allows consistent reads and conditional writes. The 2007 paper describes the older, internal system. Cassandra
and Riak followed the paper.

## 11. Run

Needs only Ruby.

```bash
bin/cluster                                   # five nodes, :8121 to :8125
curl -X PUT localhost:8121/kv/cart -d '{"value": ["milk"]}'
curl localhost:8123/kv/cart
curl localhost:8121/owners/cart               # then kill -9 one of them, and read again
curl -X PUT localhost:8121/chaos -d '{"blocked": ["n3", "n4", "n5"]}'   # n1 can't reach them

bin/node n6 --port 8126 --peer-port 8136 --join 127.0.0.1:8131

bundle exec rspec
ROUNDS=100 bundle exec rspec spec/random_spec.rb   # crashes, splits, a lost disk, joins and leaves
```
