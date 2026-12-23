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

## Run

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

## What it is made of

| | |
|---|---|
| `lib/raft/node.rb` | The rules, and only them: messages and ticks go in, messages and committed entries come out. No sockets, threads or clock, so a test can drive it step by step. |
| `lib/raft/storage.rb` | What must survive a crash: term, vote, the log and a snapshot. `Disk` keeps three files; `Memory` is for the simulation and can "crash" back to its last sync. |
| `lib/raft/store.rb` | The key-value store the log is for, with sessions so a command sent twice happens once. |
| `lib/raft/server.rb` | A node as a process: TCP, the disk, and one thread that does everything in rounds. |
| `lib/raft/client.rb` | Finds the leader, follows hints, and asks again with the same number. |
| `lib/raft/checker.rb` | Linearizability: could a history of calls and answers have happened one at a time? |
| `spec/simulation_spec.rb` | Five nodes, a network that drops, doubles, delays and splits, and crashes before the disk had it. Same seed, same story. |

## The parts that are easy to get wrong

**Only entries of its own term are counted.** An entry from an old term can be on most
machines and still be replaced: its leader died, another leader with a longer log of a newer
term wins, and overwrites it (figure 8 of the paper). So a leader commits an old entry only
together with one of its own, and every new leader writes a no-op first to have one at once.
`spec/node_spec.rb` builds that situation by hand.

**The disk before the network.** A vote or an entry that a node forgets after a crash can
make two leaders in one term, or lose something a client was told is done. Each round, the
server writes everything to the disk (one `F_FULLFSYNC`, Mac's real fsync, for all of it) and
only then sends. A spec records every write, sync and send of every thread to check that.

**Reads are writes in disguise.** A leader that answers reads from its own store may not be
the leader any more: it was cut off, and a new one has accepted writes since. The node does
ReadIndex instead: it notes how far it has committed, sends a heartbeat, and answers once
most of the others confirm, with heartbeats sent after the read arrived. A new leader first
has to commit its no-op, or it doesn't know how far the old one got. That costs a round trip
and no disk write. `--unsafe` turns it off (and the check below) and the demo finds stale
reads on every key.

**Pre-vote and check quorum.** A node behind a broken link would time out, raise its term
and, when it comes back, make the healthy leader step down for nothing. With pre-vote it
first asks "would you vote for me?" without raising anything, and nobody who heard from a
leader lately says yes. The other way round, a leader that hasn't heard from most of the
others within an election timeout steps down instead of believing it still leads.

**A crash while taking a snapshot from the leader.** The snapshot is written, then the log is
replaced. A crash in between leaves the old log, maybe with entries of a leader that lost,
after a snapshot it doesn't continue. The log's first line names the snapshot it belongs to,
and a mismatching log is thrown away. This was a real bug here, found by reading the code again.

**Exactly once.** A client that gets no answer sends the same command again. Each command
carries the client's name and a number, and the store remembers the last answer of each
client (the 1000 most recent ones): the same number gets the same answer, nothing happens twice.

## Numbers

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

## Not here

- **Membership changes**: the five are fixed. Real systems add and remove one at a time.
- **Leadership transfer, learners, witnesses.**
- **Lease reads**: reading without the round trip by trusting clocks for a while.
- **The leader writing to its disk in parallel** with sending, which the paper allows.
- **Multi-Raft**: thousands of small groups, as CockroachDB and TiKV run, instead of one log.
- **Real network security**: nodes and clients talk plain TCP, without authentication.
