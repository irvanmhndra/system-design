# Object storage — "Design S3"

**In one minute.** An object is a name and some bytes. They go two different ways. **Names** go to Postgres, because "replace this object" must happen in one moment. **Bytes** go to eight storage nodes: cut into stripes of 4 MB, each stripe into 4 pieces, and 2 more pieces are calculated from them (**Reed-Solomon**). Any 4 of the 6 are enough, so two disks may die, at 1.5 times the space instead of 3 times for three copies. A node doesn't make a file for each piece, it appends them to **one large file**. Everything that is lost is made again by a **keeper** that reads all of it, over and over: disks lose bits without saying so. A blob is written into the catalog *before* its first piece goes to a node, so no piece is ever unknown and nobody has to search for garbage.

## 1. Requirements

- `PUT`, `GET` (also a range), `DELETE` and listing by prefix, as if there were folders. Up to 1 KB of name, any size.
- Large files in parts, so a broken connection costs one part and not everything.
- Reading right after writing gives the new object. Nobody ever sees half of one.
- **What was confirmed is never lost**: two broken disks, a dead node, a flipped bit.

Not here: who may do what (see `../drive` for presigned URLs), older versions, encryption, several regions.

## 2. Estimates

| | |
|---|---|
| Data | 100 million objects of 1 MB on average = 100 TB |
| On disk | 1.5 times: 150 TB. Three copies: 300 TB |
| Nodes | 150 TB / (12 disks × 10 TB) at 70% full ≈ 2 machines. But at least 6, for the pieces |
| Catalog | 100 million × ~500 bytes (object, blob, a stripe) = 50 GB, one Postgres |
| Bandwidth | 1,000 reads a second × 1 MB = 1 GB/s, 8 Gbit |

What follows: **the names are 2,000 times smaller than the bytes.** So they can live in a database that is careful and slow, and the bytes in something simple and large.

## 3. Architecture

```mermaid
flowchart LR
  C[client] --> G["gateway<br/>cuts and calculates"]
  G -- "names, where what is" --> P[("Postgres<br/>catalog")]
  G -- "6 pieces for each 4 MB" --> N["8 storage nodes<br/>large files"]
  K["keeper"] -- "is everything there?" --> N
  K --> P
```

```mermaid
sequenceDiagram
  participant C as client
  participant G as gateway
  participant P as Postgres
  participant N as nodes
  C->>G: PUT /photos/cat.jpg
  G->>P: new blob, "writing"
  loop every 4 MB
    G->>P: stripe: these 6 ids on these 6 nodes
    G->>N: 6 pieces at once
    N-->>G: on the disk (5 are enough)
  end
  G->>P: one transaction: cat.jpg is now this blob, the old blob is trash
  G-->>C: 200, etag
```

## 4. API

| | |
|---|---|
| `PUT /:bucket/*key` | the body is the object. Answers its MD5 as `etag` |
| `GET`, `HEAD /:bucket/*key` | `Range: bytes=0-99` gives 206 |
| `DELETE /:bucket/*key` | 204, also when it wasn't there |
| `GET /:bucket?prefix=2026/&delimiter=/&after=&limit=` | objects and "folders", in order. `after` is where the next page begins |
| `POST /:bucket/*key?uploads` | begins an upload in parts |
| `PUT /:bucket/*key?upload=ID&part=3` | a part. Sending it again replaces it |
| `POST /:bucket/*key?upload=ID` | `[{"number": 1, "etag": "…"}, …]` makes it an object |
| `DELETE /:bucket/*key?upload=ID` | gives up |

`503`: not saved, send it again. Nothing was changed.

## 5. Data model

| Postgres | |
|---|---|
| `objects (bucket, key, size, etag, type, blobs[])` | a name and its blobs in order. Primary key `(bucket, key)`, sorted by bytes (`COLLATE "C"`), so it also answers listings |
| `blobs (id, state, size, etag)` | bytes that never change. `writing → kept → trash`, then gone |
| `stripes (blob_id, number, size, ids[6], nodes[6])` | where each piece is |
| `uploads`, `parts` | what isn't an object yet |

