# Spotify

"Design Spotify": a catalog of 100 million tracks that people play, search,
keep in playlists and download for the train, a Discover Weekly playlist for
every listener every Monday, and every month the money that subscribers paid
split between the people who own the music.

Playing a file well is the part this app does thinly, on purpose: the YouTube
and Netflix apps in this repo do it in depth (encoding, CDNs, steering,
adaptive bitrate). What is particular to Spotify, and done here in depth:

- **Plays are money.** A play of 30 seconds is a stream, and streams decide
  who is paid. Plays arrive late (offline listening), twice (retries) and from
  machines (stream farms). Each play must be paid at most once, in exactly one
  monthly statement.
- **Discover Weekly.** Thirty tracks a listener has never played, chosen from
  what people with the same taste play, built for everyone in one weekly
  batch that can die halfway and go on.
- **Offline.** Downloads are licences that run out if the phone stays offline
  for 30 days, with limits on devices that two phones can't race past.
- **Playlists several people edit at once,** without one edit undoing another.

**In one minute:** the app sends its plays in batches, each with its own id,
so a batch sent twice is stored once. Once a month, one transaction decides
for every unpaid play whether it counts (30 seconds, at most 10 repeats a day,
no machine-like days) and ties it to that month's statement; 70% of the
subscriptions is split by streams, to the rupiah. Once a week, Postgres
computes which tracks the same people like, and a batch job writes each
listener's 30 tracks, a few hundred listeners per transaction, with its
position saved in the same transaction. Files are served from signed links a
CDN can check; playlists are ordered by rank strings so a move writes one row.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [architecture](#3-architecture) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) · [scaling](#8-scaling-further) ·
[trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**

- Play a track at the quality asked for, starting anywhere in it.
- Search tracks and artists, with typos.
- Playlists: make, rename, share as public or collaborative; add, move and
  remove tracks, also several people at the same time.
- Download tracks to play without a connection, on up to 5 devices.
- Discover Weekly: 30 new tracks every Monday.
- Count plays, and once a month pay rights holders (labels, distributors) from
  the subscriptions, with a statement per rights holder.

**What it must be**

- Playing starts fast and never waits for our database: the file comes from a
  CDN, the database only signs the link.
- No play is paid twice, none is lost, and a play that arrives late is still
  paid, once.
- A statement is exact to the rupiah and can be explained play by play.
- The weekly build may take hours and may crash; listeners never see a half
  built week.

**Not here:** the free tier with ads (another way to fill the pool), podcasts,
lyrics, social features, the real DRM in the app (the server side of it, the
licence, is here), and the encoding pipeline (see the YouTube app).

## 2. Estimates

Round numbers in the order of Spotify's public ones:

| What | Estimate | What it means |
|---|---|---|
| Listeners | 600 M a month, 300 M a day, 250 M paying | |
| Plays | 300 M × 30 a day = 9 B a day, ~100 k/s, peaks ~300 k/s | plays are a log, not rows to update |
| Play events | ~150 bytes each → 1.4 TB a day, 40 TB a month | settlement reads a month of it: a warehouse job |
| Catalog | 100 M tracks × 3 qualities × 3.5 min | 96 + 160 + 320 kbps ≈ 15 MB a track → 1.5 PB |
| Streaming | 50 M listening at the peak × 160 kbps | 8 Tbps: only a CDN can serve that |
| Discover Weekly | 600 M lists × 30 tracks | 18 B rows written every week |
| Neighbours | ~50 M tracks with listeners × 50 | 2.5 B pairs a week |
| Money | 250 M × Rp 55 k (or its local price) × 70% | every rounding rule is worth real money |

The two numbers that shape the design: plays are 100 k/s, so the request path
only appends them; and everything that reads all plays (settlement,
recommendations) is a batch job, never a request.

## 3. Architecture

```mermaid
flowchart TB
  App[the app: phone, desktop, web] -- "POST /v1/plays (batches)" --> API
  App -- "GET /v1/tracks/:id/stream" --> API
  App -- "search, playlists, downloads" --> API
  API[Rails API] --> PG[("Postgres:<br/>catalog, plays, playlists,<br/>licences, statements, lists")]
  API -- "signs a link" --> App
  App -- "GET /audio/…?exp&sig<br/>Range: bytes=…" --> CDN["CDN edge<br/>(here: AudioController)"]
  CDN --> S3[("object storage:<br/>one file per quality")]
  subgraph monthly
    R[Royalties.settle] --> PG
  end
  subgraph weekly
    W[Recommender.build] --> PG
  end
```

The life of a play:

```mermaid
sequenceDiagram
  participant A as app
  participant API
  participant P as plays
  participant M as monthly settlement
  A->>A: played 3:12 of a track on the train (offline)
  A->>A: queue {id: 6f1c…, ms_played: 192000, reason: finished}
  A->>API: POST /v1/plays (when online), batch of 40
  API->>P: INSERT … ON CONFLICT (user_id, event_id) DO NOTHING
  API-->>A: accepted 40 (no answer? send again: duplicates 40)
  Note over M,P: the 1st of the month
  M->>P: one transaction: decide every unpaid play,<br/>tie it to this statement
```

| Part | How many | If it dies |
|---|---|---|
| API | any number, they keep nothing | the app keeps its plays and sends them again |
| Postgres | one here | plays wait in the app (it keeps up to 30 days) |
| CDN | the world | music plays while our API is down, for the links already given |
| Settlement, weekly build | one at a time each (a lock, a row) | start again: settlement redoes everything, the build goes on |

## 4. API

Listeners send their token (`Authorization: Bearer listener-2` in the seeds);
statements need `ADMIN_TOKEN`. Errors are always
`{"error": {"code", "message"}}`. The whole contract is in
[`docs/openapi.yaml`](docs/openapi.yaml), and every response in the request
specs is checked against it.

| Endpoint | What |
|---|---|
| `POST /v1/plays` | a batch of 1–500 plays; answers `accepted`, `duplicates` and `rejected` (with the index and why) |
| `GET /v1/tracks/:id/stream?quality=low\|normal\|high` | a signed link for an hour, and the file's size and bitrate |
| `GET /audio/:track/:file?exp&sig` | the file, as an edge serves it; `Range` gives `206` |
| `GET /v1/search?q=` | tracks and artists, best first |
| `GET /v1/me/discover-weekly` | this week's 30 tracks, each with why (`similar_listeners`, `popular_in_genre`, `new_release`) |
| `POST /v1/devices/:device/downloads` | licences and links for up to 50 tracks |
| `POST /v1/devices/:device/check-in` | the device is online: renew, and list what ran out |
| `DELETE /v1/devices/:device` | sign a device out of downloads |
| `GET/POST /v1/playlists`, `GET/PATCH/DELETE /v1/playlists/:id` | playlists the listener owns or collaborates on |
| `POST /v1/playlists/:id/items` | `{track_id, before \| after}`: add next to an item, or at the end |
| `PATCH/DELETE /v1/playlists/:id/items/:item` | move, remove |
| `POST/DELETE /v1/playlists/:id/collaborators` | the owner adds or removes; a collaborator can leave |
| `GET /v1/statements`, `/v1/statements/2026-11` | a month per rights holder (admin) |

## 5. Data model

```
rights_holders  id, name
artists         id, rights_holder_id, name, genre                      trigram index on name
tracks          id, artist_id, title, genre, duration_ms, released_on,
                popularity (last week's streams)                        trigram index on title
audio_files     (track_id, kbps), bytes, key (never reused)
users           id, name, genres[], token_digest (SHA-256)

plays           id, user_id, event_id (the app's), track_id, started_at, ms_played,
                reason (finished | skipped | stopped), received_at,
                statement_id, counted, not_counted_because
                UNIQUE (user_id, event_id)
                index (started_at) WHERE statement_id IS NULL     ← what the next statement takes
statements      id, month (unique), subscribers, pool_idr, streams, late_streams, not_counted (jsonb)
statement_lines (statement_id, rights_holder_id), streams, amount_idr, user_centric_idr

recommendation_runs  week, status (building | done), next_user_id, neighbors, playlists
track_neighbors      (week, track_id, neighbor_id), similarity        → recommendation_runs, cascade
discover_weekly      (week, user_id, position), track_id, because     → recommendation_runs, cascade

offline_licenses     (user_id, device_id, track_id), expires_at
playlists            id, user_id, name, collaborative, public, version, items_count
playlist_items       id, playlist_id, track_id, rank (collation "C"), added_by
playlist_collaborators (playlist_id, user_id)
```

Two choices worth saying out loud. A play remembers which statement paid it,
so "paid once" is a column, not a hope. And a week's lists hang off its run
row, so a week disappears in one `DELETE`.

## 6. Deep dives

### 6.1 Plays: the app's queue, the server's unique index

The app doesn't report a play when it starts. It reports it when it ends
(finished, skipped, or stopped by playing something else), because only then
is `ms_played` known, and that decides whether it is paid. Plays go into a
queue on the phone, and the queue is sent in batches: when the app is online,
every so often, and when it comes back online after a flight.

Batches get lost in a particular way: the server stored them, the answer
never arrived, and the app sends them again. So every play carries an id the
app made (a UUID), and the table has `UNIQUE (user_id, event_id)`. The whole
batch is one `INSERT … ON CONFLICT DO NOTHING RETURNING id`: what comes back
is what was new, the rest are duplicates. A duplicate is the answer to a
retry, not an error, so the app can retry as often as it likes. The same
batch sent by 20 threads at the same moment: 50 stored, 950 duplicates.

The id is unique per listener, not globally: the app made it, and two apps
can make the same one by bad luck (or bad code). Bad plays in a batch are
listed by index and reason (`unknown_track`, `too_old`, `in_the_future`, …)
and don't stop the others; the app drops them, since sending them again won't
help.

How old may a play be? As old as a download can play without the app coming
online: 30 days (6.6). The constant is literally the same one. A play from
the future is allowed 5 minutes for clocks that are a bit wrong.

### 6.2 What counts as a stream

A play becomes a stream, the thing that is paid, when it lasted 30 seconds.
29.999 seconds is not a stream; it is still kept, because a skip is the best
signal Discover Weekly has (6.4).

Two more rules, both about plays that don't come from a person listening:

- **At most 10 repeats of one track by one listener in one day.** A fan looping
  a song is fine, but the 11th play of the day is not paid. The demo's fan
  played one song 25 times a day: 100 paid, 150 not.
- **A machine-like day pays nothing.** More than 1,000 streams in one day can't
  be a person (a stream is 30 seconds; a day has 2,880 of those). The demo's
  three farm accounts played a 31-second track every 32 seconds for 18 hours:
  30,375 plays, 0 paid. All of that day, not just the plays over 1,000: an
  account that farms is not to be trusted for the first thousand either.

Real fraud detection is far more than two rules (it looks at many accounts
together, at payment cards, at which tracks gain listeners from nowhere). What
matters for the design is where it runs: **before** the money is split, on
all of a month's plays at once, which is why settlement is a batch.

### 6.3 Splitting the money

The pool is what subscribers paid times the share that goes to rights holders:
2,000 listeners × Rp 54,990 × 70% = Rp 76,986,000 in the demo. It is split
pro rata: a rights holder with 3% of the month's streams gets 3% of the pool.

Splitting money into whole rupiah never adds up by itself: three equal shares
of Rp 100 are 33.33 each. The rule here is the largest remainder: round every
share down, then give the rupiah left over to the shares that lost the most in
rounding (ties by id). The lines add up to the pool exactly, and the same
input always gives the same output. A test splits 100 into thirds (34, 33, 33)
and 10 by 1:2:3 (2, 3, 5).

Pro rata has a well-known unfairness: a listener who plays one jazz album all
month pays mostly for pop, because their Rp 55 k goes into the pool and the
pool follows everybody's streams. The **user-centric** split gives each
listener's own payment to what that listener played. Each statement line shows
both; the demo's labels would move by up to Rp 563,444 between the two. Which
one to pay is a contract question, not an engineering one, but an engineer
should know the second one exists and that it is a group-by on the listener
before the sum.

### 6.4 Settling exactly once

On the 1st, `Royalties.settle(month)` runs in **one transaction**:

1. Take an advisory lock, so a second settlement waits, then finds the first
   one's statement and returns it.
2. Create the statement.
3. One `UPDATE … FROM (WITH …)` over every play that has no statement yet and
   started before the month ended: decide counted or not and why, and set
   `statement_id`.
4. Sum per rights holder, split, write the lines.

If the process dies anywhere in it, nothing happened. The demo kills it with
`-9` while step 3 runs: no statement, no play taken; run again, same result as
if it never died.

**Late plays.** Because step 3 takes every unpaid play *up to* the end of the
month, not only the plays *of* the month, a play made offline on 30 October
and sent on 3 November is simply paid by November's statement, which says how
many such late streams it contains. In the demo, 600 plays from 30 October
arrived after October was settled: November paid them, and no play up to
November is without a statement. The rules still look at the play's own day:
a late play that is the 11th repeat of its day isn't paid either, because the
day's repeats count those that earlier statements already paid.

Two guards found while writing the demo:

- **A month that hasn't ended can't be settled.** Settling on the 24th takes
  the plays so far, and the rest of the month arrives in the next statement as
  "late". Refused with `month_not_over`.
- **Months in order.** Settling October after November would take plays that
  November should have taken.

**How fast?** October in the demo: 293,404 plays decided in 15 s on a laptop.
`EXPLAIN ANALYZE` says ~3.5 s to decide and ~6 s to write the rows (every
play is updated, and `plays` has five indexes). Right after the simulated
plays were inserted it took 33 s: the planner's statistics were stale. That
is linear, and it is the point where Postgres stops being the right tool:
270 billion plays a month is a job for a warehouse (Spark or BigQuery over
partitioned files), with the same rules, the decisions written to their own
table instead of updating plays, and the "one transaction" replaced by
"write the statement only when the job has finished".

### 6.5 Discover Weekly

**The idea: item-to-item collaborative filtering.** Two tracks are alike when
the same people like both. Not because of their genre or tempo: because of
the listeners. For every pair of tracks liked by at least 2 of the same
listeners,

```
similarity(A, B) = listeners who like both / sqrt(listeners of A × listeners of B)
```

(cosine similarity: the overlap, corrected for how popular each track is, so
that everything isn't "similar" to the top hit). Each track keeps its 50 most
similar tracks. A listener's 30 tracks are then the neighbours of what they
like, summed, minus what they already played.

*Like* is defined from plays over the last 90 days: a track the listener
streamed more often than they skipped it, at most their 50 most streamed
tracks (so a listener with 3,000 tracks doesn't count 60 times as much as
somebody with 50). A track they **skipped** more than they streamed is a vote
against: its neighbours count against the score, at half weight. Spotify gets more from skips than
from plays, and so does this: in a spec, two listeners with the same taste get
different lists only because one of them skipped a track.

Then the list is shaped:

- at most **2 tracks per artist**, or a listener who likes one prolific band
  gets thirty of its songs;
- **new releases** of artists the listener likes (last 14 days) at places 3
  and 8. A new track has no listeners in common with anything yet, so the
  neighbours can never find it: the cold start of an item;
- listeners with little history get the **popular tracks of the genres they
  picked** when they signed up: the cold start of a user. Listeners who sign up
  after the week was built get that list at once, computed on the request.

**Is it any good?** Recommendations are easy to show and hard to judge, so the
demo simulates listeners with known tastes: genres are split into small
"scenes" of six artists, each listener belongs to one or two scenes and plays
mostly those, and 15% of the time something popular from anywhere (which they
often skip). Nobody tells the recommender about scenes. The lists are built
from ten weeks of plays; then the listeners play one more week, and a list
*hits* if it names at least one track the listener went on to discover
themselves. Against the simplest thing that could work, the 30 most streamed
tracks of last week the listener hasn't heard:

| 2,000 listeners | hit rate | recall | from the listener's own scenes |
|---|---|---|---|
| Discover Weekly | **77.0%** | 43.9% | 47.5% |
| the most popular | 3.3% | 1.0% | 0% |

(Recall: of all the tracks the listeners discovered that week, the share the
lists named. "Own scenes" is under half because listeners really do like some
popular tracks from outside their scenes, and the lists follow that.)

The number of neighbours per track was chosen by measuring, on the same data:

| neighbours | taste tracks | min. listeners in common | hit rate | recall | build |
|---|---|---|---|---|---|
| 20 | 50 | 2 | 64.8% | 32.1% | 6.5 s |
| **50** | **50** | **2** | **77.0%** | **43.9%** | **7.7 s** |
| 100 | 50 | 2 | 79.7% | 46.5% | 11.8 s |
| 50 | 100 | 2 | 77.5% | 44.3% | 10.3 s |
| 50 | 50 | 3 | 77.0% | 43.9% | 7.9 s |

With 20, most of a track's neighbours were tracks the listener already knew,
so little was left to recommend.

**Why not something cleverer?** Real Discover Weekly mixes this with matrix
factorization (every listener and track becomes a vector of ~100 numbers,
learnt so that their dot product predicts plays), audio models (for tracks
with no listeners) and text from playlists' names. Matrix factorization finds
likeness across tracks that never share a listener directly; item-to-item
can be computed in one SQL statement, explained in one sentence ("people who
like X like Y"), and is still the backbone of many recommenders. In an
interview, start here and name the others.

### 6.6 The weekly build: resumable, and invisible until done

`Recommender.build(week)`:

1. `popularity!`: last week's streams per track, for search (one `UPDATE`).
2. `neighbors!`: the whole similarity computation as one
   `INSERT INTO track_neighbors … SELECT`, where the plays are: 97,891 pairs
   for 2,000 listeners in the demo. The whole build takes 7.7 s there.
3. `playlists!` in batches of 500 listeners: lock the run row, read the next
   500 users after `next_user_id`, compute their lists (four queries for the
   whole batch, not four per listener), insert them, and move `next_user_id`,
   **in the same transaction**. Dying between batches loses nothing; dying in
   one loses that batch's transaction and nothing else.
4. `publish!`: set the week's status to `done`. Listeners always read the
   newest `done` week, so until this one `UPDATE` they keep last week's list,
   complete. It also drops weeks older than the one before (kept, to go back
   if a week turns out bad); their lists and neighbours go by cascade.

The demo kills a build with `-9` when 1,000 of 2,000 lists are written: the
week is still `building` and invisible, and running the build again finishes
the other 1,000 in 3.3 s. Two builds started together take turns on the run
row and write every list once.

This is the same "position saved with the output" idea as in the ad-clicks
app, used for a batch instead of a stream.

### 6.7 Playing a track (the thin part)

*The YouTube and Netflix apps do this in depth: encoding ladders, HLS
segments, CDN steering. Here is what a music player needs of it.*

Audio is small: a 3-minute track at 160 kbps is 3.6 MB. So there is one file
per quality (96, 160, 320 kbps, Opus), no segments and no manifest, and
quality changes between tracks, not within one. `GET /v1/tracks/:id/stream`
picks the quality asked for or the best one below it and returns a link
signed with HMAC: path and expiry, valid for an hour. The edge checks the
signature with nothing but the secret (no database), and answers `Range`
requests with `206`, so a player can start in the middle and a download can
resume. The browser in the demo page asks for `Range: bytes=0-` and gets 206.

An hour, because the app fetches the **next** track's link (and its first
few seconds) while the current one plays: that is how one track flows into
the next without a gap, and it needs a link that is still valid three tracks
later or after a pause.

File keys contain a random part and are never reused, so an edge may cache a
file for a year (`immutable`). A new master gets a new key; the old file stays
until no link to it can still be valid (6 hours, a download link's life) and
`Audio.sweep!` deletes it. Deleting it at once would stop whoever is playing it
now: the first version of this code did that, and writing its spec showed it.

### 6.8 Offline: downloads are licences

A download is two things: the file (fetched once, kept encrypted on the
device) and a **licence**: this device may play this track until a date. The
app holds the key to the file and only uses it while the licence is valid;
the server holds the licences, because the limits are on them:

- **30 days.** Every time the app is online it checks in, and every licence of
  that device is renewed. Licences that ran out while it was offline are not
  renewed but listed in `removed`, so the app deletes those files: renewing
  them would mean they played for longer than allowed.
- **5 devices per listener, 10,000 tracks per device.** A device counts while
  it has a valid licence; signing it out (`DELETE /v1/devices/:id`) frees its
  place.

The device limit is the classic check-then-act race: two phones each count
four devices, each add themselves, six. So the check and the insert happen
with the listener's row locked (`SELECT … FOR UPDATE`). The demo has 20 new
phones download at the same moment: 5 get in, 15 are told
`too_many_devices`. Locking the listener's row is cheap because the lock is
per listener: nobody else waits.

### 6.9 Playlists that several people edit at once

The mistake to avoid is positions as numbers. "Move index 3 to index 7"
means something else once somebody else's edit landed a second earlier, and
storing 1, 2, 3 means a move rewrites every row in between.

So every edit names **items by id**: "put item 41 after item 17", "remove item
41". And the order is a **rank string** per item, the same idea and code as
the Jira app's board (Jira calls it LexoRank): the new item gets a string
that sorts between its two neighbours, so adding or moving writes one row.
Strings can always get longer, so there is always room; after the same gap is
split ~120 times the ranks reach 32 characters and the playlist is spaced out
again in one `UPDATE` (a spec makes that happen after ~10).

Edits of one playlist take turns on the playlist's row. That sounds slow and
isn't: even a playlist with millions of listeners gets a few edits a minute.
And it makes two things exact: the 10,000-track limit, and `version`, a number
that goes up with every change so the app knows whether its copy is current.
Twenty people adding after the same track at the same moment all keep their
track, the first item stays first, and the version went up by 20.

Who may do what: the owner everything; collaborators add, move and remove
tracks, and leave, but don't rename, delete, or invite. A private playlist of
somebody else is `404`, the same as one that doesn't exist, so ids can't be
probed. A collaborative playlist can't also be public (as in the real app:
whoever may edit a list should know who sees it), and turning collaborative
off removes the collaborators.

### 6.10 Search

Postgres's `pg_trgm` cuts text into trigrams ("bohemian" is "boh", "ohe",
"hem", …); a typo like "bohemain" still shares most of them.
`word_similarity` matches what was typed against the best-matching part of a
longer title, so "rhapsody" finds "Bohemian Rhapsody". GIN indexes on titles
and artist names make both fast: 9 ms median over the demo's catalog.

Two things the specs caught:

- The `<%` operator that the index serves has its own threshold, 0.6 by
  default: "bohemain rapsody" scores 0.46 and was filtered out before the
  query's own threshold of 0.4 was ever applied. The threshold is now set for
  the transaction.
- Popularity first **added** to the text score, so a track played 30 times
  beat the exact title typed with one typo. It now **multiplies** it: ten times
  the plays is worth 7%, enough to decide between equally good matches
  ("hello": the song everybody plays first), not to beat a better one.

At 100 million tracks, search moves to a search cluster (Elasticsearch or
similar) fed from the catalog, with the listener's own history in the ranking;
the Autocomplete app covers searching while typing.

### 6.11 The demo

`ruby script/demo.rb` (two minutes; a throwaway database `spotify_demo`):

```
  46.1s  2000 listeners, 1959 tracks, 709389 plays over 10 weeks (46 s to simulate)
  46.3s  settle October, killed with -9 while the transaction runs
        ok   nothing half-settled: no statement, no play taken
  62.5s  settled again in 15.2 s: 217355 streams paid, pool Rp 76,986,000
        not paid: machine_like_day        30375
        not paid: over_daily_repeats        170
        not paid: too_short               44904
        ok   pro-rata lines add up to the pool, to the rupiah
        ok   user-centric lines add up to the same pool
        ok   the stream farm's 30375 plays earned nothing (0 paid)
        ok   the fan who loops a song: 100 paid, 150 over the daily repeats
        user-centric instead: Label 6 +Rp 563,444, Label 4 -Rp 332,147
  62.6s  plays made offline at the end of October arrive after it was settled
        ok   November's statement pays them: 600 late streams
        ok   every play up to November belongs to exactly one statement
        ok   settling November again gives the same statement
        ok   December can't be settled before it ends (month_not_over)
  70.2s  build Discover Weekly for 2026-12-14, killed with -9 halfway through the listeners
        ok   after the kill: 1000 of 2000 lists written, week not visible (status building)
        ok   resumed and finished in 3.3 s: 2000 lists, 97891 neighbour pairs
        ok   every listener has one list of at most 30 (smallest 23)
  80.5s  the listeners play the week; did the lists name what they went on to discover?
        discover_weekly  hit rate  77.0%   recall  43.9%   from their own scenes  47.5%
        most_popular     hit rate   3.3%   recall   1.0%   from their own scenes   0.0%
        ok   Discover Weekly finds far more than the most popular tracks
  88.1s  races: 20 threads each, released at the same moment
        ok   one batch of 50 sent 20 times at once: 50 stored, 950 duplicates
        ok   20 new phones download at once: 5 get in, 15 told too_many_devices
        ok   20 people add after the same track at once: all 20 kept, the first stays first, version 41
        ok   a typo still finds the track ("dangdutt 2.3 song 4" → "dangdut 2.3 song 4")
  88.4s  search over 1959 tracks: median 8.8 ms, slowest 16.2 ms

all checks passed
```

### 6.12 Mistakes found on the way

Worth reading, because each is a kind of bug that happens in real systems:

- **The query cache served old rows.** Respacing a playlist used
  `connection.exec_update`, which (unlike `update` or `execute`) doesn't tell
  Rails's query cache that data changed. Inside a request the next read saw the
  old ranks, decided to respace again, and recursed forever. It worked in a
  console, which has no query cache.
- **`has_many#delete_all` nullified instead of deleting** for a join table
  with a composite key, and the `NOT NULL` caught it.
- **A replaced audio file was deleted at once,** cutting off whoever played it
  (6.7). **Settling an unfinished month** made the rest of it late (6.4).
  **320 kbps Opus failed in mono:** at most 256 kbps per channel.
- **Search** dropped typos and ranked popularity above closeness (6.10).
- **A deadlock in the demo,** not the app: 20 threads racing needed 20
  database connections from a pool of 10, and each waited for a connection
  before saying it was ready.

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| The API is down | music already linked keeps playing from the CDN; plays wait in the app's queue |
| An answer to `POST /v1/plays` is lost | the app sends the batch again: duplicates, nothing counted twice |
| A phone is offline for two weeks | its plays arrive late and are paid by the next statement |
| … for five weeks | its downloads stopped playing after 30 days; plays older than 30 days are refused |
| Settlement dies halfway | nothing happened; run it again |
| Settlement runs twice at once | the second waits for the lock and returns the first one's statement |
| The weekly build dies | listeners keep last week's lists; the next run goes on from the saved listener |
| This week's lists are bad | publish last week's again (it is kept) |
| A signed link leaks | it works for at most an hour, for that one file |
| A stream farm plays one track all day | that account's day pays nothing |
| The clock of a phone is a year off | its plays are refused (`too_old` / `in_the_future`) |

## 8. Scaling further

| here | at Spotify's size |
|---|---|
| plays `INSERT`ed into Postgres | the API appends to Kafka (partitioned by listener); a consumer dedups by event id and writes hourly files to the warehouse |
| settlement as one SQL transaction | a Spark/BigQuery job per month over partitioned files; decisions in their own table; the statement written last, so a failed run leaves nothing |
| neighbours in one SQL statement | a Spark job over a sample of the plays (or approximate nearest neighbours over learnt vectors) |
| lists written to `discover_weekly` | written to a key-value store (Cassandra, Bigtable) keyed by listener and week; the API reads one key |
| one `AudioController` | a CDN with hundreds of edges; files in object storage; links signed the same way |
| `pg_trgm` | a search cluster, personalised ranking |
| playlists in Postgres, one lock per playlist | the same model in a sharded store (by playlist id): edits per playlist stay serial and cheap |
| one region | the catalog and playlists replicated everywhere; plays collected per region and merged for settlement |

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| The app makes play ids | retries are harmless without any coordination | a buggy app could reuse ids and lose plays (unique per listener limits the harm) |
| Plays paid by the next open statement | late plays are paid, once, simply | a statement isn't "the plays of the month"; it says how many late ones it has |
| A whole machine-like day unpaid | a farm earns nothing | a real person with a broken app that loops could lose a day |
| Pro rata, user-centric shown | the industry standard, with the alternative visible | the unfairness to niche listeners stays |
| Item-to-item neighbours | one SQL statement, explainable, good enough to measure | misses likeness without shared listeners (matrix factorization finds it) |
| A week visible only when done | never half a week | a week that takes long shows last week's lists for longer |
| One file per quality | simple, cacheable forever | quality can't change in the middle of a track |
| Licence check-in renews all | one request per device | a phone online once a month keeps everything |
| Rank strings | a move writes one row; concurrent adds both survive | ranks grow and sometimes need respacing |
| One lock per playlist | exact limits and versions | a playlist edited thousands of times a second would queue (none is) |

## 10. Questions to expect

**Why not count streams with `UPDATE tracks SET streams = streams + 1`?**
100 k plays a second on a few hot rows (the hits) is a queue at one row, a
retry counts twice, and there is nothing to explain a statement with. Plays
are facts; sums are made from them later.

**A label says their streams are missing. How do you answer?** Every play is
kept with the statement that took it and the reason it wasn't counted. The
answer is a query, not an investigation.

**How do you stop stream farms?** Rules on each account's day here; in reality
also graphs of accounts, payment methods, devices, and tracks whose listeners
appear from nowhere. Whatever finds them must run before the money is split,
which is why settlement is a batch.

**Why is Discover Weekly a weekly batch and not computed when opened?** Six
hundred million lists that change once a week: computing them in advance is
cheaper, and opening the playlist is one read. It also makes the list a thing
people talk about on Monday.

**How is it evaluated?** Offline, like here: build from the past, check
against what came after. Online, by A/B tests on what listeners do with the
list: plays, saves, skips. The offline number is needed to decide what is worth
an A/B test.

**What about a new track nobody has played?** Collaborative filtering can't
see it. Here: new releases of artists the listener likes get fixed places. In
reality also audio models (it sounds like what you like) and editors.

**Why not keep the playlist's order as an array column?** Then every edit
rewrites the array, and two edits at the same moment overwrite each other
unless they lock, which is what one rank per row avoids.

**How does offline playback stay honest without the server?** It doesn't need
to be perfectly honest: the licence date is enforced by the app, and an app
that is tampered with could play longer. What the server controls is that a
device that doesn't check in loses its licences and its place among the five,
and that its old plays aren't accepted.

**Gapless playback?** A client concern: the app fetches the next track's link
and first seconds while the current one plays, and crossfades. The server's
part is a link that stays valid long enough (an hour).

## 11. Run

Needs Postgres (with the `pg_trgm` extension, included in standard builds) and
ffmpeg (only for the seeds and one spec).

```bash
cd spotify
bin/setup --skip-server
bin/rails db:seed        # 1,000 listeners, last month settled, this week built; ~120 MB of audio
ADMIN_TOKEN=admin-demo bin/rails server    # :8160, the page is at http://localhost:8160
bundle exec rspec
ruby script/demo.rb      # the month with its batch jobs killed halfway
```

The page plays Discover Weekly and search results for `listener-2` and
reports the plays as the app would; under 30 seconds and skipped, the play is
stored but isn't a stream. With `curl`:

```bash
T="Authorization: Bearer listener-2"
curl -s localhost:8160/v1/me/discover-weekly -H "$T"
curl -s "localhost:8160/v1/search?q=dangdutt" -H "$T"     # the seeds' tracks are named like "dangdut 2.3 song 4"
curl -s localhost:8160/v1/plays -H "$T" -H 'Content-Type: application/json' -d '{"plays":[
  {"id":"6f1c1e8a-3b52-4c1e-9c39-0b8f5d1e2a77","track_id":1,"started_at":"2026-12-24T08:00:00Z","ms_played":45000,"reason":"finished"}]}'
# {"accepted":1,"duplicates":0,"rejected":[]}; the same again: "duplicates":1
curl -s localhost:8160/v1/statements/2026-11 -H "Authorization: Bearer admin-demo"
```
