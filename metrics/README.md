# Metrics and alerts — "Design Prometheus / Datadog"

**In one minute.** Programs count what they do. Every 15 seconds a **scraper** asks each of them for its numbers, and not answering is a number as well: `up = 0`. A **sample** is a time and a value, 16 bytes; written as the difference from the one before, it often needs **1 to 3 bytes**. The newest two hours are in memory with a log for crashes, older ones in files that never change, so deleting old data means deleting a file. Counters only grow; a **rate** is made out of them when somebody asks, and it has to notice restarts. An **alert** has to be true for a while before it wakes anybody. What kills such a system is not many samples but **many series**: a label with the user's id makes a new series for each user.

## 1. Requirements

- Collect numbers from many programs, with labels: which service, which path, which status.
- "How many errors per second, by service, in the last 6 hours?" in less than a second.
- Say when something is wrong, once, and when it is over.
- **It must work when everything else is broken.** So it depends on nothing: one program and its disk.

Not here: logs (`../logging-service`) and traces. A number says *that* something is wrong, a log says *what*.

## 2. Estimates

| | |
|---|---|
| Series | 1,000 servers × 500 = 500,000 |
| Samples | 500,000 / 15 s = 33,000 a second |
| For two weeks | 33,000 × 1.2 million s = 40 billion samples |
| At 16 bytes | 640 GB |
| At 2 bytes | **80 GB**: one disk |
| Memory | 500,000 × 480 samples × 2 bytes = 0.5 GB of samples, and the labels and lists of each series on top |

What follows: with compression, one machine is enough for a company of a good size. That is why Prometheus is one program and not a cluster.

## 3. Architecture

```mermaid
flowchart LR
  S["scraper<br/>every 15 s"] -- "GET /metrics" --> T["services"]
  S --> H["memory<br/>newest hours"]
  H -- "first" --> L[("log")]
  H -- "every 2 h" --> B[("blocks<br/>never change")]
  Q["questions<br/>dashboards"] --> H
  Q --> B
  R["alert rules<br/>every 15 s"] --> Q
  R -- "firing, resolved" --> N["phone, chat"]
```

One round: ask everybody at the same time, save, evaluate the rules, tidy up. The next round begins at the next multiple of 15 s, also when this one took long.

## 4. API

Programs show their numbers as text at `GET /metrics`:

```text
requests_total{path="/pay",status="200"} 1027
request_seconds_bucket{le="0.1"} 980
```

| | |
|---|---|
| `POST /v1/query` | one moment: `{"metric": "requests_total", "where": {"status": "500"}, "fn": "rate", "window": 60, "agg": "sum", "by": ["job"]}` |
| `POST /v1/range` | the same with `from`, `to`, `step`: a line for a chart, at most 2,000 points |
| `GET /v1/alerts` | pending and firing |
| `GET /metrics` | our own numbers |

`fn`: `last`, `avg`, `min`, `max`, `rate`. `agg`: `sum`, `avg`, `min`, `max`, `count`. `quantile: 0.99` works on histograms.

## 5. Data model

| | |
|---|---|
| Series | a set of labels, the name is one of them: `{__name__="requests_total", path="/pay", instance="10.0.0.7:80"}` |
| Index | for each label and value the series that have it. A question intersects these lists, the shortest first |
| Chunk | 120 samples of one series, compressed |
| `head.log` | one record for each target and scrape: size, checksum, JSON |
| `<from>-<to>.block` | chunks, then an index that says where each one begins and which times it has |

## 6. Deep dives

### 16 bytes into 2

`chunk.rb`, after Facebook's Gorilla paper.

**Times** come every 15,000 ms. So write not the time, and not even the distance, but how much the distance changed: nearly always 0, one bit.

**Values** are floats. XOR with the one before: the same value gives 0, one bit. Similar ones give zeros at the front, because sign and exponent are the same, and at the end, because short numbers have short fractions. Only the middle is written.

| Bytes for a sample | exactly every 15 s | give or take 5 ms |
|---|---|---|
| never changes | 0.46 | 1.39 |
| whole numbers, up and down | 1.09 | 2.03 |
| a busy counter | 2.33 | 3.28 |
| two decimals, like 48.37 | 7.33 | 7.89 |
| random | 7.48 | 8.42 |

Two things to learn from it: **a scraper that sticks to its times saves about a byte for each sample**, so all samples of a round get the round's time. And 48.37 has no short binary fraction: whole numbers in a smaller unit (4837) take much less.

### Memory, log, blocks

A sample is in the log before we say that we have it. After a crash the log is read again. Every two hours, memory becomes a block, and a new log begins.

Dying between the two leaves the same samples in both. So whatever the log has from before the end of the last block is skipped.

A series only takes samples newer than its last. So a sample that comes twice counts once, and a chunk stays in order.

### Restarts

A counter is a number since the program started. 100, 110, 120, **5**, 15: it was restarted. A difference would say −115; `increase` sees that it fell and takes 5, what has been counted since zero. What came between the last scrape and the restart is lost.

