# Collaborative documents ("Design Google Docs")

Ana types at the top while Budi deletes a word at the bottom. Neither waits for the other, both see their own typing
immediately, and in the end both have the same text. Saving "the whole document, last one wins" loses somebody's work.
Locking makes everyone wait. This app does what Google Docs does: **operational transformation**.

Open <http://localhost:8109/?user=ana> and <http://localhost:8109/?user=budi> side by side. Tick "Offline" in one,
type in both, untick it.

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
flowchart LR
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

## 5. Data model: [`create_document_tables.rb`](db/migrate/20261222000001_create_document_tables.rb)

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

The operations are the truth. `content` and `snapshots` could be calculated from them, and exist only for speed.

## 6. Deep dives

### 6.1 An operation: [`ot.rb`](app/services/ot.rb)

It walks through the whole text: `5` keeps 5 characters, `"hi"` inserts, `-3` deletes 3.
`[5, " you", -6]` on `hello world` gives `hello you`.

**Transform** takes two operations made on the same text and rewrites them so that each fits after the other:

```
text + first + second'  ==  text + second + first'
```

That one rule is what makes everybody end up equal. The spec checks it with 2,000 random pairs. Both insert at the same
place? The one the server had first comes first. Any rule works, as long as everyone uses the same.

### 6.2 The server decides the order: [`submit_operation.rb`](app/services/submit_operation.rb)

Lock the document row, move the change past everything newer than its `base_revision`, append it as the next revision.
The lock is short and per document, so it doesn't matter that it's one at a time.

Without a server that decides, OT gets very hard (several published algorithms turned out to be wrong). That's why
Google Docs has one, and why peer-to-peer apps use CRDTs.

### 6.3 The browser: [`client.js`](public/client.js)

Your typing is on screen before the server knows about it. So the browser keeps three layers:

1. `revision`: what the server confirmed;
2. `inflight`: sent, no answer yet. **Only one at a time**;
3. `buffer`: typed in the meantime, merged into one change (that's why 1,236 keystrokes became 867 operations in a test).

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

## 7. Bugs found on the way

- **Spec green, server frozen.** The first test against the real server hung forever: three requests at once, each
  loading a piece of Rails the other one was holding. Development only, but found by backtrace, not by guessing
  (`kill -INFO <puma pid>` prints what every thread is doing).
- **A visitor called "undefined".** Action Cable's ping looks like a message with a number in it. Only visible on screen.

## 8. Scaling further

1. **All connections of one document on one server** (hash of the document id). It keeps the text in memory, orders
   changes there, and writes to the database in batches. No row lock, no `NOTIFY`.
2. **Partition or archive old operations.** Nobody needs single keystrokes from two years ago: keep snapshots.
3. **Redis or NATS instead of `NOTIFY`** when one Postgres can't pass on all messages.
4. **Cursors on their own path.** They're most of the traffic and none of the value: drop them first under load.

## 9. Run

Needs Postgres. No Redis. Node for one spec and the fuzz test.

```bash
bin/setup --skip-server
bin/rails db:seed
bin/rails server               # :8109
node script/fuzz.mjs 5 10      # 5 people, 10 seconds, random typing, lost answers, dropped connections
bundle exec rspec
```