On a node, one after the other in files of 64 MB:

```text
magic 2 | kind 1 | id 16 | size 4 | crc of data 4 | crc of header 4 | data
```

Where each piece is stays in memory: 20,000 headers are read in 0.05 s at the start.

## 6. Deep dives

### Any 4 of 6

With one extra piece it is easy: `p = a ^ b ^ c ^ d`. If one is lost, XOR the others. For two lost pieces we need a second equation that isn't the same one again, so each piece is multiplied by another factor: `q = 1a + 2b + 3c + 4d`, roughly. Two equations, two unknowns.

With normal numbers the results wouldn't fit into a byte. In GF(256) there are only the numbers 0 to 255, adding is XOR, and every number except 0 can be divided by. Everything known from school works, also Gauss. `erasure.rb` is all of it.

| | Space | May be lost | To make one piece again, read |
|---|---|---|---|
| 3 copies | 3.0× | 2 | 1 piece |
| **4 + 2** | **1.5×** | 2 | 4 pieces |
| 10 + 4 | 1.4× | 4 | 10 pieces |

The last column is the price: a dead disk of 10 TB means reading 40 TB from others. And 2 KB in 6 pieces are 6 disks for almost nothing: real systems keep small objects as copies.

In Ruby it makes 38 MB/s, with `String#tr` as the multiplication. Libraries that use the processor's vector instructions make several GB/s on one core.

### Five are enough

`PUT` waits for 5 of 6 pieces. With 4 the object could be read, but the next broken disk would lose it. With 6, one slow node would stop every write. The sixth is made by the keeper.

### One large file

A file for each piece means a directory entry, an inode and a sync each. 20,000 pieces of 2 KB (`script/bench.rb`):

| | Time | On disk |
|---|---|---|
| a file and a sync for each | 2.8 s | 82 MB |
| appended to one, a sync for every 100 | 0.1 s | 41 MB |

After a power cut, the last record may be half there. It was never confirmed, so it is cut off at the start.

### Deleting from a file that only grows

A **tombstone** is appended: "id X is gone". When a file is more than half garbage, what is alive is copied to the end, and the file is deleted.

When may the tombstone go? Not while any file still has the data: after the next start, there would be data without a tombstone, and the deleted piece would be back. So the node remembers which files have data of an id, dead or alive. `node_spec.rb` does 150 random steps with restarts, 20 times.

Ids are random and never used twice. So "deleted" is final, and the order of the files doesn't matter. A node even remembers deletes of pieces it never had: the `PUT` may still be on its way.

### Never an unknown piece

A gateway dies in the middle of a `PUT`. Four pieces are on disks, and no object has them. Who finds them? Comparing all pieces on all nodes with the catalog works, takes days, and has to be careful not to delete what is being written right now.

Here the blob and its ids are in the catalog **before** the first piece is sent. A blob that has been `writing` for a day without a new stripe is trash. If that gateway wasn't dead, only slow: `publish` accepts only blobs that are still `writing`, and says 503.

### The trash

Deleted bytes stay for an hour. A download that has begun still needs them: it asked the catalog once and then reads for minutes.

A blob is forgotten when *all* its nodes have deleted their pieces. If one is off, it waits.

### Repair

The keeper asks each node to read its pieces and compare the checksums. What is missing or broken is made again from 4 others, on a node that has no piece of this stripe yet.

- A node that **doesn't answer** isn't dead. A restart is no reason to copy its whole disk. Somebody (or a timer, 15 minutes at Hadoop) has to say so: `repair(dead: ["n1"])`.
- The catalog is changed only if the stripe is as it was, and its blob isn't trash. Otherwise the new piece is deleted again.

### Bugs we made

