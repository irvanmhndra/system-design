# Design Netflix

A small streaming service: profiles, a home page with rows, search, "continue watching" on
any device, and real video that plays in the browser from the nearest cache that has it.
Uploading, encoding queues and view counts are in [`../youtube`](../youtube/README.md); this
one is about what Netflix does differently:

- **The catalog is known in advance**, so caches ("edges") inside the internet providers'
  networks are filled at night, before anybody asks. Netflix calls its own Open Connect.
- **Steering** tells every player which edge to use: near, holding the title, not too busy.
- **The player** picks its quality file by file and moves to another edge in the middle of
  a film when one dies.

**In one minute:** films are known long before anybody presses play. So at night they are copied to caches inside the internet providers' networks. When somebody plays one, a steering service names the best cache: near, has the film, not too
busy. The player asks again every 3 seconds, and changes quality or cache in the middle of the film when it has to.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [architecture](#3-architecture) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) · [scaling](#8-scaling-further) ·
[trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**

- A home page with rows for each profile: continue watching, trending, because you watched, popular by genre.
- Search, and a page for each title.
- Play in the quality that the connection can carry.
- Go on where you stopped, on any device.
- Release a new series at a fixed moment, everywhere at once.

**How well**

- **The picture starts quickly and doesn't stop.** Everything else comes after that.
- A cache may die in the middle of a film without anybody noticing.
- The origin, far away and expensive, should send as little as possible.
- Watching goes on when the website is down.

**Left out on purpose:** uploading and encoding (see [youtube](../youtube/README.md)), sign-in, payment, copy protection.

## 2. Estimates

100 million viewers a day, 2 hours each, 4 Mbit/s on average:

| | |
|---|---|
| Video | 100M × 7,200 s × 4 Mbit/s = 360 PB a day |
| On average | **33 Tbit/s** |
| In the evening | perhaps 3 times as much: 100 Tbit/s |
| One cache server | ~100 Gbit/s, so at least **1,000 servers**, better 2,000 |
| The catalog | 10,000 titles × 5 GB in all qualities = 50 TB. A big cache holds a good part of it |
| "Where I stopped" | 25M watching at once, every 10 s = 2.5M writes/s |
| Steering | 25M at once, every 5 minutes in a real one: ~80,000/s |

**What follows from this**

- No single place can send 100 Tbit/s. The servers have to stand where the viewers are, in the providers' networks.
- If caches serve 95%, the origin still sends 5 Tbit/s. Every percent counts.
- The catalog is small and known, the audience is huge. The opposite of YouTube, and the reason why caches can be filled in advance.
- The website is a small system next to a gigantic one.

## 3. Architecture

```mermaid
flowchart TB
  B[browser or pretend viewer]
  C[control plane]
  subgraph region [Jakarta]
    E1[edge jakarta-1] <-- "copy from a neighbour first" --> E2[edge jakarta-2]
  end
  O[origin: everything, slow]
  B -- "home, search, play<br>every 3 s: where should I be?" --> C
  B -- "video files<br>from the other edge when one fails" --> region
  C -- "every 0.5 s: what do you hold, how busy?<br>at night: hold these 16 titles" --> region
  O -- "copy at night" --> region
  O -. "last resort" .-> B
```

Pressing play, and an edge that dies:

```mermaid
sequenceDiagram
  participant P as player
  participant C as control plane
  participant E1 as edge jakarta-1
  participant E2 as edge jakarta-2
  P->>C: play t017, I'm in Jakarta
  C-->>P: go on at 12:40, and this playlist
  Note over P: every quality is listed once per edge
  P->>E1: files 190, 191, 192, …
  loop every 3 s
    P->>C: I'm at jakarta-1. Where should I be?
    C-->>P: stay
  end
  E1--xP: dead
  Note over P: 20 s are in the buffer, the picture goes on
  P->>E2: file 193
  C--xE1: no status for 3 s: out of the list
```

Two halves that need each other very little:

| | Control plane | Data plane |
|---|---|---|
| Does | home, search, steering, where I stopped, the plan for the night | sends files |
| Traffic | small answers | nearly all of it |
| If it dies | nobody can start a film, everybody watching goes on | players go to the next edge |

| File | |
|---|---|
| `lib/flix/catalog.rb` | 121 titles, how popular each is in each region (Zipf), viewers' taste in genres. |
| `lib/flix/edge.rb` | A cache: whole titles placed at night, or a classic CDN (fetch on a miss, forget the least recently used). |
| `lib/flix/steering.rb` | Where a player should go, and the plan for the night. |
| `lib/flix/player.rb` | Which quality to fetch next, when to start, when it stalls. No network, so it can be simulated. |
| `lib/flix/bookmarks.rb` | Where each profile stopped, on disk; rows like "because you watched". |
| `lib/flix/world.rb` | Hundreds of viewers in one process with a pretend clock and shared links. |
| `lib/flix/edge_app.rb`, `control_app.rb` | The same as web servers: HLS, content steering, the site's API. |
| `lib/flix/viewers.rb` | Pretend viewers over real HTTP. |

## 4. API

**The site**

| | | |
|---|---|---|
| `GET` | `/api/home?profile=ana&region=jakarta` | the rows |
| `GET` | `/api/search?q=silent` | |
| `GET` | `/api/titles/t017` | details, similar titles |
| `GET` | `/api/play/t017` | where to go on, and the playlist's address |
| `GET` | `/api/master/t017.m3u8` | the playlist: 5 qualities × each source |
| `GET` | `/api/steer/t017.json` | where to be now (HLS content steering) |
| `POST` | `/api/progress` | `{profile, title, position, at, device}`, every few seconds |
| `GET` | `/api/ops`, `POST /api/release`, `POST /api/night` | behind the scenes |

**An edge**

| | | |
|---|---|---|
| `GET` | `/hls/t017/1400/index.m3u8`, `/hls/t017/1400/3.ts` | for players |
| `GET` | `/status` | for the control plane: what I hold, how busy I am |
| `POST` | `/fill` | tonight, hold these. Copy from there |
| `GET` | `/copy/t017` | for other edges |

```
GET /api/steer/t017.json?region=jakarta&_HLS_pathway=jakarta-1
200 {"VERSION": 1, "TTL": 3, "PATHWAY-PRIORITY": ["jakarta-1", "jakarta-2", "medan-1", "origin"]}
```

`403` means: this title exists, and isn't out yet.

## 5. Data model

No database. What has to survive is little:

| What | Where | How |
|---|---|---|
| Where each profile stopped | journal on disk | profile, title, position, time, device. The newest time wins |
| The new series is out | a file that exists or doesn't | |
| What an edge holds | `titles.json` on the edge | written new, then renamed |
| Plays of the last minutes, status of the edges | memory | rebuilt within seconds |
| The catalog | code | in a real one, a database with a big cache in front |

```mermaid
erDiagram
    PROFILE ||--o{ BOOKMARK : ""
    TITLE ||--o{ BOOKMARK : ""
    TITLE ||--|{ FILE : "5 qualities x 15 pieces"
    EDGE }o--o{ TITLE : "holds tonight"
    REGION ||--|{ EDGE : ""
    BOOKMARK {
        float position "seconds"
        float at "the device's clock, never later than now"
        string device "decides when times are equal"
    }
    EDGE {
        int capacity_kb
        int kbps "its link"
        float load "demand / link"
    }
```

For a real one, bookmarks are the interesting table: millions of writes a second, always read by profile, and the newest wins. That's what Cassandra is good at: partition by profile, cluster by title.

## 6. Deep dives

### 6.1 Filling at night, compared with a classic CDN

This was meant to show that filling at
night wins. It is not that simple:

| 12 new viewers a second, ~550 at once (seeds 1 and 2) | from edges | origin, mean | origin, peak | busiest edge |
|---|---:|---:|---:|---:|
| classic CDN, warm | 88.7 / 87.6% | 85 / 93 Mbps | 122 / 150 | **161 / 171%** |
| classic CDN, cold | 80.9 / 81.2% | 141 / 132 | **423 / 393** | 176 / 154% |
| night, every edge the same titles | 70.0 / 71.2% | 226 / 218 | 295 / 310 | 90 / 98% |
| night, popular on all, the rest spread | 76.8 / 76.6% | 175 / 178 | 242 / 244 | 95 / 107% |

A warm classic cache serves *more* from the edge. It keeps just the files people watch, while
the night's plan stores whole titles in all five qualities, most of which nobody plays. (Open
Connect plans by file, for this reason.) What the night buys is elsewhere: the copying
happens when the links are idle, there is no cold start, and, because steering knows what
each edge holds, it can choose by load. A classic CDN sends a title to the edge its hash
picks, and that one gets 1.6 times what it can send.

Spreading the less popular titles over a region's edges, instead of the same on each,
takes about a fifth off the origin's load, for free.

### 6.2 A release at a fixed hour

300 viewers in each region start the new series within 5 s:

| | origin at that moment | stalls |
|---|---:|---:|
| classic CDN, every miss goes to the origin | 446 / 463 Mbps | 1,215 / 986 |
| classic CDN, one asks and the others wait | 119 / 111 | 144 / 281 |
| filled the night before | 199 / 201 | **5 / 6** |

The origin's traffic in the last row is for other titles; the new series costs it nothing. The
edges hold it before the release, and only the control plane knows it may not be played yet.

### 6.3 Steering is HLS content steering

The playlist lists every quality once per edge, and the
player asks the control plane every 3 s which edge to use. So a dead control plane doesn't
stop anybody who is watching. Three things had to be learned:

- *List the edges that don't have the title yet.* Steering can only choose from the list. Viewers
  who started while the edges were empty stayed at the origin for the whole film, at four times
  what it can send, with six idle edges beside it.
- *Let players stay.* Two edges with nearly the same load take turns being the calmest, and
  every player would move every few seconds. The player says where it is, and stays while
  that edge is fine.
- *Asking where to go isn't playing.* Pretend viewers asked again through "play", which counted
  as another play and pushed the title up in "trending".

### 6.4 The buffer decides the quality

Under 6 s in the buffer: the lowest. Over 20 s: the best the
link has shown it can carry. In between, in proportion (after "BBA", which Netflix published). A
full buffer is also what hides a dead edge: nobody in the demo stalls. In the browser, an edge
taken down with only 6.7 s in the buffer caused one stall of about a second; another time, with
5.4 s, none.

### 6.5 Give up quickly, and once

Ruby's `Net::HTTP` silently repeats a GET that timed out, so
a 2 s limit was really 4 s, spent waiting for an edge that was already dead.

### 6.6 "Continue watching" with clocks that disagree

Messages can arrive late, so the newest by
the device's clock wins, not the last to arrive. Then a device whose clock is a day ahead would win
for a day, so no message counts as newer than now.

### 6.7 A cache is worth keeping after a crash

An edge writes what it holds to disk (a new file, then
renamed). Killed with `-9`, it is back with all 16 titles and copies nothing.

### 6.8 Numbers

`ruby script/demo.rb`, two runs: 36 viewers for 60 s, 6 edges of 12 Mbps, an origin of 15. The new
series comes out, one edge is killed, one is frozen for 8 s, then the control plane is killed.

| | |
|---|---|
| filling six empty edges | 15 s |
| plays, stalled | 80 and 80, none |
| from edges | 83% and 83% |
| time to the first picture | 0.29 s median, 0.7 s for 9 in 10 |
| the new series from the origin | nothing, both times |
| where a profile stopped, after the control plane died | still known |

Tests: 40 specs, and 32 of 32 deliberate bugs caught.

### 6.9 The plan for the night

What will each region watch tomorrow? Half of the guess is what the catalog expects, half is what was played lately. The new series gets a big share in advance. Then the edges are filled ([steering.rb](lib/flix/steering.rb)):

| Title | Share of plays | Goes to |
|---|---|---|
| "Season of Rain" (new) | 30% | every edge of the region |
| the most watched | 2% and more each | every edge of the region |
| the others | less | one edge of the region, chosen by hash |
| no room any more | | stays at the origin |

Edges copy from each other first, from the origin only when nobody near has it. So a title crosses the ocean once, not six times.

**A bug worth knowing.** An edge that got more titles than fit copied the first one that had no room, couldn't store it, noticed that it was missing, and copied it again. For ever. Now a title without room waits for the next plan. A loop that
works until "wanted equals held" needs an answer for "that will never be".

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| An edge dies | players take the next source from their list. The buffer hides it |
| An edge hangs | the same after a short timeout. After 3 s without a status, nobody new is sent there |
| All edges of a region | other regions' edges, then the origin: more expensive, maybe a lower quality |
| The control plane | everybody watching goes on. Nobody can start a film |
| The origin | everything that edges hold still plays. No filling tonight |
| A phone was offline for an hour | its old position arrives late, and loses against the newer one |
| A phone's clock is a day ahead | counted as "now" |
| The disk of an edge is full | what fits is held, the rest waits for the next plan |

## 8. Scaling further

- **The picture**: six one-minute test patterns in five qualities; the 121 titles take turns using them.
- **The night's copying** takes the time it should, but no bytes are copied: every edge reads
  the same video folder. Viewers' and edges' link speeds are pretended too, by sending slowly.
- **Planning by file** instead of by title, which would close the gap to the classic cache.
- **Better recommendations** than "watched by the same people", and personal artwork.
- **DRM, subtitles, audio, downloads, subscriptions** (for charging money, see `../payments`).
- **More than one control plane.** Players go on without it, but nobody can start a film.
- **Signing in**: anybody can pick any profile, and video links aren't signed (`../youtube` signs them).

In production, on top of that:

- **Several control planes** in several regions, with bookmarks copied between them. The newest wins everywhere, so the order of arrival doesn't matter.
- **Start from real network data**: which edge is near isn't geography, it's which provider the viewer uses.
- **Precompute the home page** for each profile. It's opened far more often than it changes.
- **Try new versions of a quality ladder or a player** on 1% of the viewers and compare how often the picture stops.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| Fill at night | copying when lines are empty, no cold start | room for files nobody plays. A warm classic cache serves more from the edge |
| Whole titles | simple to plan and to steer | worse than planning by file |
| Steer by load | no edge drowns | the service must know the state of all edges |
| The player decides | goes on without the control plane | old players on old TVs can't be fixed quickly |
| Quality by buffer, not by measured speed | calm, few stops | starts in low quality |
| Newest clock wins | no server has to decide the order | a wrong clock can lose a few seconds of progress |

## 10. Questions to expect

**How is this different from YouTube?** There, anybody uploads anything at any time, and most videos are watched by few. Here, a few thousand titles are known in advance. So YouTube caches what was asked for, and Netflix stores what will be.

**Why not simply rent a CDN?** Netflix did, at first. At this size, own machines in the providers' networks are cheaper, and the provider likes it too, because the traffic never leaves its network.

**A new season comes out at 8 pm. What happens?** Nothing special, if the files were there the night before. The only thing that changes at 8 is a flag. That's the best kind of launch.

**How does the player choose the quality?** By how many seconds it has in reserve. Little: the smallest. Much: the best that the line has carried so far.

**What do you measure?** Time to the first picture, how often and how long it stops, average quality, share served from edges. Not CPU.

**Where do you keep "continue watching"?** In a store made for many writes by key, with copies in several regions. Losing a few seconds of it hurts nobody, so it needn't be strict.

## 11. Run

Needs Ruby, and ffmpeg for the picture (the specs and the demo work without).

```bash
cd netflix
bundle install
bin/cluster                 # makes the video once (230 MB, under a minute), then all on :8300
bundle exec rspec
ruby script/demo.rb         # viewers watch while edges and the control plane die
ruby script/compare.rb      # ways to fill the caches, compared
```

Open http://localhost:8300 and pick a profile. While a film plays, the line below it shows
which edge it comes from, and a button takes that edge down for 20 s. "Behind the scenes"
shows the edges, where steering sends each region, and the release button for the new
series. Open a second browser with the same profile to continue there. The browser loads
hls.js from a public CDN, so the page needs internet access.

To read the code: [steering.rb](lib/flix/steering.rb), [edge.rb](lib/flix/edge.rb), [player.rb](lib/flix/player.rb), then [control_app.rb](lib/flix/control_app.rb).
