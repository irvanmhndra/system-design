# Raft

Five machines that agree on one log of commands, with no machine that decides alone. Most of
them have to say yes to everything: a leader, and every entry. So any two majorities share a
machine, and that machine remembers. Two of the five can die or hang and nothing is lost or
said twice; with three gone it waits, and is right again when they come back.

On top of the log runs a small key-value store with put, compare-and-set and delete.
Mini Kafka needs exactly this for its controller, which is still a single machine there.

- **Terms**: time is cut into terms, each with at most one leader. Every message carries one;
  whoever sees a higher term has missed something and follows.
- **Election**: a follower that hears nothing for a random while asks for votes. Each machine
  votes once a term, and only for somebody whose log has everything its own has.
- **Replication**: the leader sends its entries along with the one before them. A follower
  that has something else there says no, and the leader goes back until they agree.
- **Commit**: an entry is safe once most have it, and the leader counts only entries of its
  own term (below). Then every machine applies it to its store, in the same order.

**In one minute:** one machine is the leader, and everybody writes through it. It sends each command to the others, and once most have it on their disks, it is final. When the leader is silent, somebody else asks for votes, and only a machine that has everything
final can win. So there is never a second truth, and two of five machines may be gone.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [architecture](#3-architecture) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) · [scaling](#8-scaling-further) ·
[trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**

- Keep a list of commands that is the same on all machines.
- Go on by itself when some of them die.
- On top: a key-value store with put, delete, and "change it only if it is still X" (compare-and-set).

**How well**

- **Strictly correct.** Every read sees every write that was confirmed before it (linearizable).
- With 5 machines, 2 may be dead, slow or cut off.
- With 3 gone, it says nothing rather than something wrong.
- A new leader within about a second.

**Left out on purpose:** adding machines while it runs, and machines that lie (that needs other algorithms).

## 2. Estimates

How many machines?

| Machines | Most of them | May fail |
|---|---|---|
| 1 | 1 | 0 |
| 2 | 2 | 0, worse than one |
| **3** | 2 | 1 |
| 4 | 3 | 1, no better than three |
| **5** | 3 | 2 |
| 7 | 4 | 3, and every write waits for four |

How long does a write take?

| Step | One data center | Three regions |
|---|---|---|
| to the leader's disk | 0.1 to 4 ms | the same |
| there and back to the second fastest of four | 0.5 ms | 30 to 80 ms |
| to their disks | 0.1 to 4 ms | the same |

**What follows from this**

- Odd numbers, usually 3 or 5.
- It gets *slower* with more machines, never faster. Raft is for being right, not for capacity.
- So put little into it: who leads, settings, locks, metadata. Or have many small groups, each with its own part of the data.
- Batches save it: 64 clients share the fsyncs and get 15 times as much done.

## 3. Architecture

```mermaid
sequenceDiagram
  participant C as client
  participant L as leader (term 3)
  participant F1 as follower
  participant F2 as follower
  C->>L: put city Bandung (client c-7, number 12)
  Note over L: entry 41, term 3, to the disk first
  L->>F1: entries after 40 (which was term 3)
  L->>F2: entries after 40 (which was term 3)
  F1-->>L: I have up to 41 (on the disk)
  Note over L: 41 is on 2 of 3: committed, applied
  L-->>C: ok
  F2-->>L: I have up to 41
  L->>F1: heartbeat: committed up to 41
```

The three roles:

```mermaid
stateDiagram-v2
    [*] --> follower
    follower --> asking : silence for a random while
    asking --> candidate : most would vote for me
    asking --> follower : a leader is there
    candidate --> leader : most voted for me
    candidate --> asking : nobody won, wait and try again
    candidate --> follower : somebody else won
    leader --> follower : saw a higher term, or most are silent
```

"Asking" is the pre-vote. It changes nobody's term.

| File | |
|---|---|
| `lib/raft/node.rb` | The rules, and only them: messages and ticks go in, messages and committed entries come out. No sockets, threads or clock, so a test can drive it step by step. |
| `lib/raft/storage.rb` | What must survive a crash: term, vote, the log and a snapshot. `Disk` keeps three files; `Memory` is for the simulation and can "crash" back to its last sync. |
| `lib/raft/store.rb` | The key-value store the log is for, with sessions so a command sent twice happens once. |
| `lib/raft/server.rb` | A node as a process: TCP, the disk, and one thread that does everything in rounds. |
| `lib/raft/client.rb` | Finds the leader, follows hints, and asks again with the same number. |
| `lib/raft/checker.rb` | Linearizability: could a history of calls and answers have happened one at a time? |
| `spec/simulation_spec.rb` | Five nodes, a network that drops, doubles, delays and splits, and crashes before the disk had it. Same seed, same story. |

## 4. API

For clients, over TCP:

| Request | | Answer |
|---|---|---|
| `write` | op (`put`, `cas`, `delete`), key, value, expect, **client, seq** | the result, once it is final |
| `read` | key | the value |
| `status` | | role, term, how far, the last entries |

| Error | Means | The client |
|---|---|---|
| `not_leader` | with a hint who is | asks there |
| `not_ready` | just elected | asks again in a moment |
| `lost` | another leader came before it was final | sends it again |
| `timeout` | **maybe** done | sends it again, with the same `seq` |

Between the machines, four kinds of question:

| Message | Says | Answer |
|---|---|---|
| `pre_vote`, `vote` | my term, my last entry | yes or no |
| `append` | the entry before these, the entries, how far it's final | I have up to here, or: try further back |
| `heartbeat` | I'm still the leader, how far it's final | yes |
| `snapshot` | here is everything, you're too far behind | I have up to here |

## 5. Data model

Each machine keeps three files:

| File | Content | Written |
|---|---|---|
| `state` | term, and whom I voted for in it | new file, then renamed |
| `log` | `base 0 0`, then a line per entry: checksum, index, term, command | only appended, or cut at the end |
| `snapshot` | the whole store up to an index | new file, then renamed |

```
base 2000 3
8c1f02aa [2001, 3, {"op":"put","key":"city","value":"Bandung","client":"c-7","seq":12}]
19e0c4d1 [2002, 4, null]
```

`null` is the empty entry with which a leader begins its term.

| In memory, and why it may be forgotten | |
|---|---|
| how far it is final (`commit`) | the leader says it again |
| who leads | a heartbeat comes soon |
| the store itself | snapshot, then the log from there on |
| leader only: how far each other one is | starts with a guess, and corrects it |

What makes sense of all this are two rules. **Same index and same term mean the same entry, and the same entries before it.** And **an entry that is final is in the log of every later leader.**

## 6. Deep dives

### 6.1 A follower with a wrong log

A leader died with entries that nobody else had. It comes back as a follower:

```
              38  39  40  41  42
leader        2   2   3   3   3      (terms)
follower      2   2   2   2
```

| The leader sends | The follower | |
|---|---|---|
| entries after 42 (term 3) | "I end at 41" | the leader goes back |
| entries after 41 (term 3) | "I have term 2 there. Try after 38" | a whole term at once, not entry by entry |
| entries after 38 (term 2) | "that fits" | cuts off its 40 and 41, takes the leader's |

May it throw away 40 and 41? Yes: if most had had them, this leader couldn't have been elected without them.

### 6.2 Only entries of its own term are counted

An entry from an old term can be on most
machines and still be replaced: its leader died, another leader with a longer log of a newer
term wins, and overwrites it (figure 8 of the paper). So a leader commits an old entry only
together with one of its own, and every new leader writes a no-op first to have one at once.
`spec/node_spec.rb` builds that situation by hand.

### 6.3 The disk before the network

A vote or an entry that a node forgets after a crash can
make two leaders in one term, or lose something a client was told is done. Each round, the
server writes everything to the disk (one `F_FULLFSYNC`, Mac's real fsync, for all of it) and
only then sends. A spec records every write, sync and send of every thread to check that.

### 6.4 Reads are writes in disguise

A leader that answers reads from its own store may not be
the leader any more: it was cut off, and a new one has accepted writes since. The node does
ReadIndex instead: it notes how far it has committed, sends a heartbeat, and answers once
most of the others confirm, with heartbeats sent after the read arrived. A new leader first
has to commit its no-op, or it doesn't know how far the old one got. That costs a round trip
and no disk write. `--unsafe` turns it off (and the check below) and the demo finds stale
reads on every key.

### 6.5 Pre-vote and check quorum

A node behind a broken link would time out, raise its term
and, when it comes back, make the healthy leader step down for nothing. With pre-vote it
first asks "would you vote for me?" without raising anything, and nobody who heard from a
leader lately says yes. The other way round, a leader that hasn't heard from most of the
others within an election timeout steps down instead of believing it still leads.

### 6.6 A crash while taking a snapshot from the leader

The snapshot is written, then the log is
replaced. A crash in between leaves the old log, maybe with entries of a leader that lost,
after a snapshot it doesn't continue. The log's first line names the snapshot it belongs to,
and a mismatching log is thrown away. This was a real bug here, found by reading the code again.

### 6.7 Exactly once

A client that gets no answer sends the same command again. Each command
carries the client's name and a number, and the store remembers the last answer of each
client (the 1000 most recent ones): the same number gets the same answer, nothing happens twice.

### 6.8 Numbers

Apple M-series laptop, Ruby 3.4, everything on one machine, `ruby script/bench.rb`:

| | per second | median |
|---|---:|---:|
| 3 nodes, 1 client, fsync | 136 | 7.0 ms |
| 3 nodes, 8 clients | 345 | 23.5 ms |
| 3 nodes, 64 clients | 2,119 | 31.1 ms |
| 3 nodes, 64 clients, no fsync | 19,990 | 3.1 ms |
| 5 nodes, 64 clients | 1,591 | 39.5 ms |
| reads (ReadIndex), 3 nodes, 8 clients | 9,980 | 0.8 ms |

A write waits for two real fsyncs one after the other, the leader's and a follower's; 64
clients share them, which is where the factor 15 comes from. Without fsync it is 9 to 43 times
faster, and a power cut could lose what was acknowledged.

`ruby script/demo.rb`: 8 clients (two only read) on 12 keys for 20 seconds, while the
leader is killed, cut off and frozen, two followers die, and then three nodes at once, which
stops everything until they return. 6,052 operations, none without an answer, five terms.
Every key's history was linearizable, and all five nodes ended at entry 2,154 with the same
data. A write took 23 ms, a read 12 ms (median); the longest silence was 2.1 s, the time
with only two nodes left. With `--unsafe`, the cut-off leader went on answering the two
readers, and the checker found stale reads on 12 of 12 keys.

Tests: 40 specs, 6 random chaos simulations per run (run with 24 seeds), and 41 of 42
deliberate bugs caught. The one that isn't, answering a read before the store got that far,
can't happen in the server's order of things; the check stays as a second line.

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| A follower dies | nothing. When it's back, it gets what it missed, or a snapshot |
| The leader dies | nobody answers for half a second to a second, then there is a new one |
| The leader freezes and wakes up | it hears of a higher term and follows. Until then its writes don't become final, its reads aren't confirmed |
| The network splits 3 and 2 | the three go on, the two answer nothing |
| It splits 2, 2 and 1 | nobody goes on until something heals |
| Two ask for votes at once | nobody wins, both wait a different while |
| Messages come twice, late, or in the wrong order | term and index tell what is old |
| A machine loses its disk | it must not come back under the same name: it has forgotten its votes |

## 8. Scaling further

- **Membership changes**: the five are fixed. Real systems add and remove one at a time.
- **Leadership transfer, learners, witnesses.**
- **Lease reads**: reading without the round trip by trusting clocks for a while.
- **The leader writing to its disk in parallel** with sending, which the paper allows.
- **Multi-Raft**: thousands of small groups, as CockroachDB and TiKV run, instead of one log.
- **Real network security**: nodes and clients talk plain TCP, without authentication.

How others use it: etcd (and so Kubernetes) is one group with little data. CockroachDB, TiKV and Spanner (with Paxos) have a group for every 100 MB or so, thousands of them, and spread the leaders over all machines.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| One leader | easy to understand, one order | everything goes through one machine |
| Most must agree | never two truths | nothing works without a majority |
| Disk before answering | a crash forgets nothing | two fsyncs one after the other |
| Reads ask the others | never an old value | a trip over the network for each read |
| Pre-vote | a returning machine doesn't disturb | one more round before an election |
| Snapshots | the log stays short | the store is written out as a whole |

## 10. Questions to expect

**Raft or Paxos?** The same guarantees. Raft is Paxos with a strong leader and rules that fit on one page, so more people get it right.

**Can there be two leaders?** At the same moment, yes: an old one that doesn't know it yet. In the same *term*, never. And the old one can't make anything final.

**What is a term?** A clock that counts elections instead of seconds. Whoever has the lower number is out of date.

**Why are election times random?** So that not everybody asks at once. With equal times, all vote for themselves, nobody wins, and that again and again.

**Why not read from any follower?** It may be behind. If "a second old" is good enough, do it, and say so in the API.

**Raft or Dynamo style ([kv-store](../kv-store/README.md))?** Raft when a wrong answer is worse than none: locks, money, who leads. Dynamo when no answer is worse than an old one: carts, likes, sessions.

**How do you test something like this?** With a pretend network that loses, repeats and delays, crashes at random, and a checker that looks at the history. Tests written by hand find what you thought of.

## 11. Run

Needs nothing but Ruby.

```bash
cd raft
bundle install
bin/cluster                  # five nodes and the page on :8170
bundle exec rspec
ruby script/demo.rb          # 8 clients while nodes die, hang and get cut off; then checked
ruby script/demo.rb --unsafe # the same mistake most people make with reads
ruby script/bench.rb         # the numbers below
```

Open http://localhost:8170. "Cut off" puts a node behind a broken network, `kill -9` (pids
from `bin/cluster`) crashes it, `kill -STOP` freezes it. Every box is an entry, colored by
its term; a dashed one is not committed on that node yet. Cut the leader off and write to it
directly, and you can watch its entry being replaced when it comes back:

```bash
curl -X POST localhost:8170/isolate -H 'content-type: application/json' -d '{"node":5}'
```

To read the code: [node.rb](lib/raft/node.rb) is all of Raft in 350 lines. Then [server.rb](lib/raft/server.rb) and [storage.rb](lib/raft/storage.rb).
