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

```mermaid
flowchart LR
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

## Run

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

## Uploads that survive a broken connection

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

## Encoding: a graph of tasks in Postgres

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

### Segments that join up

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

### What ffmpeg may read

ffmpeg reads hundreds of formats, and some of them are trouble in an upload: an
HLS or concat playlist can point at the server's own files, and plain text is read
as ANSI art video (the demo's text file was "a video, too short"). Every ffmpeg
and ffprobe that opens an upload gets `-format_whitelist` with the containers
cameras and editors write (mp4/mov, mkv/webm, avi, ts, flv).

## Playing: HLS and signed links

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

## View counts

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

## What the demo does

`ruby script/demo.rb` starts the API and three workers on `youtube_demo`, then:
uploads a 30-second 720p video in 256 KB chunks and kills the API halfway (the
client asks `HEAD` and goes on); sends a chunk twice; uploads a file with the
wrong checksum and a text file; while the video is encoded, kills a worker with
its ffmpeg and freezes another past its lease. It checks that every rendition is
ready, that the frozen worker's late work was refused and the tasks taken over,
decodes every rendition through the signed links with ffmpeg (no warnings
allowed), and sends 600 views from 150 sessions at once (150 counted).

## What a real one would do differently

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