**First `rate`, then `sum`.** Sum of counters: 600, 110, 130. It looks as if everything had restarted, and gives nonsense. Sum of rates: right.

### p99

Ten servers each tell their p99. The average of these is not the p99 of all requests, and nothing else either. One server with ten slow requests counts as much as one with a million fast ones.

A histogram counts "at most 0.1 s: 990, at most 1 s: 1000". These can be added over servers, and the quantile comes last. The price: inside a bucket we only guess (evenly spread), and above the last bound we know nothing.

### Too many series

One metric, 100,000 users, five samples each: without a label for the user it is one series; with it 100,000, and about 160 MB more in `script/bench.rb`. Everything grows with series: memory, index, each question.

The scraper refuses a target with more than 5,000 series completely, and shows it as down. That is harsh, and the right thing: half of the numbers would look like a quiet day, and all of them would take the other services down with it.

### Alerts

- **`for: 60`**: one bad scrape isn't a problem. The state survives a restart, otherwise the minute begins again.
- **Once**: a firing alert is sent when it begins, again after 4 hours, and when it is over. If sending fails, the next round tries again.
- **After sending, not before**, it is noted as sent. Dying in between sends it twice: better than never. `key` lets the receiver notice.
- **No data isn't good news.** `errors > 5` on a service that is gone finds nothing, so nothing fires. That is what `up` is for, and rules with `absent`.
- **Who watches this one?** Nobody, from the inside. The usual trick: an alert that fires *always*, sent to a service outside that calls when it stops coming.

### A bug we made

`/v1/range` refuses more than 2,000 points. It made the list of all points first and then counted it. A question over 30 years with a step of one second made a billion of them, for 100 seconds, before it was refused. A few requests like that and the alerts come late. Found because the specs suddenly took two minutes.

## 7. When something breaks

`script/demo.rb`: three shops, asked every second. The server that watches is killed, a shop restarts, all shops get slow, one dies:

```text
4 blocks; asked every second, the longest gap is 4 s
sold 16769, counted 15852 (94.5%)
  firing   Slow job=shop
  firing   ShopDown instance=127.0.0.1:8383 job=shop
  resolved Slow job=shop
ok  every alert was sent once
```

The missing 5.5% are sales before the first and after the last scrape of a program, and just before its restart. Numbers for watching, not for billing.

| What | What happens |
|---|---|
| A service doesn't answer | `up` is 0; the others are asked at the same time, but the round waits up to 2 s to connect and 2 s to read |
| We are killed | a gap of some seconds. Counters went on in the services, so rates over the gap are right |
| The disk is full | rounds fail, nothing is saved. An alert on free space has to come long before |
| The receiver of alerts is down | again every round |
| Our machine dies | nobody hears anything: run two, both asking everybody. The receiver has to drop the double: `key` has the start time in it, which can differ by a round between the two, so compare name and labels |

## 8. Scaling further

- **Two of everything**, as above. They don't talk to each other.
- **Split by team or region.** Each has its own, and one more collects only sums from all of them.
- **Long time ranges.** A year of samples for a chart of 1,000 pixels is a waste. Keep the min, max, sum and count of each 5 minutes and each hour (Thanos does).
- **Old blocks into object storage** (`../object-storage`): they never change, that is what it likes best.
- **Things that live for seconds** can't be asked. They send their numbers to somebody who can.
- **Series that ended** stay in memory here, and in the log as well. With containers that change names on every deploy, they should leave with their last block.

## 9. Trade-offs

| Choice | We get | We pay |
|---|---|---|
| Asking, no sending | knows who is gone, services don't get slower | must reach everybody and know the list |
| One program | works when the rest is down | one machine is the limit |
| Samples only forwards | small, simple | late data is refused |
| Counters | nothing is lost between two scrapes | every reader has to think of restarts |
| All or nothing for a target | the others are safe | one team without numbers |

## 10. Questions to expect

- **Why not Postgres?** 33,000 inserts a second, each with an index entry and a row header of 23 bytes, for 2 bytes of news. It works for small things.
- **Push or pull?** Pull knows who doesn't answer. Push works from behind firewalls, from phones and for short jobs. Many systems do both.
- **How do you choose thresholds?** On what users feel (errors, waiting), not on causes (processor at 90%).
- **Is losing a sample bad?** For a gauge: hardly. For a counter: no, the next one has it too. That is why counters are used wherever possible.

## 11. Run

```bash
bin/server script/config.json          # :8370, watches itself
curl -X POST localhost:8370/v1/query -d '{"metric":"metrics_series","where":{"job":"metrics"}}'

bin/rspec
ruby script/demo.rb                    # ports 8379 to 8383
ruby script/bench.rb
```

Read `chunk.rb`, `store.rb`, `block.rb`, `query.rb`, `alerts.rb`, `scraper.rb`.
