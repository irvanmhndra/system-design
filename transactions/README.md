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

**In one minute:** two-phase commit first collects a promise from every shard, then writes the decision down in one place, then tells everybody. A saga does one step after the other, and undoes the first when the second fails. The first is exact and can get
stuck, the second never gets stuck and shows half-done work. Both run here on the same bank, so you can compare them.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [architecture](#3-architecture) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) · [scaling](#8-scaling-further) ·
[trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**

- Move money from one account to another, on the same shard or on two.
- Say no when there is too little money, or the account is closed.
- Add up all accounts at one moment (an audit).
- Do it in two ways, and let you kill any part at the worst moment.

**How well**

- **All or nothing**: never taken from one and not given to the other.
- **Once**, however often a client asks.
- After any crash it finds its way back alone.
- For two-phase commit: nobody ever sees a half-done transfer.

**Left out on purpose:** interest, currencies, users. For a system with a real provider outside, see [payments](../payments/README.md).

## 2. Estimates

A bank with 10 million transfers a day:

| | |
|---|---|
| Transfers | 116/s, perhaps 1,000/s on payday |
| On two shards | with 16 shards, 15 of 16 transfers touch two |
| Disk writes, 2PC | promise, decision, commit: 4 fsyncs one after the other (the two commits are told one by one) |
| Time, 2PC | on a server SSD 4 × 0.1 to 1 ms, plus 3 trips over the network: 2 to 6 ms |
| How long an account is locked | all that time |
| Most transfers one account can make | 1 / 5 ms = **200/s** |

**What follows from this**

- The number of transfers isn't the problem. *One hot account* is: 200 a second, however many shards there are.
- Splitting by customer instead of by account number keeps many transfers on one shard, where an ordinary transaction is enough. The best distributed transaction is none.

## 3. Architecture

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

The same transfer as a saga, to a closed account:

```mermaid
sequenceDiagram
  participant C as coordinator
  participant S1 as shard 1 (A01)
  participant S2 as shard 0 (A27, closed)
  Note over C: "saga t-9 begins" on its disk
  C->>S1: t-9:debit, A01 -100
  S1-->>C: ok (done, everybody can see it)
  Note over S1,S2: here 100 are nowhere
  C->>S2: t-9:credit, A27 +100
  S2-->>C: no, closed
  C->>S1: t-9:refund, A01 +100
  S1-->>C: ok
  Note over C: "compensated"
```

| | Two-phase commit | Saga |
|---|---|---|
| Others see half of it | never | yes |
| Accounts are locked | from promise to decision | never |
| Coordinator dies | locked until it is back | the money is on its way until it is back |
| A step fails | nothing happened yet, just abort | undo what was done |
| Every step needs | prepare, commit, abort | a counter-step that can't fail |
| Works with services of others | hardly ever, they'd have to lock for you | yes |

| File | |
|---|---|
| `lib/transactions/journal.rb` | Checksummed lines, only appended. Many threads write, and the first to wait syncs for all of them. |
| `lib/transactions/shard.rb` | Accounts, locks, promises and saga steps. Every change is a journal record, applied the same way live and when replayed after a crash. |
| `lib/transactions/coordinator.rb` | Both protocols, the recovery after a crash, and audits. No sockets and no threads of its own, so the simulation can drive it. |
| `lib/transactions/books.rb` | Checks afterwards what every shard really moved against what each client was told. |
| `lib/transactions/service.rb` | Shards and the coordinator as processes over TCP. |
| `spec/simulation_spec.rb` | 600 transfers in one process while the coordinator dies at random failpoints and shards lose what they hadn't synced; then the books must add up. |

## 4. API

The coordinator, over TCP:

| Request | | Answer |
|---|---|---|
| `transfer` | id, mode (`2pc` or `saga`), from, to, amount | see below |
| `audit` | | the sum of all accounts at one moment |
| `status` | a transaction | `commit`, `abort` or `wait`. Asked by shards |
| `overview`, `failpoint` | | for the page |

| Result | Mode | Means |
|---|---|---|
| `committed` | 2PC | done |
| `aborted`, with a reason | 2PC | nothing happened |
| `done` | saga | done |
| `failed` | saga | the first step said no, nothing happened |
| `compensated` | saga | taken, and given back |
| `in_progress` | both | your first request is still at work |
| no answer | both | ask again with the same id |

A shard:

| Request | |
|---|---|
| `prepare` | can you do this, and promise it? `yes`, `no` or, inside, `wait` |
| `commit`, `abort` | what was decided |
| `step` | a saga's step, with a name. Done once |

## 5. Data model

Everything is a journal: checksum and JSON, one line per record, only appended.

| Shard writes | Meaning |
|---|---|
| `open` | the accounts it begins with |
| `prepare` tx, ops | I promised. The accounts are locked |
| `commit` tx | the money moved, the locks are gone |
| `abort` tx | the locks are gone |
| `step` id, account, amount, result | a saga's step, also when the answer was no |

| Coordinator writes | Meaning |
|---|---|
| `commit` tx, shards | **the moment it happened** |
| `abort` tx | so that the client gets the same answer again |
| `done` tx | every shard knows, no need to tell again |
| `saga` id, from, to, amount | begun, must be brought to an end |
| `saga_end` id, status | |

One transfer in the three files, from top to bottom in time:

| Shard 1 | Coordinator | Shard 2 |
|---|---|---|
| `prepare t-1 A01 −100` | | `prepare t-1 A02 +100` |
| | `commit t-1 [1, 2]` | |
| `commit t-1` | | |
| | | `commit t-1` |
| | `done t-1` | |

Cut the table at any line and ask what each one does after a restart. Above the coordinator's line: abort. Below it: commit. There is no third case.

A transaction on a shard:

```mermaid
stateDiagram-v2
    [*] --> promised : prepare, yes
    [*] --> aborted : prepare, no
    promised --> committed : told, or asked and heard commit
    promised --> aborted : told, or asked and nobody knows it
    promised --> promised : the coordinator doesn't answer
    note right of promised : the accounts are locked
```

## 6. Deep dives

### 6.1 The moment it happens is one line on one disk

Before the coordinator writes "commit",
nothing happened, and after it everything has, even if every process dies right then. Hence
the order: the shards' promises on their disks, then the decision on the coordinator's,
then telling them. A spec records every write, sync and send of every thread to check that
nothing is said before it is on the disk.

### 6.2 Presumed abort

Only "commit" is written before telling anybody. A coordinator that
comes back knows its commits and resends them; everything else was aborted, by not being
written down. A shard that waits longer than 1.5 s asks, and "I don't know it" means abort.
If it asks while the votes are still coming in, the answer is abort as well, and the
coordinator remembers that it may no longer commit this one. Between appending "commit"
and having it on the disk, the answer is "wait".

### 6.3 The price of 2PC is the waiting

Let the coordinator die after the votes, and both
accounts stay locked until it is back: other transfers touching them fail. In the demo,
an audit (which locks all 30 accounts) was running once when the coordinator died, and the
whole bank was frozen for 2 s. A client that asks again too early runs into the locks of its
own first attempt, which nobody has resolved yet. Three-phase commit or Paxos Commit avoid
the blocking, at the price of more messages.

### 6.4 No waiting in a circle: wait-die

A transaction that finds an account held either waits
(if it is older than the holder) or gives up at once (if younger). Waits only go from old to
young, so there is no deadlock. The first version had only "give up at once", and the demo
showed what that costs: an audit needs all 30 accounts at once and never got them; not one
of them went through. Now an audit tries again, always as old as its first try, until it is
the oldest and may wait.

### 6.5 Sagas see the money in flight

47 of 48 audits during the saga phase of the demo saw
less than 30,000, up to 844 missing: debited and not credited yet. That is normal for a
saga, and why real ones show "pending" states or put the money on a transit account.

### 6.6 A saga step happens once, and a refund can't fail

Every step has a name (`t-17:debit`),
and a shard that is asked again answers as before, so the coordinator can repeat anything it
isn't sure of. A closed account refuses money, but not a refund: a compensation must always
work, or the saga is stuck half way.

### 6.7 Adding up at one moment

An audit locks all 30 accounts, reads them, and lets go. It writes nothing. That made a mistake possible: a shard that had waited too long asked the coordinator, heard "abort" and let its accounts go, while the audit was still waiting for
another shard. For a transfer that is checked before the commit. For a read it wasn't, because "there is nothing to commit". The audit then added balances from two moments: in the spec, 30,100 instead of 30,000. **A read
needs the same rule as a write: if one promise is gone, the whole thing is void.**

### 6.8 Numbers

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

Tests: 44 specs, among them 9 simulations of 600 transfers each with crashes (run with 20
random seeds), and 33 of 33 deliberate bugs caught.

## 7. What happens when something breaks

| Broken | 2PC | Saga |
|---|---|---|
| The coordinator, before the decision | shards wait, then hear "abort" | nothing was begun |
| The coordinator, after the decision | shards wait, then hear "commit" | goes on with the next step |
| A shard, before its promise | aborted | the step is tried until it is back |
| A shard, after its promise | it finds the promise in its journal, and asks | the same step gets the same answer |
| A message is lost | sent again | sent again |
| The client gets no answer | asks again with the same id | the same |
| The coordinator's disk is gone | **shards are locked until a person decides** | half-done sagas stay half done |

## 8. Scaling further

- **More than one coordinator**: if its disk is gone, so is every decision. Real systems
  put the decision into a replicated log (Raft, see `../raft`), as Spanner does.
- **Snapshot reads (MVCC)**, which would let an audit read without locking anything.
- **One-phase commit** for transfers that stay on one shard.
- **Shards that keep their journals short**: they grow forever here.
- **Authentication** between the processes.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| 2PC | exact, and simple for whoever uses it | locks for the whole time, and a coordinator that must come back |
| Saga | nothing is ever locked | everybody can see half of it. Every step needs a way back |
| Presumed abort | aborts needn't reach the disk first | a shard must ask, and must believe "I don't know it" |
| Wait-die | no deadlocks without looking for them | young transactions are refused though nothing was wrong |
| Steps with names | anything can be repeated | names must be kept, for as long as somebody may ask |

## 10. Questions to expect

**Why not simply do both updates and hope?** Between two updates on two machines there is always a moment when one is done. Sooner or later something dies in it.

**2PC or saga for a shop: order, payment, stock?** Saga. The payment provider won't take part in your two-phase commit. Reserve the stock, charge, and release the stock when the charge fails.

**And within one bank?** 2PC, if both sides are databases of yours. Or keep it on one shard.

**What if the refund fails?** It has to be made so that it can't: no limits, no checks, tried until it works. If that isn't possible, put the step that can't be undone last.

**What does 2PC block, exactly?** A shard that said yes can't decide alone. The coordinator may have written "commit" or not, and the shard can't know which.

**How does Spanner solve that?** The coordinator is a Paxos group instead of one machine. It's still 2PC, but the coordinator doesn't die.

**What is an outbox?** The smallest useful saga: write your change and "tell the others" in one local transaction, and send the message afterwards, as often as needed.

## 11. Run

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

To read the code: [shard.rb](lib/transactions/shard.rb), [coordinator.rb](lib/transactions/coordinator.rb), then [the simulation](spec/simulation_spec.rb).
