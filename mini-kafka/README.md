# Mini Kafka

"Design Kafka". A log that others can read: somebody writes "order 17 was placed" at the
end, and whoever is interested reads it, now or tomorrow, as often as they like. Nothing is
taken out by reading. That is the whole idea; the hard part is to keep it when machines die.

- **Topic**: a name. **Partition**: a topic is cut into some logs, so many machines can share it.
- **Order** holds within a partition. The same key always goes to the same partition.
- **Three copies** of each partition. One leads, the others fetch from it.
- **Consumer group**: its members share the partitions. Another group reads everything again.

```mermaid
flowchart LR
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

## Run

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

## The log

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

## What "committed" means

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

## Sending twice

An answer gets lost, the producer sends again. Every batch has the producer's id and a number, and
the broker knows the last number of each producer. It finds that out from the log itself, so
the next leader knows it, too. A batch sent again gets the old answer and is kept once.

## Consumer groups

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

## The demo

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

## What is missing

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
