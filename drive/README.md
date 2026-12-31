# Drive ("Design Google Drive / Dropbox")

Storing files is the easy part. The questions that make this a system-design
interview: how does a 5 GB upload survive a dropped connection? How does your
phone find out what your laptop changed? What happens when both edited the same
file? And how do you store a popular file once without telling strangers who
has it?

**In one minute:** a file is a list of chunks, and a chunk is named after its own hash. The client asks which chunks are missing, sends only those
straight to the object store, and then says "make it a version". Postgres holds the tree, the versions, and a numbered journal of changes for each
user. A device that was away asks "what happened after number 40?". Whoever saves over a version they haven't seen gets a copy next to it, and nothing is overwritten.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [design](#3-high-level-design) · [API](#4-api) · [data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) · [scaling](#8-scaling-further) · [trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

- Files and folders: create, rename, move, trash, restore.
- Upload files up to 10 GB, resume after a dropped connection, send only the parts that changed.
- Every device of a user ends up with the same files.
- Two devices edit the same file: **nobody's work is silently lost**.
- Old versions can be read and restored.
- Share a file, or a folder with everything in it, as viewer or editor.
- A storage quota per user.

Out of scope: login (`bin/rails 'demo:token[ana]'` mints a token), a web UI, previews, searching inside files, and
editing together live (that's Google Docs, a different problem).

## 2. Estimates

50M users, 10M active per day, 200 files each at 500 KB on average:

| | |
|---|---|
| Files | 50M × 200 = 10 billion |
| Content | 10 billion × 500 KB = **5 PB**, before dedup |
| Uploads | 10M × 2 a day = 20M a day ≈ 230/s, about 1,000/s at peak |
| Upload traffic | 230/s × 500 KB ≈ 115 MB/s on average, ~500 MB/s at peak |
| Sync checks | 10M devices asking every 60 s ≈ 170,000/s |

What that means:

- **Content and metadata are two different systems.** Petabytes go to an object store (S3). Names, folders and
  versions go to Postgres. File bytes should never pass through Rails.
- **Checking for changes is the busiest request by far**, and almost always answers "nothing". It has to be one cheap index lookup.

## 3. High-level design

```mermaid
flowchart LR
    client["Client<br/>(laptop / phone)"]
    api["Rails API<br/>metadata only"]
    pg[("PostgreSQL<br/>nodes, versions, chunks,<br/>shares, uploads, changes")]
    store[("Object store<br/>staging/ and chunks/")]
    jobs["Sidekiq (cron)<br/>expire uploads, purge trash,<br/>collect garbage"]

    client -- "(1) which chunks do you need?<br/>(3) done, make it a file" --> api
    api -- "presigned URLs" --> client
    client == "(2) file bytes,<br/>straight to the store" ==> store
    api --> pg
    api -- "staging to chunks" --> store
    client -- "what changed since N?" --> api
    jobs --> pg & store
```

The object store here is a folder on disk behind [`ObjectsController`](app/controllers/objects_controller.rb), so you
can run everything without S3. The client can't tell: it gets a signed URL and uses it.

### What a file is made of

```mermaid
flowchart LR
    f["report.pdf<br/>version 2 is current"] --> v1["version 1"] & v2["version 2"]
    v1 --> a["chunk a1f…"] & b["chunk 77c…"] & c["chunk e09…"]
    v2 --> a & d["chunk 5b2… (new)"] & c
    g["copy-of-report.pdf<br/>(another user)"] --> w1["version 1"] --> a & b & c
```

Three versions of ten megabytes, but only four chunks on disk. Restoring version 1 writes a few rows and copies no content.

### Uploading a file

```mermaid
sequenceDiagram
    participant C as Client
    participant A as Rails API
    participant S as Object store
    participant P as Postgres
    C->>C: cut into 4 MiB chunks, SHA-256 each
    C->>A: POST /v1/uploads (list of hashes)
    A->>P: which of these has this user sent before?
    A-->>C: missing: 2 of 10, with a URL for each
    par in parallel, any order
        C->>S: PUT chunk 4
        C->>S: PUT chunk 7
    end
    Note over C,S: Connection lost? GET /v1/uploads/{id}<br/>says what's still missing.
    C->>A: POST /v1/uploads/{id}/complete
    A->>S: move from staging/ to chunks/
    A->>P: one transaction: version + journal + quota
    A-->>C: the file, version 2
```

### Keeping devices in sync

```mermaid
sequenceDiagram
    participant L as Laptop
    participant A as Rails API
    participant F as Phone
    F->>A: GET /v1/me
    A-->>F: changes_cursor: 40
    F->>A: list all folders
    L->>A: upload report.pdf v2 (change 41)
    F->>A: GET /v1/changes?cursor=40
    A-->>F: 41: report.pdf is now v2. cursor: 41
    F->>A: GET /v1/nodes/7/content
    A-->>F: 10 chunks with URLs
    F->>F: has 9 of them already, fetches 1
```

The phone reads the cursor **before** it lists the folders. The other way round, a change made during the listing would be missed.

## 4. API

The contract is [`docs/openapi.yaml`](docs/openapi.yaml); with the server running, open <http://localhost:8105/docs>.

| | |
|---|---|
| `POST /v1/uploads` | Start: send the hashes, get back what's missing |
| `GET /v1/uploads/:id` | Resume |
| `POST /v1/uploads/:id/complete` | Finish. Safe to repeat |
| `GET /v1/nodes/:id/content` | Download: chunks and URLs |
| `GET /v1/changes?cursor=` | Sync |
| `GET /v1/nodes/:id`, `/children`, `/versions` | Browse (`root` is your top folder) |
| `POST /v1/folders`, `PATCH`/`DELETE /v1/nodes/:id`, `POST …/restore` | Organize |
| `GET`/`PUT`/`DELETE /v1/nodes/:id/shares` | Share |

```
POST /v1/uploads
{"parent_id": "root", "name": "report.pdf", "chunks": [{"sha256": "a1f…", "size": 4194304}, {"sha256": "5b2…", "size": 91022}]}

201 {"id": "0f3c…", "status": "pending", "expires_at": "…",
     "missing": [{"sha256": "5b2…", "size": 91022, "url": "http://…/objects/eyJ…"}], "node": null}
```

| Status | When | What the client should do |
|---|---|---|
| `403 invalid_url` | the signed URL is over an hour old | `GET` the upload for new ones |
| `404` | not there, trashed, or not yours | |
| `409 version_conflict` | someone saved a newer version | ask the user, or send with `on_conflict: copy` |
| `409 chunks_missing` | "complete" came too early | send the rest, then again |
| `410 upload_expired` | open for more than 24 hours | start a new one |
| `422 bad_object` | the bytes don't match their hash | read the file again, send again |
| `507 quota_exceeded` | the drive is full | |

## 5. Data model

[`create_drive_tables.rb`](db/migrate/20261222000001_create_drive_tables.rb)

```mermaid
erDiagram
    users ||--o{ nodes : owns
    nodes ||--o{ nodes : "parent_id"
    nodes ||--o{ file_versions : "has history"
    file_versions ||--o{ version_chunks : "ordered list"
    chunks ||--o{ version_chunks : "used by"
    chunks ||--o{ user_chunks : "sent by"
    users ||--o{ user_chunks : ""
    nodes ||--o{ shares : ""
    users ||--o{ shares : "can open"
    users ||--o{ changes : "journal"
    users ||--o{ uploads : ""

    users {
        bigint used_bytes "quota"
        bigint change_seq "last journal number"
    }
    nodes {
        bigint owner_id
        bigint parent_id
        text kind "folder or file"
        text name
        int version "content"
        int lock_version "name and place"
        timestamp trashed_at
    }
    file_versions {
        int number
        bigint size
    }
    version_chunks {
        int position
        text chunk_sha
    }
    chunks {
        text sha256 PK
        int size
        timestamp touched_at
        timestamp condemned_at
    }
    uploads {
        uuid id
        jsonb manifest
        int base_version
        text idempotency_key
        text status
    }
    changes {
        bigint user_id PK
        bigint seq PK
        bigint node_id
    }
```

| Constraint | What it prevents |
|---|---|
| unique `(parent_id, lower(name))` where not trashed | two items with one name in a folder |
| foreign key `(parent_id, owner_id)` → `nodes(id, owner_id)` | a file in someone else's drive |
| unique `(node_id, number)` | two "version 3"s |
| `version_chunks.chunk_sha` → `chunks`, no cascade | deleting a chunk that a file still needs |
| unique `(user_id, idempotency_key)` | a retried request starting a second upload |
| primary key `(user_id, seq)` | two changes with one number |

| Index | Which question it answers |
|---|---|
| `nodes (parent_id, lower(name))` | "what's in this folder?", in order of name, and "is this name free?" |
| `nodes (owner_id, trashed_at) WHERE trashed` | the trash page |
| `version_chunks (chunk_sha)` | "does any version still use this chunk?", for the garbage collector |
| `user_chunks (user_id, chunk_sha)` | "which of these has this person sent before?" |
| `chunks (touched_at)` | "which are old enough to look at?" |
| `uploads (expires_at) WHERE pending` | "which uploads were given up?" |

## 6. Deep dives

Read them in this order:

| # | Question | File |
|---|---|---|
| 1 | How do you upload 5 GB? | [`uploads/create.rb`](app/services/uploads/create.rb), [`object_store.rb`](app/services/object_store.rb) |
| 2 | Store the same content once, safely? | [`uploads/known_chunks.rb`](app/services/uploads/known_chunks.rb), [`uploads/promote.rb`](app/services/uploads/promote.rb) |
| 3 | Two devices edit one file? And a retry? | [`uploads/complete.rb`](app/services/uploads/complete.rb) |
| 4 | How does a device learn what changed? | [`journal.rb`](app/services/journal.rb) |
| 5 | Folders, sharing, trash | [`access.rb`](app/services/access.rb), [`nodes/update.rb`](app/services/nodes/update.rb) |
| 6 | Deleting chunks without breaking files | [`collect_garbage_job.rb`](app/jobs/collect_garbage_job.rb) |
| | The client's side of all this | [`lib/drive_client.rb`](lib/drive_client.rb) |

### 6.1 Chunks

One `PUT` of 5 GB that fails at 99% starts again from zero, and changing one letter sends all 5 GB again. In 4 MiB
chunks, a failure costs at most 4 MiB and only changed chunks travel.

A chunk is named after its own SHA-256. That one choice gives a lot for free: a chunk never changes, so it can be
cached forever; re-sending is harmless; corruption is detectable; and equal content gets an equal name.

Why 4 MiB? Smaller chunks save more on edits but mean more rows and requests: 10 GB is 2,560 chunks at 4 MiB,
and 160,000 at 64 KB.

The weak spot: insert one byte at the **start** of a file and every fixed-size chunk after it shifts, so everything is
sent again. The fix is content-defined chunking: cut where the content itself matches a pattern (a rolling hash), so
the cuts move along with the text. It's purely a client change; this API takes chunks of any size up to 4 MiB.

### 6.2 Dedup without a leak

The obvious version: the client sends a hash, and if anyone has uploaded that chunk, the server says "skip it". Then a
hash is as good as the file:

| Step | Eko | Server (naive) |
|---|---|---|
| 1 | gets the *hash* of Ana's contract from somewhere | |
| 2 | "I'm uploading a file with hash `9f2c…`" | "We have it, no need to send it" |
| 3 | "Complete" | creates the file in Eko's drive |
| 4 | downloads it | sends **Ana's contract** |

Even without step 3, "we have it" tells Eko that somebody has that exact document.

So "skip it" only applies to chunks this user has sent before, or can already read in the file they're editing. Everyone
else sends the bytes, to a staging area of their own, and gets the same answer whether or not the chunk exists. When
the upload completes, `Promote` sees the content is already there and doesn't store it again. We save the
storage, and give up saving some bandwidth.

### 6.3 Two version numbers and an idempotency key

Three tools that are easy to mix up:

| | Question it answers | Example |
|---|---|---|
| `version` / `base_version` | Did the **content** change since you opened it? | laptop and phone both edit v1 |
| `lock_version` | Did the **name or folder** change since you loaded it? | two people rename it |
| `Idempotency-Key`, upload id | Is this the **same request again**? | the reply got lost, the client retries |

The first two find *different* people doing *different* things. The last finds *one* client doing *one* thing twice.
Version numbers alone would turn a harmless retry into a false conflict: the first try already made v2.

Content and metadata have separate numbers so that renaming on the laptop while editing on the phone is no conflict.

**Two devices edit v1:**

| Time | Laptop | Phone | File |
|---|---|---|---|
| t1 | opens v1 | opens v1 | v1 |
| t2 | complete, `base_version: 1` → equal → saved | | **v2** |
| t3 | | complete, `base_version: 1` → file is at 2 → conflict | v2 |
| t4 | | `on_conflict: copy` → saved as "report (ana's conflicted copy 2026-12-22).pdf" | v2 + copy |

With `on_conflict: fail` the phone gets a 409 instead. We can't merge a PDF, so we keep both and let a person decide.

### 6.4 The change journal

Every change adds a row to the journal of **each person who can see the item**: `(user_id, seq, node_id)`. Syncing is
`WHERE user_id = ? AND seq > ? ORDER BY seq`, one lookup on the primary key.

`seq` looks like a job for a Postgres sequence. It isn't:

| Time | Transaction A | Transaction B | Phone |
|---|---|---|---|
| t1 | takes 10 | | |
| t2 | | takes 11, commits | |
| t3 | | | asks "after 9", gets 11, remembers **11** |
| t4 | commits | | |
| t5 | | | asks "after 11": nothing. **Change 10 is lost forever** |

A sequence hands out numbers in order, but transactions *commit* in any order. So the number comes from a counter on the
user's row. Its row lock is held until COMMIT, so B can't take 11 before A's 10 is visible.

A row says only *which* node to look at, and the answer shows that node *as it is now*. A phone that was off for a week
doesn't replay 50 edits, and applying a change twice does no harm.

If a folder is shared with 100 people, one change writes 100 rows (fan-out on write, like `../twitter`). That's fine for
teams. For a folder shared with 50,000 people you'd give the *folder* a journal and let each device follow several.

### 6.5 The tree

`parent_id` on each node, nothing else. The alternative is storing the full path (`/Team/2026/plan.pdf`):

| | `parent_id` | Path on every row |
|---|---|---|
| Rename or move a folder with 1M files | **1 row** | 1M rows |
| List a folder | index lookup | index lookup |
| "Who can open this?" | walk up, one step per level | read from the path |

People move folders and trees are shallow, so `parent_id` wins. Sharing and trash use the same idea: mark one row, and
reads look at the ancestors. Sharing or trashing a folder of any size writes one row on the tree.

**One writer per drive.** [`DriveLock`](app/services/drive_lock.rb) locks the drive's root row for every change:

| Time | Move A into B | Move B into A |
|---|---|---|
| t1 | is B inside A? no | |
| t2 | | is A inside B? no |
| t3 | A.parent = B | B.parent = A → **a loop, cut off from the root** |

Each check was right when it ran. Locking A and B separately also works here, but the check depends on every ancestor in
between. One lock per drive is easy to reason about, and one person's drive never sees enough writes for it to matter.

### 6.6 Garbage collection

A chunk can go when no version uses it. The danger is the gap between "nobody uses it" and "delete": an upload may
start using it right then. Four layers:

1. **Grace period.** Chunks touched in the last 48 hours are left alone, twice as long as an upload can stay open.
2. **Condemn, then sweep.** Marked chunks count as not there. An upload that needs one is told to send it again.
3. **Locks.** Saving a version holds `FOR SHARE` on its chunks. Any number of uploads can do that at once, but the collector skips them.
4. **The foreign key.** The row is deleted before the bytes. If all else fails, Postgres refuses.

Why not a counter per chunk? It has to be exactly right through every crash and retry, and one mistake loses data. Asking
"does any version use this?" can't drift.

```mermaid
stateDiagram-v2
    [*] --> staged : bytes sent
    staged --> live : upload completed
    staged --> [*] : upload expired
    live --> live : used by another version
    live --> condemned : unused for 48 hours
    condemned --> live : someone sends it again
    condemned --> [*] : row deleted, then the bytes
```

### Locks used here

| Lock | On | Why |
|---|---|---|
| `FOR NO KEY UPDATE` | the drive's root node | one writer per drive |
| `FOR NO KEY UPDATE`, ordered by id | users in the journal | numbers in commit order, no deadlocks |
| `FOR UPDATE` | the upload | completing twice makes one version |
| `FOR SHARE` | chunks being saved | keeps the collector away, not other uploads |
| `FOR UPDATE SKIP LOCKED` | chunks being collected | never wait for users |
| atomic `UPDATE … WHERE used + n <= quota` | the owner | two uploads can't share the last megabyte |

Always in the order drive → upload → chunks → users.

### Bugs found while building this

- **`params[:version]` was `{}`.** Rails copies JSON params into a key named after the controller, so `VersionsController`
  got a `params[:version]` nobody sent, and every download failed. The specs passed; the demo client found it, because it
  sends `Content-Type: application/json` on GETs too.
- **The collector deleted the bytes before the row.** If a chunk was still in use, the foreign key complained when the
  bytes were already gone. Now the row goes first.
- **`FOR UPDATE` on users deadlocks.** Inserting a node already holds a `KEY SHARE` lock on its owner. Two transactions
  holding that and both asking for `FOR UPDATE` wait for each other forever. `FOR NO KEY UPDATE` doesn't clash with it.

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| The connection drops at 90% | the client asks what is missing, and sends the last 10% |
| The answer to "complete" gets lost | the client sends it again, and gets the same version |
| The app dies between storing chunks and saving the version | the file is unchanged. The chunks have no user, and are collected after 48 hours |
| Bytes get damaged on the way | the hash doesn't match, the store refuses them |
| A device was away for a month | it reads the journal from its last number |
| Someone deletes everything by mistake | 30 days in the trash. Then it's gone |
| Redis or the cron jobs are down | files work as always. Trash and old uploads take space for longer |
| The object store is down | browsing, renaming and sharing work. Content doesn't |

## 8. Scaling further

- **Pushing changes instead of polling.** Keep a WebSocket (or long poll) that says only "something changed", and let the
  device call `/v1/changes`. The journal stays the source of truth, so a lost message costs a delay and not a file.
- **170,000 sync checks a second.** Keep each user's latest number in Redis. "Still 41?" then never reaches Postgres.
- **Sharding.** By `user_id`: a drive and its journal live together. Sharing crosses shards, so journal rows for
  others then go through an outbox (see `../jira`) instead of one transaction.
- **The `chunks` table** grows fastest. Shard it by the first characters of the hash, which spread evenly.
- **Journals grow forever.** Drop rows older than 90 days. A device with an older cursor gets "start over" and lists everything again.
- **Big shared drives.** One writer per drive is too coarse for a company with 5,000 editors. Lock the folders involved, in id
  order, and keep the drive lock only for moving folders.
- **Completing a 10 GB upload** copies up to 2,560 objects while the client waits. With S3 I'd answer 202 and do it in a job.
- **Encryption.** With a key per user, equal content no longer looks equal and dedup across users stops working. That's a real choice, not a detail.
- **Cost.** Move chunks nobody has read for 90 days to cheaper storage.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| Chunks of fixed size | simple, resumable, small edits are cheap | one byte inserted at the start sends everything again |
| Don't say "we have that already" | hashes can't be used to get files | uploads that could have been skipped |
| A journal for each user | syncing is one index lookup | sharing with 100 people means 100 rows per change |
| `parent_id` only | moving a folder is one row | every access check walks up the tree |
| One writer per drive | the tree can't get a loop, and it's easy to understand | too slow for a drive with thousands of editors |
| Conflicts become copies | nothing is lost | the user has to clean up |

## 10. Questions to expect

**Who computes the hashes, and can we trust them?** The client does, and the store checks each one while the bytes come in. A wrong hash is refused, so a chunk's name is always true.

**Two different chunks with the same SHA-256?** Nobody has ever found two. By accident, a disk returning wrong data is many billions of times more likely.

**How does the phone know that something changed, without asking all the time?** A push message or an open connection that only says "look". What changed always comes from the journal, so a lost message
does no harm.

**A file was renamed on the laptop and edited on the phone, both offline.** No conflict: name and content have separate version numbers.

**A folder was deleted on one device and a file in it edited on the other.** The upload gets a `404`, because the folder is in the trash. The client should keep the file and ask. Dropbox saves it to
a new place.

**How would you add search inside files?** A job per new version takes out the text and writes it to a search index, with the ids of everyone who may see it, or a check afterwards. It's a copy that
may be late, never the truth.

**How do you know that no chunk was lost?** A slow job reads chunks again and compares them with their names. The name is the checksum, so nothing else is needed. (Not built here.)

## 11. Run

Needs Postgres and Ruby 4.0.10. Redis only for the housekeeping jobs.

```bash
bin/setup --skip-server && bin/rails db:seed
bin/rails server            # :8105, API docs at /docs
bin/rails demo:sync         # in a second terminal: two devices, one conflict
bin/jobs                    # optional: the housekeeping cron
bundle exec rspec           # 71 examples, including the races
```

`demo:sync` prints how many chunks travel at each step. Change five bytes in a ten-chunk file and it says `sent 1 of 10 chunks`.
