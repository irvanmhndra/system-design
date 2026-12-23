# Distributed transactions

A bank whose 30 accounts are spread over three shards, A00 to A29 on shard *number mod 3*.
Moving money from A01 (shard 1) to A02 (shard 2) changes two machines, and either may die
in between. Two ways to make it all or nothing, side by side:

- **Two-phase commit (2PC)**: a coordinator asks both shards to promise, writes "commit"
  to its disk once both said yes, and then tells them. Atomic and isolated, but whoever
  promised must wait, with the accounts locked, until the coordinator says what happened.
- **Saga**: take the money (debit), give it (credit), and if the credit fails, give it
  back (refund). Nothing is ever locked, but between the steps the money is nowhere, and
  anybody can see that.

```mermaid
sequenceDiagram
  participant C as coordinator
  participant S1 as shard 1 (A01)
  participant S2 as shard 2 (A02)
  C->>S1: prepare: A01 -100
  C->>S2: prepare: A02 +100
  S1-->>C: yes (on its disk, A01 locked)
  S2-->>C: yes (on its disk, A02 locked)
  Note over C: "commit" on its disk: from here on it has happened
  C->>S1: commit
  C->>S2: commit
  Note over S1,S2: a shard that waits too long asks: what became of it?
```

## Run

Needs nothing but Ruby.

```bash
cd transactions
bundle install
bin/cluster                # three shards, the coordinator and the page on :8200
bundle exec rspec
ruby script/demo.rb        # both ways, while the coordinator and shards die
ruby script/bench.rb       # the numbers below
```

Open http://localhost:8200. "Let it die at the next" makes the coordinator exit at one
moment: after the votes, right after writing the decision, between telling the two shards,
or in a saga after the debit. `bin/cluster` starts it again 2 s later, as a supervisor
would, and the page shows what the shards do meanwhile. `kill -9` and `kill -STOP` the
shards (`bin/cluster` prints their pids).

## What it is made of

| | |
|---|---|
| `lib/transactions/journal.rb` | Checksummed lines, only appended. Many threads write, and the first to wait syncs for all of them. |
| `lib/transactions/shard.rb` | Accounts, locks, promises and saga steps. Every change is a journal record, applied the same way live and when replayed after a crash. |
| `lib/transactions/coordinator.rb` | Both protocols, the recovery after a crash, and audits. No sockets and no threads of its own, so the simulation can drive it. |
| `lib/transactions/books.rb` | Checks afterwards what every shard really moved against what each client was told. |
| `lib/transactions/service.rb` | Shards and the coordinator as processes over TCP. |
| `spec/simulation_spec.rb` | 600 transfers in one process while the coordinator dies at random failpoints and shards lose what they hadn't synced; then the books must add up. |

## What there is to see

**The moment it happens is one line on one disk.** Before the coordinator writes "commit",
nothing happened, and after it everything has, even if every process dies right then. Hence
the order: the shards' promises on their disks, then the decision on the coordinator's,
then telling them. A spec records every write, sync and send of every thread to check that
nothing is said before it is on the disk.

**Presumed abort.** Only "commit" is written before telling anybody. A coordinator that
comes back knows its commits and resends them; everything else was aborted, by not being
written down. A shard that waits longer than 1.5 s asks, and "I don't know it" means abort.
If it asks while the votes are still coming in, the answer is abort as well, and the
coordinator remembers that it may no longer commit this one. Between appending "commit"
and having it on the disk, the answer is "wait".

**The price of 2PC is the waiting.** Let the coordinator die after the votes, and both
accounts stay locked until it is back: other transfers touching them fail. In the demo,
an audit (which locks all 30 accounts) was running once when the coordinator died, and the
whole bank was frozen for 2 s. A client that asks again too early runs into the locks of its
own first attempt, which nobody has resolved yet. Three-phase commit or Paxos Commit avoid
the blocking, at the price of more messages.

**No waiting in a circle: wait-die.** A transaction that finds an account held either waits
(if it is older than the holder) or gives up at once (if younger). Waits only go from old to
young, so there is no deadlock. The first version had only "give up at once", and the demo
showed what that costs: an audit needs all 30 accounts at once and never got them; not one
of them went through. Now an audit tries again, always as old as its first try, until it is
the oldest and may wait.

**Sagas see the money in flight.** 47 of 48 audits during the saga phase of the demo saw
less than 30,000, up to 844 missing: debited and not credited yet. That is normal for a
saga, and why real ones show "pending" states or put the money on a transit account.

**A saga step happens once, and a refund can't fail.** Every step has a name (`t-17:debit`),
and a shard that is asked again answers as before, so the coordinator can repeat anything it
isn't sure of. A closed account refuses money, but not a refund: a compensation must always
work, or the saga is stuck half way.

## Numbers

`ruby script/demo.rb`: 8 clients, 12 s with 2PC and then 10 s with sagas; the coordinator
dies at each of its failpoints, a shard is killed and another frozen in each phase.

| | |
|---|---|
| Two-phase commit | 462 committed, 1,724 aborted, none without an answer, 20 ms median |
| why aborted | an account was held (1,278), shard 1 was dead (254), too little money (105), closed account (83) |
| audits during 2PC | 9, all exactly 30,000 |
| Saga | 678 done, 80 given back, 181 failed, none without an answer, 38 ms median |
| audits during sagas | 47 of 48 missing money, up to 844 |
| the books afterwards | 3,125 transfers, 2,440 movements: each whole or not at all, none twice, 30,000 in all |

Most 2PC transfers fail on a held account: 8 clients on 30 accounts, each holding two, and
a transfer holds its accounts for the whole protocol. Contention is the other price of 2PC.

`ruby script/bench.rb`, Apple M-series laptop, every process on one machine, each client
on its own two accounts so nobody waits for a lock:

| | 2PC per s | 2PC median | saga per s | saga median |
|---|---:|---:|---:|---:|
| 1 client | 66 | 15.9 ms | 110 | 9.2 ms |
| 4 clients | 93 | 42.3 ms | 143 | 27.7 ms |
| 13 clients | 133 | 96.4 ms | 180 | 71.6 ms |
| 1 client, no fsync | 3,355 | 0.3 ms | 6,349 | 0.2 ms |

A 2PC transfer waits for four syncs in a row (both prepares at once, the decision, then
each commit), a saga for three (its start, the debit, the credit). All four processes sync
the same SSD, and Mac's real fsync takes about 4 ms for the whole drive, so more clients
mostly share syncs rather than run in parallel.

Tests: 43 specs, among them 9 simulations of 600 transfers each with crashes (run with 20
random seeds), and 33 of 33 deliberate bugs caught.

## Not here

- **More than one coordinator**: if its disk is gone, so is every decision. Real systems
  put the decision into a replicated log (Raft, see `../raft`), as Spanner does.
- **Snapshot reads (MVCC)**, which would let an audit read without locking anything.
- **One-phase commit** for transfers that stay on one shard.
- **Shards that keep their journals short**: they grow forever here.
- **Authentication** between the processes.
