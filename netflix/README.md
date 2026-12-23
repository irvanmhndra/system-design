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

```mermaid
flowchart LR
  B[browser or pretend viewer] -- "home, search, play, where I stopped" --> C[control plane]
  B -- "every 3 s: where should I be?" --> C
  B -- "video files" --> E1[edge jakarta-1]
  B -. "when that one fails" .-> E2[edge jakarta-2]
  B -. "last resort" .-> O[origin: everything, slow]
  C -- "every 0.5 s: what do you hold, how busy?" --> E1 & E2
  C -- "at night: hold these 16 titles" --> E1 & E2
  E1 <-- "copy from a neighbour first" --> E2
  O -- "copy" --> E1 & E2
```

## Run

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

## What it is made of

| | |
|---|---|
| `lib/flix/catalog.rb` | 121 titles, how popular each is in each region (Zipf), viewers' taste in genres. |
| `lib/flix/edge.rb` | A cache: whole titles placed at night, or a classic CDN (fetch on a miss, forget the least recently used). |
| `lib/flix/steering.rb` | Where a player should go, and the plan for the night. |
| `lib/flix/player.rb` | Which quality to fetch next, when to start, when it stalls. No network, so it can be simulated. |
| `lib/flix/bookmarks.rb` | Where each profile stopped, on disk; rows like "because you watched". |
| `lib/flix/world.rb` | Hundreds of viewers in one process with a pretend clock and shared links. |
| `lib/flix/edge_app.rb`, `control_app.rb` | The same as web servers: HLS, content steering, the site's API. |
| `lib/flix/viewers.rb` | Pretend viewers over real HTTP. |

## What there is to see

**Filling at night, compared with a classic CDN.** This was meant to show that filling at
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

**A release at a fixed hour.** 300 viewers in each region start the new series within 5 s:

| | origin at that moment | stalls |
|---|---:|---:|
| classic CDN, every miss goes to the origin | 446 / 463 Mbps | 1,215 / 986 |
| classic CDN, one asks and the others wait | 119 / 111 | 144 / 281 |
| filled the night before | 199 / 201 | **5 / 6** |

The origin's traffic in the last row is for other titles; the new series costs it nothing. The
edges hold it before the release, and only the control plane knows it may not be played yet.

**Steering is HLS content steering.** The playlist lists every quality once per edge, and the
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

**The buffer decides the quality.** Under 6 s in the buffer: the lowest. Over 20 s: the best the
link has shown it can carry. In between, in proportion (after "BBA", which Netflix published). A
full buffer is also what hides a dead edge: nobody in the demo stalls. In the browser, an edge
taken down with only 6.7 s in the buffer caused one stall of about a second; another time, with
5.4 s, none.

**Give up quickly, and once.** Ruby's `Net::HTTP` silently repeats a GET that timed out, so
a 2 s limit was really 4 s, spent waiting for an edge that was already dead.

**"Continue watching" with clocks that disagree.** Messages can arrive late, so the newest by
the device's clock wins, not the last to arrive. Then a device whose clock is a day ahead would win
for a day, so no message counts as newer than now.

**A cache is worth keeping after a crash.** An edge writes what it holds to disk (a new file, then
renamed). Killed with `-9`, it is back with all 16 titles and copies nothing.

## Numbers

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

Tests: 39 specs, and 32 of 32 deliberate bugs caught.

## Not here, or pretended

- **The picture**: six one-minute test patterns in five qualities; the 121 titles take turns using them.
- **The night's copying** takes the time it should, but no bytes are copied: every edge reads
  the same video folder. Viewers' and edges' link speeds are pretended too, by sending slowly.
- **Planning by file** instead of by title, which would close the gap to the classic cache.
- **Better recommendations** than "watched by the same people", and personal artwork.
- **DRM, subtitles, audio, downloads, subscriptions** (for charging money, see `../payments`).
- **More than one control plane.** Players go on without it, but nobody can start a film.
- **Signing in**: anybody can pick any profile, and video links aren't signed (`../youtube` signs them).
