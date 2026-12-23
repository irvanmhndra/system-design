# Mini Kafka

"Design Kafka". A log that others can read: somebody writes "order 17 was placed" at the
end, and whoever is interested reads it, now or tomorrow, as often as they like. Nothing is
taken out by reading. That is the whole idea; the hard part is to keep it when machines die.

- **Topic**: a name. **Partition**: a topic is cut into some logs, so many machines can share it.
- **Order** holds within a partition. The same key always goes to the same partition.
- **Three copies** of each partition. One leads, the others fetch from it.
- **Consumer group**: its members share the partitions. Another group reads everything again.

**In one minute:** a topic is cut into partitions, and each partition is a file that only grows. One broker leads a partition, two others copy it. A record counts as written when all copies that keep up have it. Consumers remember only a number: how
far they have read. A controller notices dead brokers and names new leaders.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [architecture](#3-architecture) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) · [scaling](#8-scaling-further) ·
[trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**

- Producers write records to a topic. Records with the same key stay in order.
- Consumers read from any place, as often as they like.
- A group of consumers shares the work, and goes on when one of them dies.
- Old data disappears by age or size.

**How well**

- **What was confirmed isn't lost** when one of three brokers dies.
- Hundreds of thousands of records a second on one laptop.
- Readers don't slow writers down.
- Sent twice by the producer means stored once.

**Left out on purpose:** see [scaling](#8-scaling-further): compaction, transactions, more than one controller.

## 2. Estimates

1 million records a second, 1 KB each, 3 copies, kept for 7 days:

| | |
|---|---|
| In | 1 GB/s from producers |
| Between brokers | 2 more copies: 2 GB/s |
| Out | 3 consumer groups: 3 GB/s |
| Disk | 1 GB/s × 3 copies × 604,800 s ≈ **1.8 PB** |
| Brokers for the disk | 1.8 PB / 40 TB each = 45 |
| Brokers for the network | (1 + 2 + 3 GB/s out and in) / ~1 GB/s each ≈ 10 |
| Partitions | 1 GB/s at ~10 MB/s for a consumer that does some work = 100, better 200 |

**What follows from this**

- The disk decides how many machines, and "how long do we keep it?" is the most expensive question.
- Every byte is moved about six times, so the broker must not look at it, let alone copy it around in memory.
- Consumers are the slow part. The number of partitions is how many of them can work at once.

## 3. Architecture

```mermaid
flowchart TB
  P[producers] -- "batches" --> L
  subgraph brokers
    L["broker 1<br/>leads orders-0"]
    F2["broker 2<br/>copy"] -- "what comes after 812?" --> L
    F3["broker 3<br/>copy"] -- "what comes after 811?" --> L
  end
  L -- "only what all in sync have" --> G["consumer group"]
  G -. "I did everything before 805" .-> O["__offsets,<br/>a topic, too"]
  C["controller"] -. "who lives, who leads" .-> brokers
```

One record with `acks: all`:

```mermaid
sequenceDiagram
  participant P as producer
  participant L as broker 1, leads
  participant F2 as broker 2
  participant F3 as broker 3
  participant C as consumer
  F2->>L: what comes after 812?
  F3->>L: what comes after 812?
  Note over L: nothing yet, both questions wait
  P->>L: batch (813 to 820)
  L->>L: append to the file
  L-->>F2: 813 to 820
  L-->>F3: 813 to 820
  F2->>L: what comes after 820?
  Note over L: so broker 2 has them
  F3->>L: what comes after 820?
  Note over L: all in sync have them: committed up to 820
  L-->>P: ok, 813
  L-->>C: 813 to 820
```

Followers don't send "I have it". Their next question says so. One kind of message does three jobs: copying, confirming, and showing that they live.

| Part | Job |
|---|---|
| [controller.rb](lib/mini_kafka/controller.rb), [state.rb](lib/mini_kafka/state.rb) | who lives, who leads what |
| [broker.rb](lib/mini_kafka/broker.rb), [partition.rb](lib/mini_kafka/partition.rb), [log.rb](lib/mini_kafka/log.rb) | keep and copy |
| [producer.rb](lib/mini_kafka/producer.rb), [consumer.rb](lib/mini_kafka/consumer.rb) | the clients, with more brains than the brokers |
| [groups.rb](lib/mini_kafka/groups.rb) | who reads which partition |

## 4. API

Over TCP: a small JSON part that says what is wanted, then raw bytes.

| Request | From | |
|---|---|---|
| `metadata` | everybody | which brokers, which topics, who leads what |
| `produce` | producer | topic, partition, `acks`, one batch |
| `fetch` | consumer or follower | from which offsets on, how many bytes, how long to wait when there is nothing |
| `group_heartbeat` | consumer | I live, I have these partitions. The answer: you may have those |
| `group_commit`, `group_offsets` | consumer | how far we are |
| `group_leave` | consumer | bye, give my partitions away now |
| `create_topic` | anybody | partitions, copies, `min_isr`, how long to keep |
| `heartbeat`, `alter_isr` | broker → controller | I live; this copy is too slow, may I drop it? |

In code:

```ruby
receipt = producer.send("orders", "17 placed", key: "ann")
receipt.offset    # waits until it's committed
```

| Error | Means | The client |
|---|---|---|
| `not_leader`, `old_epoch` | somebody else leads now | asks for new metadata |
| `not_enough_replicas` | too few copies are in sync | tries again, or tells its user |
| `out_of_order` | a batch before this one is missing | never happens to a client without bugs |
| `out_of_range` | deleted already, or not there yet | starts at the beginning or the end |
| `not_yours` | the partition belongs to another member now | forgets its work on it |

## 5. Data model

On a broker's disk:

```
data/broker-1/
  orders-0/                         topic - partition
    00000000000000000000.log        named after its first offset
    00000000000000081920.log        8 MB later
  orders-1/ …
  __offsets-2/                      how far the groups are, a topic like any other
```

A batch, on the wire and on the disk ([batch.rb](lib/mini_kafka/batch.rb)):

| Bytes | Field | Who writes it |
|---|---|---|
| 8 | first offset | **leader** |
| 4 | length | producer |
| 4 | epoch | **leader** |
| 4 | checksum over everything below | producer |
| 1 | compressed? | producer |
| 8 + 4 | producer's id, number of the first record | producer |
| 4 | how many records | producer |
| 8 | time | producer |
| … | for each record: size of key, size of value, key, value | producer |

The leader's two fields stand before the checksum, so it can fill them in without calculating it again.

What the controller knows about a partition:

| Field | Example | |
|---|---|---|
| `replicas` | 1, 2, 3 | who should have it |
| `leader` | 2 | |
| `isr` | 2, 3 | who has everything. The next leader comes from here |
| `epoch` | 5 | goes up with every new leader |
| `version` | 11 | goes up with every change, so old news can be ignored |

A copy, seen from its leader:

```mermaid
stateDiagram-v2
    [*] --> in_sync : topic created
    in_sync --> behind : 2 s without catching up
    in_sync --> behind : its process is a new one
    behind --> in_sync : has everything committed, and the controller agreed
    in_sync --> leader : the leader died
    leader --> behind : it died and came back
```

## 6. Deep dives

### 6.1 The log

[log.rb](lib/mini_kafka/log.rb) only ever adds at the end, in files of 8 MB. Finding an offset is a look into
a small index and a short walk. Old data is deleted as whole files.

What the producer sends is what lies on the disk and what the consumer gets: **the same
bytes**. A broker writes only the offset and the epoch into the header and never looks at the
records, compressed or not. So the work is done by the clients, and there are many of them.

| 100 bytes for each record, 3 partitions, 3 copies, all on one laptop | records/s | MB/s |
|---|---|---|
| one after the other, each waits for its answer | 4,229 | 0.4 |
| batches, the leader's word is enough (acks: 1) | 381,912 | 38.2 |
| batches, committed (acks: all) | 379,959 | 38.0 |
| batches, committed, compressed | 379,464 | 37.9 |
| one consumer | 1,273,026 | 127.3 |

Compressed, the 32 MB on each disk are 7.6 MB.

- **Batches are everything.** While one is on its way, the next records gather and become the
  next batch: the busier, the bigger.
- Waiting for the copies costs little throughput, because the next batch gathers anyway.
  What it costs is time for each record.

There is **no fsync for each batch**, as in Kafka: safety comes from three machines, not from one disk.
A killed process loses nothing (the operating system has the data). If all
machines lose their power in the same second, the last seconds can be gone.
[order-book](../order-book/README.md) decides the other way.

### 6.2 What "committed" means

**In sync** (ISR) are the copies that keep up with the leader. A record is committed when *all* in sync
have it, and at least two (`min_isr`). Consumers see only that, and a producer with `acks: all` hears
"yes" only then. A slow copy is put out of the list after 2 s, so it can't hold up everybody.

The next leader must come from that list. That is why nothing committed is lost, with only
f + 1 copies for f failures; a majority vote would need 2f + 1.

| what happens | what keeps it right |
|---|---|
| the leader dies | after 3 s without a sign of life the controller names another one from the list |
| it was only frozen, and still thinks it leads | nobody fetches from it any more, and only the controller can shorten its list. So it can't commit anything |
| it has records nobody else has | each leader has a number (**epoch**), and each batch carries it. The old one compares, finds where the two logs parted, and cuts off the rest |
| it crashes and is back at once | a new process has a new id: out of the list until it has caught up. It could have lost something |
| a copy joins, and the answer of the controller is lost | the leader waits for it as if it had joined |
| all in sync are dead | the partition waits for the last one. Any other leader would have forgotten something |
| the controller dies | everything goes on; only a new leader has to wait |

The rules are in [partition.rb](lib/mini_kafka/partition.rb) and [state.rb](lib/mini_kafka/state.rb), without network and
without a clock. So [a test](spec/replication_spec.rb) can play thousands of steps of crashes, late answers and old news in
a second, and look after each step whether something committed has changed.

**Two logs that parted.** Broker 1 leads in epoch 4, writes 100 to 102 and dies before anybody has 102. Broker 2 leads in epoch 5 and writes its own 102:

```
broker 1:  … 100(e4) 101(e4) 102(e4)          back again: "I end at 103, my last epoch is 4"
broker 2:  … 100(e4) 101(e4) 102(e5) 103(e5)  "epoch 4 ended at 102 here"
broker 1:  … 100(e4) 101(e4)                  cuts off its 102, and fetches from 102 on
```

Nobody was ever told that broker 1's 102 is safe, so nothing is broken. Comparing only the *lengths* would have been wrong: both had a 102.

### 6.3 Sending twice

An answer gets lost, the producer sends again. Every batch has the producer's id and a number, and
the broker knows the last number of each producer. It finds that out from the log itself, so
the next leader knows it, too. A batch sent again gets the old answer and is kept once.

### 6.4 Consumer groups

One broker is the coordinator of a group ([groups.rb](lib/mini_kafka/groups.rb)). Members say every half second that they live and
what they have. **A partition never belongs to two**: when somebody comes, an old member first
hears that it must let go, finishes, says so, and only then the new one gets it. All
others go on reading.

How far a group is, is a record in the topic `__offsets`, copied like any other. When the
coordinator dies, the next leader of that partition reads it and goes on.

- **At least once.** The offset is written down after the work, so after a crash the last records
  come again. What a consumer does must bear that ([payments](../payments/README.md), [ad-clicks](../ad-clicks/README.md)).
- A member that was silent for 3 s is out. It knows that by itself, forgets its place, and joins as a new one.
  If it tries to write down an offset, it is refused.
- More members than partitions: some wait. The number of partitions is the limit.

Consumer `c` joins a group of two, with four partitions:

```mermaid
sequenceDiagram
  participant A as a (has 0 and 1)
  participant G as coordinator
  participant C as c (new)
  C->>G: I'm here, I have nothing
  Note over G: plan: 1 moves from a to c
  G-->>C: nothing yet
  A->>G: I have 0 and 1
  G-->>A: you may have 0
  Note over A: finishes its work on 1, writes down the offset
  A->>G: I have 0
  C->>G: I have nothing
  G-->>C: you may have 1
```

### 6.5 The demo

```
4 producers, 3 consumers, 3 brokers, 20 seconds
   3.0 s: broker 3 killed
   5.5 s: broker 3 is back
   8.0 s: broker 1 frozen, longer than its session. It will wake up and think it still leads
   9.0 s: consumer a is gone, without a word
  10.0 s: consumer d comes
  13.0 s: broker 1 goes on
  15.0 s: the controller killed
  16.5 s: the controller is back
114520 records confirmed; the longest wait was 5.1 s
ok   every confirmed record is where its producer was told
ok   none is there twice, although producers sent again
ok   each key's records are in order
ok   the group did all 114520; 0 of them twice
ok   the three copies are the same, byte for byte (2629 KB)
ok   enough happened to mean something
```

The longest wait is the frozen broker's: 3 s until the controller gives up on it, and then the producer's
own timeout before it asks elsewhere. A shorter session finds the next leader sooner, but takes
a busy broker for a dead one.

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| A follower dies | out of the list after 2 to 3 s. Until then, writes with `acks: all` wait |
| A leader dies | its partitions stand still for about 3 s |
| Two of three copies are gone | nothing is committed (`min_isr` 2). Reading goes on |
| The controller dies | everything goes on. Only new leaders and new topics have to wait |
| A consumer dies | its partitions go to others after 3 s. The last few records come again |
| A producer's answer is lost | it sends again, the broker knows the batch |
| A disk is full | that broker stops, others take over |
| A file is damaged in the middle | the broker doesn't start with it. Delete the folder, it copies everything again |
| All machines lose their power at once | the last seconds can be gone, also confirmed ones |

## 8. Scaling further

- **One controller.** The real one is a group of three or five that vote (KRaft), as in Raft.
- **Compaction**: keeping only the last record of each key. `__offsets` needs it: here it only grows, and a new
  coordinator reads all of it.
- **Transactions**: "read, compute, write" exactly once.
- **Opening quickly**: a broker reads the headers of all its files when it starts. Kafka
  saves its index.
- **Moving partitions** to a new broker; here copies stay where they were made.
- **Security**: everybody may do everything, so it listens on 127.0.0.1 only. A producer is
  also believed about how many records are in its batch.
- **sendfile**: Kafka lets the kernel move the bytes from the disk to the network, without touching them.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| A log, not a queue | many readers, reading again | no "this one record is done", no priorities |
| Order only within a partition | partitions work at the same time | the key has to be chosen well. One hot key is one hot partition |
| All in sync, not a majority | 2 failures with 3 copies | the slowest of them decides how long a write takes |
| No fsync per batch | speed | trust in several machines not failing at once |
| Consumers ask | everybody reads at their own speed | a question that waits, instead of a push |
| The offset after the work | nothing is skipped | some records come twice |

## 10. Questions to expect

**When Kafka, and when RabbitMQ or SQS?** Kafka when several systems need the same events, or need them again later. A queue when one worker should do each task, with retries and delays for single messages.

**How many partitions?** As many as consumers you will need at peak, plus some room. More later is possible, but then the same key can land in another partition, and its order is lost at that moment.

**A consumer is slow. What do you do?** Look at the lag. More members, up to the number of partitions. Then work in the consumer in parallel by key. Then more partitions.

**One record can't be processed and crashes the consumer every time.** Write it to another topic (a "dead letter" topic) and go on. Kafka won't skip it for you.

**Why isn't a majority needed here?** Because the list of who is in sync is kept elsewhere, in the controller, and *that* needs a majority (in real Kafka). It's a small vote about who counts, instead of a big vote about every record.

**Exactly once: possible?** Between topics, yes, with transactions. To the outside world, only together with the outside world: store the offset with the result, or make the work safe to repeat. See [ad-clicks](../ad-clicks/README.md).

## 11. Run

Needs nothing but Ruby.

```bash
cd mini-kafka
bundle install
bin/cluster                # controller, three brokers and the page on :8150
bin/shop                   # in another terminal: orders, a kitchen and an accountant
bundle exec rspec
ruby script/demo.rb        # brokers, controller and a consumer die under load
ruby script/bench.rb       # the numbers below
```

Open http://localhost:8150 and kill a broker (`bin/cluster` prints the processes): `kill -9`
is a crash, `kill -STOP` a machine that hangs, which is worse. By hand:

```bash
bin/kafka create chat 3
bin/kafka produce chat ann      # one message per line, all with the key "ann"
bin/kafka consume chat readers  # start two of them
```

To read the code: [batch.rb](lib/mini_kafka/batch.rb), [log.rb](lib/mini_kafka/log.rb), [partition.rb](lib/mini_kafka/partition.rb), [state.rb](lib/mini_kafka/state.rb), then [groups.rb](lib/mini_kafka/groups.rb).
