# Collaborative documents ("Design Google Docs")

Ana types at the top while Budi deletes a word at the bottom. Neither waits for the other, both see their own typing
immediately, and in the end both have the same text. Saving "the whole document, last one wins" loses somebody's work.
Locking makes everyone wait. This app does what Google Docs does: **operational transformation**.

Open <http://localhost:8109/?user=ana> and <http://localhost:8109/?user=budi> side by side. Tick "Offline" in one,
type in both, untick it.

**In one minute:** a change is a small instruction ("keep 5, insert *hi*, keep 7") made on a known revision. The server
puts all changes to a document in one order. A change that arrives late is rewritten to fit after the ones it didn't know about
(**transform**). Every browser does the same with other people's changes, so all end up with the same text. The list of changes is
the truth; the text is a shortcut.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [design](#3-high-level-design) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) ·
[scaling](#8-scaling-further) · [trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

- Several people edit one text at the same time. Your own typing never waits for the network.
- **Everybody ends up with exactly the same text, and nobody's typing is lost.**
- Keep typing while offline, merge when you're back.
- See who else is there and where.
- Every old version can be read and restored.
- Owner, editors, viewers.

Out of scope: login (`bin/rails 'demo:token[ana]'`), bold and headings, comments, undo of only your own changes.

## 2. Estimates

10M people editing at the same time at peak:

| | |
|---|---|
| Changes | one every ~2 s each (typing is bundled) = **5M/s** in total |
| Per document | rarely more than 10 people = 5/s |
| Storage | 5M/s × 100 bytes = 500 MB/s, ~20 TB a day at that peak rate |
| Open connections | 10M WebSockets, at ~50,000 per server = 200 servers |

Huge in total, tiny per document. And documents have nothing to do with each other. So: **one strict order per
document**, and spread the documents over many machines.

## 3. High-level design

```mermaid
flowchart TB
    ana["Ana's browser<br/>text + OT"]
    budi["Budi's browser<br/>text + OT"]
    api["Rails API"]
    cable["Action Cable<br/>WebSocket"]
    pg[("PostgreSQL<br/>documents, operations,<br/>snapshots")]

    ana -- "(1) my change, made on revision 7<br/>HTTP POST" --> api
    api -- "(2) lock, transform, append<br/>as revision 9" --> pg
    api -- "(3) NOTIFY" --> pg
    pg -- "LISTEN" --> cable
    cable -- "(4) revision 9" --> ana & budi
    budi -. "missed one? GET operations?since=" .-> api
```

Changes go **up** by HTTP, because every request gets an answer. They come **down** by WebSocket, because the browser
can't know when to ask.

### Two changes at the same moment

```mermaid
sequenceDiagram
    participant A as Ana
    participant S as Server
    participant B as Budi
    Note over A,B: everyone has "hello", revision 1
    A->>A: types: "oh, hello"
    B->>B: types: "hello!"
    A->>S: on revision 1: ["oh, ", 5]
    S->>S: revision 2
    B->>S: on revision 1: [5, "!"]
    S->>S: 1 behind: move it past revision 2<br/>[9, "!"] is revision 3
    S-->>B: revision 2, moved past his own "!"
    S-->>A: revision 3: [9, "!"]
    Note over A,B: everyone has "oh, hello!"
```

## 4. API

The contract is [`docs/openapi.yaml`](docs/openapi.yaml); with the server running, open <http://localhost:8109/docs>.

| | |
|---|---|
| `GET`/`POST /v1/documents`, `GET /v1/documents/:id` | List, create, open |
| `POST /v1/documents/:id/operations` | Send a change. Safe to repeat |
| `GET /v1/documents/:id/operations?since=` | What did I miss? |
| `GET /v1/documents/:id/revisions/:n`, `POST …/restore` | Old versions |
| `PUT /v1/documents/:id/shares` | Who may do what |
| `/cable`, `DocumentChannel` | Changes and cursors, live |

```
POST /v1/documents/7/operations
{"client_id": "5b0c…", "seq": 12, "base_revision": 40, "ops": [5, "hi", 7]}

201 {"revision": 43, "client_id": "5b0c…", "seq": 12, "user_id": 1, "ops": [9, "hi", 7]}
```

Read it as: "my 12th change in this tab, made on revision 40". Two others got in between, so it became revision 43 and its
position moved from 5 to 9.

| Answer | Meaning |
|---|---|
| `201` | saved; also when it is a repeat of a change the server already has |
| `403` | you may read, not write |
| `404` | no such document, or not yours: the two look the same on purpose |
| `409 too_far_behind` | over 2,000 revisions missed: load the document again |
| `422 invalid_operation` | it doesn't fit the text, or isn't an operation |

## 5. Data model

[`create_document_tables.rb`](db/migrate/20261222000001_create_document_tables.rb)

```mermaid
erDiagram
    users ||--o{ documents : owns
    documents ||--o{ shares : ""
    users ||--o{ shares : "can open"
    documents ||--o{ operations : "every change, in order"
    documents ||--o{ snapshots : "every 100"
    documents {
        text content "as of revision"
        int revision
    }
    operations {
        int revision "1, 2, 3, no gaps"
        uuid client_id "one browser tab"
        int seq "its 1st, 2nd, 3rd change"
        jsonb ops
    }
    snapshots {
        int revision
        text content
    }
```

The operations are the truth. `content` and `snapshots` could be calculated from them, and exist only for speed. This is **event
sourcing**: store what happened, derive what is.

| Key | What it does |
|---|---|
| `operations (document_id, revision)` primary | the order itself; two changes can't both be revision 9, and "what did I miss since 7?" is one range |
| `operations (document_id, client_id, seq)` unique | a repeated request is recognised |
| `snapshots (document_id, revision)` primary | "the newest snapshot before 90,123" is one lookup |
| `shares (document_id, user_id)` primary | one role per person; the index on `user_id` lists what is shared with me |

`content` changes in the same transaction as the new operation, so the text and the list can't disagree.

## 6. Deep dives

### 6.1 An operation: [`ot.rb`](app/services/ot.rb)

It walks through the whole text: `5` keeps 5 characters, `"hi"` inserts, `-3` deletes 3.
`[5, " you", -6]` on `hello world` gives `hello you`.

Why the whole text and not "insert at position 5"? Because one change can touch several places, and because the total length is a
check: an operation for 11 characters can't be applied to a text of 12. A mistake shows up at once, not as a scrambled document
an hour later.

**Transform** takes two operations made on the same text and rewrites them so that each fits after the other:

```
text + first + second'  ==  text + second + first'
```

It walks through both at once. For `hello`, with Ana's `["oh, ", 5]` and Budi's `[5, "!"]`:

| Step | Ana | Budi | Ana, to go after Budi | Budi, to go after Ana |
|---|---|---|---|---|
| Ana inserts `oh, ` | insert 4 | – | `"oh, "` | keep 4 (step over it) |
| both keep `hello` | keep 5 | keep 5 | keep 5 | keep 5 |
| Budi inserts `!` | – | insert 1 | keep 1 | `"!"` |
| result | | | `["oh, ", 6]` | `[9, "!"]` |

`hello` + Ana + Budi' = `oh, hello!`, and `hello` + Budi + Ana' = `oh, hello!`. And if both delete the same word? The second finds
nothing left to delete, so nothing is deleted twice.

That one rule is what makes everybody end up equal. The spec checks it with 2,000 random pairs. Both insert at the same
place? The one the server had first comes first. Any rule works, as long as everyone uses the same.

### 6.2 The server decides the order: [`submit_operation.rb`](app/services/submit_operation.rb)

```mermaid
flowchart TD
  A["change made on revision 7"] --> L["lock the document row, now at 9"]
  L --> D{"same client_id and seq<br/>already saved?"}
  D -- yes --> R["return that one, change nothing"]
  D -- no --> B{"more than 2,000 behind?"}
  B -- yes --> E["409, load it again"]
  B -- no --> T["transform past 8, then past 9"]
  T --> S["apply, save as revision 10,<br/>every 100th also as a snapshot"]
  S --> C["commit, then tell everybody"]
```

Lock the document row, move the change past everything newer than its `base_revision`, append it as the next revision.
The lock is short and per document, so it doesn't matter that it's one at a time.

Without a server that decides, OT gets very hard (several published algorithms turned out to be wrong). That's why
Google Docs has one, and why peer-to-peer apps use CRDTs.

### 6.3 The browser: [`client.js`](public/client.js)

Your typing is on screen before the server knows about it. So the browser keeps three layers:

1. `revision`: what the server confirmed;
2. `inflight`: sent, no answer yet. **Only one at a time**;
3. `buffer`: typed in the meantime, merged into one change (that's why 1,236 keystrokes became 867 operations in a test).

```mermaid
stateDiagram-v2
  Saved --> Waiting : I type. Send it (inflight)
  Waiting --> WaitingAndTyping : I type more (buffer)
  WaitingAndTyping --> WaitingAndTyping : I type more, merged into the buffer
  WaitingAndTyping --> Waiting : answer arrives. Send the buffer
  Waiting --> Saved : answer arrives
```

Why only one in flight? The server transforms a change past other people's. If I had three on the way, the second would be made on a
text the server has never seen, and it couldn't tell what to transform it against.

Somebody else's change is moved past 2 and 3 before it's shown. **Offline is the same thing with a longer wait**: the
buffer just gets bigger.

### 6.4 Lost, late and double

- **The answer gets lost**: the browser sends the same `(client_id, seq)` again, and a unique index knows it.
- **A WebSocket message gets lost**: revisions have no gaps, so 9 after 7 means "fetch 8".
- **The last message gets lost**: nothing follows it, so nobody sees a gap. Hence a check every 5 seconds.
- **Too big for a message** (Postgres `NOTIFY` holds 8,000 bytes): send only the number. The browser sees a gap and
  fetches it. No extra code needed.

### 6.5 What is a character?

`"🥚".length` is 1 in Ruby and **2 in JavaScript**. Count differently and the first emoji breaks the document for
everyone. Both sides count Unicode code points here, and [`js_spec.rb`](spec/js_spec.rb) runs 1,000 random
operations through both implementations.

### 6.6 Old versions

Revision 90,123 = the snapshot at 90,100 plus 23 operations. **Restore is a new change**, not a rewrite of history: it
goes through the same door as typing, so it works while others are editing.

### 6.7 Access on an open connection

Checking rights when someone connects isn't enough: the connection stays open for hours. Changing a share sends a
message on a second stream, and every open channel of that document checks again and stops if needed.

### 6.8 OT or CRDT?

| | OT (here, Google Docs) | CRDT (Yjs, Automerge) |
|---|---|---|
| Needs a server that decides | Yes | No, works peer to peer |
| Stored per character | Nothing | An id, also for deleted ones |
| Offline for weeks | Transform past everything missed | Just merge |
| Difficult part | `transform` | The data structure |

With a server anyway, plain text and short offline times, OT is the smaller solution. For offline-first apps, take Yjs.

### 6.9 Two bugs worth knowing

- **Spec green, server frozen.** The first test against the real server hung forever: three requests at once, each
  loading a piece of Rails the other one was holding. Development only, but found by backtrace, not by guessing
  (`kill -INFO <puma pid>` prints what every thread is doing).
- **A visitor called "undefined".** Action Cable's ping looks like a message with a number in it. Only visible on screen.

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| My connection | I keep typing; it is sent when I'm back |
| I close the tab while offline | what wasn't sent is **gone**: it is only in that tab's memory. Google Docs keeps it in the browser's storage |
| The server dies before saving | no answer, the browser sends the same change again |
| It dies after saving | same, and the server recognises it |
| It dies between saving and telling the others | they notice within 5 seconds |
| My rights are taken away while I type | the next change gets `403`, and the live stream stops |
| My login ends (after an hour) | sending stops with an error. A real app renews the token in the background |
| A bug makes two browsers differ | the lengths soon disagree and changes are refused. Better: compare a checksum now and then, and load again |

## 8. Scaling further

1. **All connections of one document on one server** (hash of the document id). It keeps the text in memory, orders
   changes there, and writes to the database in batches. No row lock, no `NOTIFY`.
2. **Partition or archive old operations.** Nobody needs single keystrokes from two years ago: keep snapshots.
3. **Redis or NATS instead of `NOTIFY`** when one Postgres can't pass on all messages.
4. **Cursors on their own path.** They're most of the traffic and none of the value: drop them first under load.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| OT with a server | small data, simple rules | nothing works without that server |
| One lock per document | a strict order, no gaps | hundreds of people typing in one document would queue |
| Up by HTTP, down by WebSocket | every change gets a clear answer | two connections, and a change can arrive by both ways |
| Every change is kept | any old version, and who wrote what | storage grows for ever |
| One change in flight | simple, correct | on a slow line, others see my typing in bigger steps |

## 10. Questions to expect

**Why not send the whole text on every save?** The last one to save wins and everything the others typed is gone. Comparing texts (a *diff*
and a merge) works for Git, where a person resolves conflicts. Nobody wants to do that while typing.

**Why not lock the paragraph I'm in?** It works, and older systems did it. Then someone goes to lunch with the lock.

**Two people replace the same word at the same time?** Both words end up in the text, next to each other. Everybody sees the same thing,
and a person removes one. OT promises that all texts are *equal*, not that they make sense.

**How does undo work?** Not "go back to the previous version": that would undo other people's typing. Take my own last change, reverse it, and transform it
past everything since. This app doesn't have it.

**How do bold text and headings fit in?** `keep 5` can carry attributes: `keep 5 {bold: true}`. Transform then also needs a rule for two
people formatting the same word.

**1,000 people open one document to read?** Reading is cheap: every change goes out to 1,000 connections. Cursors aren't: 1,000 people × 1,000 receivers.
Google Docs stops showing them when a document is that busy.

## 11. Run

Needs Postgres. No Redis. Node for one spec and the fuzz test.

```bash
bin/setup --skip-server
bin/rails db:seed
bin/rails server               # :8109
node script/fuzz.mjs 5 10      # 5 people, 10 seconds, random typing, lost answers, dropped connections
bundle exec rspec
```

To read the code: [`ot.rb`](app/services/ot.rb), [`submit_operation.rb`](app/services/submit_operation.rb), then
[`client.js`](public/client.js).