- **The trash that blocked itself.** It took the 100 oldest blobs in each round. In the demo the disks stayed at 88 MB for 12 MB of files. Worse: 100 blobs that wait for a dead node are the oldest forever, and nothing behind them is ever deleted. Now each round goes through all of it.
- **A node that didn't start after a power cut**, in exactly the case for which the code was there: `x &&= f(record) if last && record.bytes…` looks at `record` before `x`. A spec that cuts the file at five places found it.
- **`café.jpg`.** The path from the web server is bytes and not text, and the JSON of a listing failed.

### Listing folders

There are no folders, only names with `/` in them. For `?delimiter=/`, a query takes the next key; if it has a `/` behind the prefix, the whole folder is one entry, and the next query begins behind it. A folder with a million objects costs one step.

## 7. When something breaks

`script/demo.rb`: eight nodes, four clients that write and delete. One node is killed, then garbage is written into the files of a second:

```text
451 writes and deletes: 71x 204, 380x 200
ok  all 165 files are right with a dead node
ok  all files are right with a dead node and a broken disk
repair: 145 shards restored
ok  all files are right after the repair, with two more nodes killed
disk: 37.1 MB before cleaning up, 17.0 MB after, for 10.1 MB of files (1.68x)
```

(1.68 and not 1.5, because files that are less than half garbage aren't compacted.)

| What | What clients notice |
|---|---|
| A node is off | reads: nothing. Writes: nothing, 5 pieces are enough |
| Two are off | reads: nothing. Writes that need both: 503, and the next try takes other nodes |
| Three are off | some objects can't be read until one is back |
| A disk returns wrong bytes | nothing, another piece is read |
| A gateway dies | 1 broken upload, sent again |
| Postgres is off | everything stands still. It needs a copy that can take over, and backups: **without the catalog, the bytes are noise** |

## 8. Scaling further

- **Racks.** Two pieces in one rack die together when its power does. Choose nodes in different racks, or buildings.
- **More names than one Postgres holds.** Split by bucket and ranges of keys, so that listing stays in order. S3 does this, and moves the borders when a range gets hot.
- **Small objects** as three copies, and put together into stripes later.
- **Load.** `choose` is random. With disks of different sizes it should prefer the empty ones.
- **Cold data** with 10 + 4 on slow disks.

## 9. Trade-offs

| Choice | We get | We pay |
|---|---|---|
| Reed-Solomon, no copies | half the space | processor time, and repair reads 4 times as much |
| Names in Postgres | replaced in one moment, listings | one place that must not die |
| Blob before pieces | no unknown garbage | two more writes to Postgres for each stripe |
| Files that only grow | fast, safe after a crash | space comes back later |
| Objects never change | caches and readers are simple | changing one byte means a new object |

## 10. Questions to expect

- **How is it different from a file system?** No changing in the middle, no renaming of folders (that would be a million renames), no locks. Giving those up is what makes it easy to spread.
- **Why is `etag` of an upload in parts not the MD5 of the file?** It is the MD5 of the MD5s of its parts, and `-3` for three of them. Nobody has to read the file again.
- **How does "11 nines" come about?** From the time until a repair: data is lost only when three disks of one stripe die *before the first is replaced*. Repairing twice as fast helps more than better disks.
- **Two `PUT`s to one name at once?** The last transaction wins, and the other blob is trash. Never a mix.

## 11. Run

```bash
createdb storage_dev
for n in 1 2 3 4 5 6 7 8; do bin/node n$n 835$n tmp/n$n & done
bin/server                                              # :8350
curl -T photo.jpg localhost:8350/photos/2026/cat.jpg
curl 'localhost:8350/photos?delimiter=/'

createdb storage_test && bin/rspec
DATABASE_URL=postgres://127.0.0.1/storage_test ruby script/demo.rb   # ports 8360 to 8368
ruby script/bench.rb
```

Read `erasure.rb`, `volume.rb`, `node.rb`, `shards.rb`, `gateway.rb`, `catalog.rb`, `keeper.rb`.
