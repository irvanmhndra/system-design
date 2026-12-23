# Video platform

"Design YouTube": people upload videos of any size over bad connections; the
platform turns each into several qualities and serves them to players that
switch quality as the bandwidth changes. Uploads are huge, encoding is slow,
watching is by far the most frequent thing, and the view counter of a popular
video is hit thousands of times a second.

The interesting parts:

- **Resumable uploads.** A 2 GB file over a phone connection breaks halfway; the
  client asks how far the server got and goes on from there.
- **Encoding as a graph of small tasks** in a Postgres queue: one video is cut into
  2–4 second pieces that many workers encode at once, the lowest quality first,
  so a video can be watched before the rest is ready.
- **Leases and fencing** for workers that die or freeze, also for the files they
  write: a worker that wakes up after its task was taken over can't overwrite
  anything.
- **Adaptive streaming (HLS)** with signed links that an edge server checks
  without a database, and segments that never change, so a CDN caches them forever.
- **View counts** buffered in Redis and moved to Postgres exactly once, even when
  the mover crashes halfway.

**In one minute:** the browser sends a file in chunks and can go on after any break. A finished upload becomes a graph of small tasks in a Postgres table: look at it, cut it into 4-second pieces, encode each piece in each
quality, join them up. Workers take tasks on a lease, the lowest quality first. Players get a playlist of small files that never change, so a CDN can keep them.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [architecture](#3-architecture) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) · [scaling](#8-scaling-further) ·
[trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**

- Upload videos up to 2 GB, over bad connections.
- Turn each into several qualities, and play it as soon as the first is ready.
- Public, unlisted and private videos.
- A feed, channels, view counts.
- Delete.

**How well**

- An upload never starts from zero again.
- A worker may die at any moment. No video gets stuck, none gets half a file.
- Watching must work even when uploading doesn't.
- View counts may be some seconds late, but not wrong.

**Left out on purpose:** search, recommendations, comments, live video, copyright checks.

## 2. Estimates

500,000 uploads a day, 5 minutes each, and 1 billion views a day:

| | |
|---|---|
| Uploads | 500,000 × ~100 MB = 50 TB a day, about 4.6 Gbit/s on average |
| Encoding | 500,000 × 5 min = 2.5M minutes of video a day. All five qualities take one core about as long as the video runs with a fast preset: 2.5M min / 1,440 = **1,700 cores** all day |
| Storage of the results | 300 + 600 + 1000 + 2500 + 5000 kbit/s ≈ 9.4 Mbit/s → 350 MB per video, **175 TB a day** |
| Watching | 1 billion × 4 min × 2 Mbit/s = 60 PB a day, about **5.5 Tbit/s** |
| Views | 1 billion / 86,400 s ≈ 12,000/s |
| Pieces | 75 per video and quality: 190M small files a day |

(The time to encode is a guess. Measure it with your own preset.)

**What follows from this**

- Watching is a thousand times more traffic than uploading. The API must never carry it: signed links and a CDN.
- Encoding is the biggest bill for computers, and it can be cut into pieces. So it is a queue with many workers.
- Storage grows every day and never shrinks. Rarely watched videos don't need all qualities.

## 3. Architecture

```mermaid
flowchart TB
  C[browser: studio] -- "POST /v1/uploads<br/>PATCH chunks + Upload-Offset<br/>HEAD: how far?" --> API
  API -- "part file → source<br/>(SHA-256 checked)" --> FS[("storage<br/>sources/ videos/")]
  API -- "probe task" --> Q[("Postgres<br/>tasks + task_edges")]
  Q -- "FOR UPDATE SKIP LOCKED<br/>lease + fencing token" --> W["workers × N<br/>(ffmpeg)"]
  W -- "segments, thumbnail" --> FS
  P[browser: player, hls.js] -- "GET /v1/videos/:id/play" --> API
  P -- "signed links:<br/>master.m3u8, 240p/index.m3u8, seg_00003.ts" --> M["/media (the CDN's job)"]
  M --> FS
  P -- "POST views after 5 s" --> API
  API -- "SET NX + INCR" --> R[("Redis")]
  W -- "every 2 s: move counts<br/>(batch id, exactly once)" --> Q
```

From file to picture:

```mermaid
sequenceDiagram
  participant B as browser
  participant A as API
  participant P as Postgres
  participant W as workers
  participant F as storage
  B->>A: a.mp4, 80 MB, its SHA-256
  loop 8 MB at a time
    B->>A: bytes from offset n
    A->>F: write at n, fsync
    A->>P: offset = n + 8 MB
  end
  A->>P: checksum is right: video + probe task (one transaction)
  W->>P: take probe
  W->>P: plan: 4 qualities × 20 pieces, audio, thumbnail
  par many workers
    W->>F: 240p pieces
  and
    W->>F: audio
  end
  W->>P: 240p joined: publish. It can be watched now
  W->>F: 480p, 720p, 1080p follow
  B->>A: play
  A-->>B: signed link
  B->>F: playlist, then piece after piece
```

## 4. API

The contract is [`docs/openapi.yaml`](docs/openapi.yaml).

| | | |
|---|---|---|
| `POST` | `/v1/users` | a channel. The token is shown once |
| `POST` | `/v1/uploads` | name, size, SHA-256 |
| `HEAD` | `/v1/uploads/:id` | how far did you get? |
| `PATCH` | `/v1/uploads/:id` | bytes, from `Upload-Offset` on |
| `DELETE` | `/v1/uploads/:id` | never mind |
| `GET` | `/v1/videos`, `/v1/channels/:id/videos` | pages, with a cursor |
| `GET`, `PATCH`, `DELETE` | `/v1/videos/:id` | |
| `GET` | `/v1/videos/:id/play` | signed links for an hour |
| `POST` | `/v1/videos/:id/views` | after 5 seconds of watching |
| `GET` | `/media/:id/master.m3u8`, `/media/:id/720p/seg_00003.ts` | the CDN's part. No login, only the signature |

| Status | Means | The client |
|---|---|---|
| `409 offset_mismatch` | you sent the wrong part | goes on from the `Upload-Offset` in the answer |
| `409 not_ready` | still encoding | waits |
| `413 too_large` | more than 2 GB, or a chunk over 8 MB | |
| `422 checksum_mismatch` | what arrived isn't your file | starts over |
| `403` on `/media` | the link is too old | asks `/play` again |

## 5. Data model

[The migration](db/migrate/):

```mermaid
erDiagram
    users ||--o{ uploads : ""
    users ||--o{ videos : ""
    uploads ||--o| videos : becomes
    videos ||--o{ renditions : "240p, 720p, audio"
    renditions ||--o{ segments : "4 s each"
    videos ||--o{ tasks : ""
    tasks ||--o{ task_edges : "waits for"
    uploads {
        bigint size
        string sha256
        bigint offset "how far we are"
        string state
        timestamptz expires_at
    }
    videos {
        string visibility "public, unlisted, private"
        string state "processing, ready, failed, deleted"
        bigint view_count
    }
    renditions {
        string name
        int bandwidth "peak, measured"
        string state
    }
    tasks {
        string kind
        string state
        int pending_deps "how many it still waits for"
        int priority "240p first"
        int attempts
        string lease_owner "changes with every claim"
        timestamptz lease_until
    }
    view_flushes {
        uuid batch_id PK "already added"
    }
```

| Index | Which question it answers |
|---|---|
| `tasks (priority, id) WHERE ready` | "what is next?" |
| `tasks (lease_until) WHERE running` | "whose worker is gone?" |
| `videos (created_at, id) WHERE ready AND public` | the feed |
| `videos (user_id, created_at, id)` | a channel |
| unique `videos (upload_id)` | one upload, one video |
| `uploads (expires_at) WHERE uploading` | "which were forgotten?" |

Files: `uploads/7.part` while it arrives, `sources/7.bin` when it's complete, and `videos/3/720p/seg_00003.ts`.

The states of a task:

```mermaid
stateDiagram-v2
    [*] --> waiting : depends on others
    [*] --> ready
    waiting --> ready : the last one it waited for is done
    ready --> running : claimed, attempt + 1
    running --> done
    running --> ready : failed, again later
    running --> running : lease ran out, somebody else has it
    running --> failed : 3 attempts, or it can't work
    waiting --> cancelled : the video failed or was deleted
    ready --> cancelled
    running --> cancelled
```

## 6. Deep dives

### 6.1 Uploads that survive a broken connection

Like [tus](https://tus.io): `POST` announces the file (name, size, SHA-256),
`PATCH` sends bytes at an offset, `HEAD` says where to go on.

- **The offset in Postgres is the truth**, not the size of the file on disk. A
  chunk is written at that offset and committed; a request that dies between the
  write and the commit leaves bytes past the offset, and the next write cuts the
  file back to the offset before writing (`truncate`). Without that, the leftover
  bytes stay at the end when the next chunk is shorter than they are.
- **A chunk sent twice** (its answer got lost, the client sends it again) has the
  wrong offset: `409 offset_mismatch` with the server's `Upload-Offset`, and the
  client goes on from there. Two chunks for the same upload at the same moment
  take turns on the row lock; the second gets the 409.
- **The body is read before the row is locked**: a slow client holding a lock for
  the length of its upload would block its own retry.
- **The checksum is checked after the last byte.** A wrong file never becomes a
  video (`422 checksum_mismatch`). The part file becomes the source with a hard
  link, and the part is removed only after the commit, so a failed commit can be
  retried.
- Uploads that nobody finishes expire after a day, and their part files go.

### 6.2 Encoding: a graph of tasks in Postgres

```
probe ──> thumbnail ───────────────────────────────┐
  ├────> audio (the whole track) ──────────────────┤
  ├────> transcode 240p #0..n ──> package 240p ────┴──> publish (playable now)
  ├────> transcode 480p #0..n ──> package 480p        (added when ready)
  └────> transcode 720p #0..n ──> package 720p
```

`probe` reads the upload with ffprobe and plans the rest: renditions no larger
than the upload, and one transcode per 4-second piece of each. A task with
prerequisites waits (`pending_deps`); finishing a task lowers the count of the
ones that wait for it in the same transaction, and the last one makes it ready.
Two tasks finishing at once update the same row, so the row lock makes the
second see the first's count.

`publish` waits only for the lowest rendition, the thumbnail and the audio: the
video can be watched as soon as 240p is done, and the master playlist, built from
the database on each request, gets the higher ones as they finish.

**Workers** take tasks with `FOR UPDATE SKIP LOCKED` (no two take the same one,
nobody waits for a lock), lowest quality first.

```mermaid
sequenceDiagram
  participant A as worker A
  participant P as Postgres
  participant B as worker B
  participant F as files
  A->>P: claim task 43 → lease 30 s, lease_owner = A/7f3a
  Note over A: ffmpeg…, renewing the lease every 10 s
  Note over A: frozen (GC, SIGSTOP, swap)…
  B->>P: claim: lease ran out → lease_owner = B/91c0, attempt 2
  B->>F: ffmpeg → seg_00006.ts.b2e1.tmp
  B->>P: UPDATE … WHERE lease_owner = B/91c0 ✓, then rename into place, commit
  Note over A: …wakes up, ffmpeg finished long ago
  A->>P: UPDATE … WHERE lease_owner = A/7f3a → 0 rows: Fenced
  A->>F: delete its own .tmp, nothing else
```

- **Leases** run out when a worker stops renewing them (it died); someone else
  then takes the task. A worker that only seemed dead keeps running, so every
  claim writes a new `lease_owner` token, and every write of the worker checks
  it: heartbeat, complete, fail.
- **The check protects only what comes after it.** The first version renamed the
  finished segment into place in `perform` and checked the token in `commit`. The
  demo froze a worker, the task was taken over and finished, the rendition was
  packaged, and then the frozen worker woke up and renamed its own file over a
  segment that was already packaged. Its commit was refused, but the file was
  already replaced. Now `perform` writes only scratch files, and `commit` moves them into
  place after the fenced `UPDATE`, while that row is locked: as long as the
  transaction is open, nobody else can claim the task.
- **Failures**: retried with exponential backoff and jitter (2 s, 4 s, 8 s…), then
  given up. A task whose worker died on every attempt (it crashes the process) is
  given up at its next claim, so it can't kill workers forever. A higher
  rendition that fails is left out; anything else fails the video, and its other
  tasks are cancelled; running ones notice at their next heartbeat and kill ffmpeg.
- **Scratch files of workers that died** (kill -9, a lost machine) are known to
  nobody; the workers' maintenance sweeps those older than ffmpeg may run.
- **Deleting** a video hides it at once, cancels its tasks and schedules a purge
  a lease later, so tasks that were still running have stopped before the files go.

**A deadlock worth knowing.** Deleting a video locked the video and then its tasks. A task that finished locked itself and then the video. When both happened at once, Postgres killed one of them, and sometimes that was the user's delete. Now
whoever changes several rows of a video locks the video first ([task_queue.rb](app/services/task_queue.rb)). One fixed order is all it takes.

### 6.3 Segments that join up

Encoding pieces separately is what makes it parallel, and the joins are where it
goes wrong. Three things the demo and the specs found, each checked by decoding
every rendition with ffmpeg:

- **Timestamps.** Each piece starts with a key frame and is shifted to its place
  (`-output_ts_offset`). With B-frames, a piece's decode order starts a frame
  before its first picture, so two frames claimed the same decode time at every
  join; the pieces are encoded without B-frames (`-bf 0`, about 10% larger).
- **Continuity counters.** Every 188-byte MPEG-TS packet has a 4-bit counter per
  stream; each piece started counting at 0, and readers that check it (ffmpeg,
  some TVs) took every join for lost packets and dropped the last frame of each
  piece. `package` renumbers the counters across the rendition's segments
  ([mpegts.rb](app/services/mpegts.rb)), as if one muxer had written them all.
- **Audio** encoded in pieces overlaps by a frame at every join (AAC needs a
  little audio before and after), which you hear as a click. Audio is one task for
  the whole track, cut into segments by ffmpeg while it encodes, and the player
  gets it as a separate track (an HLS audio group), the way YouTube serves audio
  and video separately.

And two things that no test pattern showed, but every phone does:

- **Turned videos.** A phone held upright writes a lying picture and a note "turn by 90°". ffmpeg turns it by itself. We took width and height from the file as they were, so everybody in such a video was squashed.
- **Sound that goes on after the last picture.** The pieces were planned from the length of the *file*. The last ones had no picture, came out empty, and the whole video failed. Now they're planned from the length of the
  picture.

### 6.4 What ffmpeg may read

ffmpeg reads hundreds of formats, and some of them are trouble in an upload: an
HLS or concat playlist can point at the server's own files, and plain text is read
as ANSI art video (the demo's text file was "a video, too short"). Every ffmpeg
and ffprobe that opens an upload gets `-format_whitelist` with the containers
cameras and editors write (mp4/mov, mkv/webm, avi, ts, flv).

### 6.5 Playing: HLS and signed links

`GET /v1/videos/:id/play` returns a master playlist link. The player (hls.js,
or Safari natively) reads it, picks a rendition that fits the bandwidth, and
fetches segments; it switches between renditions at segment boundaries, which
line up because every rendition is cut at the same times.

```
#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="audio",NAME="Main",DEFAULT=YES,URI="audio/index.m3u8?exp=…&sig=…"
#EXT-X-STREAM-INF:BANDWIDTH=503037,AVERAGE-BANDWIDTH=477000,RESOLUTION=426x240,CODECS="avc1.4d401e,mp4a.40.2",AUDIO="audio"
240p/index.m3u8?exp=…&sig=…
```

- **Signed links, not tokens.** `/media/...` is what a CDN would serve: the link
  carries an expiry and an HMAC of the video id and that expiry, so an edge
  server checks it with only the secret. One signature covers every file of the
  video, so the playlists can hand it on to their segments. The price: a video
  made private keeps playing for whoever already has a link, until it expires (an
  hour).
- **Segments never change** (`Cache-Control: immutable`, a year): a re-encode
  would write new names. Playlists are short-lived (10 s), because the master
  grows as renditions finish.
- Bandwidths in the playlist are measured from the segments (`package`), peak and
  average, video plus audio: players choose by them.
- Private videos are for their owner; unlisted ones for whoever has the link;
  someone else's private video is `404`, not `403`.

### 6.6 View counts

A popular video gets thousands of views a second; that many `UPDATE`s of one row
make it the bottleneck. The player sends a view after 5 seconds of playing (one
session counts once an hour):

1. `SET seen:<video>:<session> NX EX 3600`, and only if it was new, `INCR pending:<video>`
   and `SADD dirty <video>`, all in one Lua script.
2. Every 2 seconds a worker takes each dirty video's count: renames
   `pending:<video>` to `flushing:<video>:<batch id>` (atomically, so views that
   come meanwhile start a new count), then in one transaction inserts the batch id
   into `view_flushes` and adds the count to the video, then deletes the key.
3. A crash anywhere leaves either the pending key (counted next time) or a
   flushing key, which the next flush applies again; the batch id makes a second
   apply do nothing. Several workers may flush at the same time.

So `view_count` is a few seconds behind, and exact.

### 6.7 What the demo does

`ruby script/demo.rb` starts the API and three workers on `youtube_demo`, then:
uploads a 30-second 720p video in 256 KB chunks and kills the API halfway (the
client asks `HEAD` and goes on); sends a chunk twice; uploads a file with the
wrong checksum and a text file; while the video is encoded, kills a worker with
its ffmpeg and freezes another past its lease. It checks that every rendition is
ready, that the frozen worker's late work was refused and the tasks taken over,
decodes every rendition through the signed links with ffmpeg (no warnings
allowed), and sends 600 views from 150 sessions at once (150 counted).

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| The connection during an upload | ask with `HEAD`, go on from there |
| The API dies in the middle of a chunk | the offset in Postgres is the truth, bytes after it are cut off |
| The last byte arrives while the upload expires | both lock the row, and the first one wins |
| A worker dies | its task is taken by another after 30 s at most |
| A worker freezes and wakes up | its token is old. It may delete its own scratch file, nothing else |
| A file crashes ffmpeg every time | given up after 3 attempts, the video is `failed` with the reason |
| 1080p fails, the rest is fine | the video plays without it |
| Redis is down | views aren't counted. Watching goes on |
| Postgres is down | no uploads, no new plays. Whoever is watching goes on, the pieces need no database |

## 8. Scaling further

- **Object storage** (S3) instead of a directory: multipart uploads straight from
  the browser with presigned URLs, so the API never carries the bytes, and a
  lifecycle rule for unfinished parts.
- **A CDN** in front of `/media`, checking the signature at the edge.
- **fMP4/CMAF segments** with one encoding for HLS and DASH, more renditions, AV1
  and VP9 next to H.264, and per-title encoding (a cartoon needs fewer bits than
  a football match).
- A **queue per kind of work** (GPU encoders, cheap probes) and autoscaling by queue
  length.
- **Content moderation and copyright matching** (fingerprints) before publishing.
- **Recommendations, comments, search**: their own systems.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| Queue in Postgres | task, video and result change in one transaction | thousands of tasks a second are the limit |
| Many small tasks | one video uses many workers, little is lost when one dies | joining needs care |
| Lowest quality first | it can be watched early | sharp pictures come later |
| Signed links | a CDN can check them alone | a link works until it ends, also after "make private" |
| Several qualities stored | players can switch | almost twice the storage of only the best |
| No B-frames | joins without errors | about 10% bigger files |

## 10. Questions to expect

**Why cut into pieces *before* encoding?** An hour of video takes one machine an hour or more. In 900 pieces, 100 workers take minutes. And a dead worker loses one piece, not the hour.

**Why HLS and not simply an MP4 file?** An MP4 has one quality. With pieces the player can change it every 4 seconds, and the CDN keeps small files that are easy to throw away.

**How long should a piece be?** Short: quicker start and quicker changes. Long: better compression, fewer requests. 2 to 6 seconds is usual.

**Why not upload straight to S3?** Better in production: the API only signs links. S3's multipart upload is the same idea: numbered parts, and asking which ones are there.

**A video gets 10 million views in an hour. What breaks?** Not the video, it's in the CDN. The counter: 2,800 updates a second on one row. That's why views are collected and added every 2 seconds.

**Would you use Kafka or SQS for the queue?** With millions of tasks a day of different length, a real queue is fine. The graph (what waits for what) still has to live somewhere, usually in a workflow engine. See [rides](../rides/README.md).

## 11. Run

Needs Postgres, Redis (database `1`; keys are prefixed with the database name)
and ffmpeg (`brew install ffmpeg`).

```bash
cd youtube
bin/setup --skip-server
bin/rails server           # :8112, the pages and the API
bin/worker --threads 2     # in another terminal: encodes, and moves view counts
bundle exec rspec          # with real ffmpeg, on 2-second test videos
ruby script/demo.rb        # everything, while its parts are killed (port 8113)
```

Open http://localhost:8112/studio.html, create a channel and upload a video; the
home page lists public videos, and the watch page plays them with a quality
picker. `/docs` shows the API (development only).

```bash
curl -s localhost:8112/v1/users -H 'Content-Type: application/json' -d '{"name":"Ann"}'   # {"id":1,"name":"Ann","token":"yt_…"}
curl -s localhost:8112/v1/uploads -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d "{\"filename\":\"a.mp4\",\"size\":$(stat -f%z a.mp4),\"sha256\":\"$(shasum -a 256 a.mp4 | cut -d' ' -f1)\",\"visibility\":\"public\"}"
curl -s -X PATCH localhost:8112/v1/uploads/1 -H "Authorization: Bearer $TOKEN" \
  -H 'Upload-Offset: 0' -H 'Content-Type: application/offset+octet-stream' --data-binary @a.mp4   # up to 8 MB per chunk
curl -sI localhost:8112/v1/uploads/1 -H "Authorization: Bearer $TOKEN"     # Upload-Offset: how far the server got
```

To read the code: [upload_writer.rb](app/services/upload_writer.rb), [task_queue.rb](app/services/task_queue.rb), [steps.rb](app/services/steps.rb), then [playlist.rb](app/services/playlist.rb).
