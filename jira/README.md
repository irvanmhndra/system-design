# Jira ("Design Jira / an issue tracker")

Looks like plain CRUD, until you ask: how do two people get different issue
numbers at the same moment? How do you reorder a board without rewriting every
card? How do you run a query language written by users without SQL injection or
leaking another company's issues? Those are the deep dives.

**In one minute:** one Rails app, one Postgres, and rules that live in the database. The number `ENG-42` comes from a counter on the
project row, inside the same transaction as the issue. The place on the board is a string that sorts between its neighbours, so a drag
writes one row. A search is parsed into a tree and compiled to SQL from a fixed list of fields. Every change also writes a history row,
and that row is what notifications are made from.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [design](#3-high-level-design) · [API](#4-api) · [data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) · [scaling](#8-scaling-further) · [trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

- Organizations (tenants) have projects. Projects have members with a role: admin, member or viewer.
- Issues get readable keys per project (`ENG-42`), with no duplicates and no gaps.
- Each project has its own workflow: its statuses, and the moves allowed between them.
- A board shows the active sprint by status. Drag and drop changes the order.
- Sprints: plan, start (one active per project), complete (unfinished issues move on).
- JQL search with full text, for example `assignee = currentUser() AND status != Done`.
- Comments, `@mentions`, watchers and notifications.
- Every change is in the issue's history.
- **Never** show one tenant's data to another. Two people editing at once must not silently lose work.

Out of scope: login (`bin/rails 'demo:token[ana]'` mints a token), a web UI, attachments, realtime. See section 8.

## 2. Estimates

10,000 organizations × 50 people, each doing ~50 actions a day ≈ 25M writes a day ≈ 300/s, maybe 1,000/s at peak.
Reads are ~10× that. Issues grow by a few hundred million a year.

What that means: **one Postgres goes a long way** (and it's the source of truth anyway). Traffic is per-tenant and
bursty rather than global. The hard part isn't throughput, it's correctness under concurrency on small sets of
rows (one project's counter, one board), plus search over big tables.

| | |
|---|---|
| Writes | 10,000 × 50 × 50 = 25M a day ≈ 300/s, about 1,000/s at peak |
| Reads | 10 × that: 3,000/s, about 10,000/s at peak |
| Issues | say 1 in 25 actions makes one: 1M a day, 365M a year, at ~1 KB = 365 GB a year |
| History | one row for every write: 25M a day × 200 bytes = 5 GB a day. **This is the table that grows** |
| One board | 100 cards × 500 bytes = 50 KB. Read far more often than written |

## 3. High-level design

### Architecture

What runs today: the Rails API (Puma), a Sidekiq worker process, Postgres for
the data and Redis for the job queue. Redis is **not** part of the Postgres
transaction, so a change and its notification job can't be saved together
directly. Instead the change commits an event row (the outbox) and a relay
moves it to Sidekiq afterwards (see "Creating an issue" below).

```mermaid
flowchart TB
    client["Client<br/>(web / mobile / curl)"]
    api["Rails API (Puma)<br/>/v1/..."]
    pg[("PostgreSQL<br/>projects, issues, sprints,<br/>issue_events (outbox),<br/>notifications")]
    redis[("Redis<br/>Sidekiq queues:<br/>default, low")]

    subgraph worker["Sidekiq process (bin/jobs)"]
        relay["OutboxRelayJob<br/>after each commit,<br/>+ cron every 10 s"]
        fanout["FanOutNotificationsJob"]
        rebalance["RebalanceRanksJob"]
    end

    client -- "JSON + Bearer JWT" --> api
    api -- "one transaction:<br/>change + event row" --> pg
    api -- "after COMMIT:<br/>push OutboxRelayJob" --> redis
    redis --> relay & fanout & rebalance
    relay -- "claim unsent events<br/>SKIP LOCKED" --> pg
    relay -- "push fan-out jobs" --> redis
    fanout -- "insert notifications" --> pg
    rebalance -- "respace ranks" --> pg
```

Why so few boxes? The estimate is ~1,000 writes/s at peak, which one Postgres
handles. The hard part is correctness under concurrency, not throughput, so
start simple and add pieces only when a number says so (section 8).

### Inside the Rails app

Controllers stay thin. They authenticate, find what the user may see, check the
role, then call a service. Services hold the rules and the transactions.

```mermaid
flowchart TB
    req["HTTP request"] --> auth["ApplicationController#authenticate!<br/>verify JWT (HS256, issuer)"]
    auth --> scope["Scope to the caller<br/>project: current_user.projects.find_by!(key)<br/>issue: Issues::Finder.visible(user, 'ENG-42')"]
    scope --> role["Role check<br/>require_writer! / require_admin!"]
    role --> svc

    subgraph svc["Services (app/services)"]
        create["Issues::Create"]
        update["Issues::Update"]
        transition["Issues::Transition"]
        rank["Issues::MoveRank"]
        comment["Issues::AddComment"]
        sprints["Sprints::Start / Complete / AssignIssues"]
        search["Search + Jql::*"]
    end

    svc --> events["Events.record<br/>event row (outbox), same transaction"]
    svc --> models["Models (app/models)"]
    models --> db[("PostgreSQL")]
    events --> db
```

Two rules apply everywhere:

- **Not yours = not found.** A project you aren't in, or another
  organization's, returns 404, exactly like one that doesn't exist.
- **One error shape.** Every error is `{"error": {"code", "message"}}`.

### Creating an issue: one transaction, then the outbox

[`Issues::Create`](app/services/issues/create.rb),
[`Events`](app/services/events.rb),
[`OutboxRelayJob`](app/jobs/outbox_relay_job.rb),
[`FanOutNotificationsJob`](app/jobs/fan_out_notifications_job.rb).

```mermaid
sequenceDiagram
    autonumber
    actor C as Client
    participant API as Rails API
    participant DB as PostgreSQL
    participant Q as Redis (Sidekiq)
    participant R as OutboxRelayJob
    participant W as FanOutNotificationsJob

    C->>API: POST /v1/projects/ENG/issues<br/>Idempotency-Key: k1
    API->>DB: SELECT issue WHERE reporter + key = k1
    DB-->>API: none, so this is a new request
    rect rgb(235, 245, 255)
    note over API,DB: one transaction
    API->>DB: UPDATE projects SET issue_counter = issue_counter + 1 RETURNING<br/>(row lock held until COMMIT)
    API->>DB: INSERT issues (number 42, rank after the last one)
    API->>DB: INSERT watchers (reporter, assignee)
    API->>DB: INSERT issue_events ("created", published_at = NULL)
    API->>DB: COMMIT
    end
    API->>Q: push OutboxRelayJob (only after COMMIT)
    API-->>C: 201 ENG-42
    Q->>R: run
    R->>DB: SELECT unsent events FOR UPDATE SKIP LOCKED LIMIT 100
    R->>Q: push FanOutNotificationsJob(event_id) for each
    R->>DB: UPDATE issue_events SET published_at = now(), COMMIT
    Q->>W: run
    W->>DB: INSERT notifications for watchers (except the actor)<br/>unique (user, event), so a duplicate is a no-op
```

If anything fails before COMMIT, **everything** rolls back: the counter bump,
the issue and the event row. Nothing was pushed to Redis yet, so no job runs for
an issue that doesn't exist, and there is no gap in issue numbers.

If the push after COMMIT fails (Redis down, the process dies), the event row is
still there, unsent. The cron run of `OutboxRelayJob` every 10 seconds picks it
up. The details are in [Sidekiq and the outbox](#sidekiq-and-the-outbox).

## 4. API

Full contract: [`docs/openapi.yaml`](docs/openapi.yaml), Swagger UI at `/docs` in development. Every response in
the request specs is validated against it, and a spec fails if a route isn't documented.

| Method | Path | Notes |
|---|---|---|
| GET/POST | `/v1/projects` | create gives you the default workflow and makes you admin |
| GET | `/v1/projects/:key` | project + workflow |
| GET/POST | `/v1/projects/:key/members` | add or change a member (admin) |
| POST | `/v1/projects/:key/issues` + optional `Idempotency-Key` | `201` with the next key, at the bottom of the backlog · `200` replay · `409 idempotency_key_reused` |
| GET/PATCH | `/v1/issues/:issue_key` | PATCH needs the `version` you read · `409 stale_issue` |
| GET/POST | `/v1/issues/:issue_key/transitions` | `{to: "In Review"}` · `409 transition_not_allowed` |
| POST | `/v1/issues/:issue_key/rank` | drag and drop: `{before: "ENG-3"}` or `{after: "ENG-3"}` |
| GET | `/v1/issues/:issue_key/history` | the append-only changelog |
| GET/POST | `/v1/issues/:issue_key/comments` | `@handle` notifies a member |
| PUT/DELETE | `/v1/issues/:issue_key/watch` | |
| GET | `/v1/projects/:key/board` | columns with cards, default the active sprint |
| GET/POST | `/v1/projects/:key/backlog` | unplanned issues · POST takes issues out of a sprint |
| GET/POST | `/v1/projects/:key/sprints` | |
| POST | `/v1/projects/:key/sprints/:id/start`, `/complete`, `/issues` | |
| GET | `/v1/search?jql=&limit=&cursor=` | keyset pages |
| GET | `/v1/notifications?unread=true` · POST `/v1/notifications/:id/read` | |

```
POST /v1/projects/ENG/issues          Idempotency-Key: 5d1c…
{"title": "Login fails on Safari", "issue_type": "bug", "priority": "high", "assignee": "budi"}

201 {"id": 42, "key": "ENG-42", "title": "Login fails on Safari", "status": {"name": "To Do", "category": "todo", …},
     "assignee": {"handle": "budi", …}, "sprint_id": null, "rank": "00160000", "version": 0, …}
```

Send `version` back with your edit. It is how the server knows whether you have seen the latest state.

| Status | When | What the client should do |
|---|---|---|
| `401` | no valid token | log in |
| `403` | you can see the project, but a viewer can't change it | hide the button |
| `404` | it doesn't exist, **or it isn't yours**. Both look the same on purpose | |
| `409` | somebody was faster, or the workflow doesn't allow it | reload, show what changed |
| `422` | the request itself is wrong, also a query with a typo in it | show the message |

Errors are always `{"error": {"code", "message"}}`.

## 5. Data model

[`db/migrate/…_create_jira_tables.rb`](db/migrate/20261107000002_create_jira_tables.rb), and [`…_add_idempotency_key_to_issues.rb`](db/migrate/20261127000001_add_idempotency_key_to_issues.rb).

Who works where, and by which rules:

```mermaid
erDiagram
    organizations ||--o{ users : has
    organizations ||--o{ projects : owns
    projects ||--o{ project_members : has
    users ||--o{ project_members : "is member via"
    projects ||--o{ statuses : defines
    projects ||--o{ workflow_transitions : allows
    statuses ||--o{ workflow_transitions : "from / to"
    projects ||--o{ sprints : plans

    organizations {
        bigint id PK
        string name
    }
    users {
        bigint id PK
        bigint organization_id FK
        string handle "unique per organization"
        string name
    }
    projects {
        bigint id PK
        bigint organization_id FK
        string key "ENG, unique per organization"
        string name
        integer issue_counter "source of issue numbers"
    }
    project_members {
        bigint id PK
        bigint project_id FK
        bigint user_id FK
        string role "admin, member or viewer"
    }
    statuses {
        bigint id PK
        bigint project_id FK
        string name "unique per project"
        string category "todo, in_progress or done"
        integer position
    }
    workflow_transitions {
        bigint id PK
        bigint project_id FK
        bigint from_status_id FK
        bigint to_status_id FK
    }
    sprints {
        bigint id PK
        bigint project_id FK
        string name
        string state "future, active or closed"
        datetime started_at
        datetime completed_at
        integer committed_points "snapshot at start"
        integer completed_points "snapshot at close"
    }
```

The issues, and what happens to them:

```mermaid
erDiagram
    projects ||--o{ issues : contains
    statuses ||--o{ issues : "is in"
    sprints |o--o{ issues : "scheduled in"
    issues |o--o{ issues : "epic parent of"
    users ||--o{ issues : "reports / is assigned"
    issues ||--o{ issue_events : "history"
    users ||--o{ issue_events : "acted"
    issues ||--o{ comments : has
    users ||--o{ comments : wrote
    issues ||--o{ watchers : "watched by"
    users ||--o{ watchers : watches
    issue_events ||--o{ notifications : "fans out to"
    users ||--o{ notifications : receives

    issues {
        bigint id PK
        bigint project_id FK
        integer number "ENG-42 means 42"
        string issue_type "epic, story, task or bug"
        string title
        text description
        bigint status_id FK "same project"
        integer priority "1 lowest to 5 highest"
        bigint assignee_id FK
        bigint reporter_id FK
        bigint sprint_id FK "same project, null = backlog"
        bigint parent_id FK "an epic, same project"
        integer story_points
        string rank "COLLATE C, board order"
        datetime resolved_at
        integer lock_version "optimistic locking"
        tsvector search_vector "generated, GIN index"
        string idempotency_key
        string request_fingerprint
    }
    issue_events {
        bigint id PK
        bigint issue_id FK
        bigint actor_id FK
        string kind "created, updated, transitioned, ..."
        jsonb data "what changed"
        datetime created_at
        datetime published_at "outbox: null = not yet pushed to Sidekiq"
    }
    comments {
        bigint id PK
        bigint issue_id FK
        bigint author_id FK
        text body
    }
    watchers {
        bigint id PK
        bigint issue_id FK
        bigint user_id FK
    }
    notifications {
        bigint id PK
        bigint user_id FK
        bigint issue_event_id FK
        datetime read_at "null = unread"
    }
```

### The constraints that do the real work

Mermaid can't draw these, but they're the reason the design is safe even when
the code has a bug.

| Constraint | Table | What it guarantees |
|---|---|---|
| unique `(project_id, number)` | issues | no two ENG-42s |
| unique `(project_id, rank)`, DEFERRABLE | issues | no two cards in the same slot; checked per statement, so a rebalance can swap ranks |
| unique `(project_id, reporter_id, idempotency_key)` WHERE key IS NOT NULL | issues | a retried create can't make a second issue |
| FK `(project_id, status_id)` → `statuses(project_id, id)` | issues | an issue can't use another project's status (same for sprint and parent) |
| unique `(project_id)` WHERE state = 'active' | sprints | one active sprint per project |
| unique `(user_id, issue_event_id)` | notifications | a retried job can't notify twice |
| unique `(issue_id, user_id)` | watchers | watching twice is one row |
| unique `(organization_id, key)` | projects | two companies can both have ENG |
| CHECK `role IN (...)`, `category IN (...)`, `priority 1..5`, key format | various | bad values can't be stored |

### Indexes and the screens they serve

| Index | Serves |
|---|---|
| `issues (sprint_id, rank)` | the board: one sprint's cards in order |
| `issues (project_id, rank)` (the unique one) | the backlog, paged by rank |
| `issues (project_id, created_at, id)` / `(project_id, updated_at, id)` | search sorted by time, keyset pages |
| `issues (assignee_id, updated_at)` | "assigned to me" |
| GIN `issues (search_vector)` | full-text `text ~ "..."` |
| `issue_events (issue_id, id)` | an issue's history |
| `notifications (user_id, issue_event_id) WHERE read_at IS NULL` | the unread badge and feed |
| `issue_events (id) WHERE published_at IS NULL` | the outbox relay: only the unsent rows |

### Why these choices

Say these out loud:

- `issues.number` is per project, unique with `project_id`. The key `ENG-42` is derived, never stored, so a project key could be renamed.
- `issues.rank` has `COLLATE "C"`, so Postgres sorts it byte by byte, exactly like Ruby.
- **Composite foreign keys** `(project_id, status_id) → statuses(project_id, id)`, and the same for sprint and parent. The database refuses an issue pointing at another project's status, even if the code has a bug.
- A **partial unique index** on `sprints(project_id) WHERE state = 'active'` makes "one active sprint" a database rule.
- `search_vector` is a generated column with a GIN index, so it can't go out of sync with the title and description.

## 6. Deep dives

Read them in this order:

| Topic | File | The idea |
|---|---|---|
| **Issue numbers** | [`Project#next_number!`](app/models/project.rb) | One `UPDATE projects SET issue_counter = issue_counter + 1 … RETURNING`. The row lock lasts until commit, so concurrent creates in a project queue up, and a rollback undoes the bump: no duplicates, no gaps. A Postgres sequence is faster but leaves gaps and needs one sequence per project. The spec races 8 threads. |
| **Double clicks and retries** | [`Issues::Create`](app/services/issues/create.rb) | With an `Idempotency-Key` header, the same request again returns the first issue (`200`) instead of making a second one. A hash of the body tells a retry from a different request that reused the key (`409`). Keys are unique per reporter, with a partial unique index. When the same request runs twice at once, the loser hits that index; its transaction rolls back, including the counter bump, so it returns the winner's issue and no number is skipped. |
| **Board order** | [`Rank`](app/services/rank.rb), [`Issues::MoveRank`](app/services/issues/move_rank.rb) | Position 1, 2, 3 means one drag rewrites every card below. A rank string that sorts between its neighbours (Jira's LexoRank idea) means **one drag writes one row**. Move locks the project row, so two drops into the same gap take turns. |
| Rank growth | [`Issues::RebalanceRanks`](app/services/issues/rebalance_ranks.rb) | Splitting the same gap makes ranks longer. Past 32 characters a job spaces them out again in **one UPDATE**, which works because the unique constraint is `DEFERRABLE`, checked at the end of the statement rather than per row. |
| **Workflow as data** | [`Issues::Transition`](app/services/issues/transition.rb) | Allowed moves are rows, so a new process needs no deploy. Moving to the current status is a no-op, which makes retries and double clicks safe. |
| **Lost updates** | [`Issues::Update`](app/services/issues/update.rb) | People hold a form open for minutes, so we can't keep a lock. The client sends back the `version` it read, and a stale save gets `409`. A short row lock makes check-then-write atomic. |
| **JQL** | [`Jql::Lexer`](app/services/jql/lexer.rb) → [`Parser`](app/services/jql/parser.rb) → [`Compiler`](app/services/jql/compiler.rb) | A real pipeline: text → tokens → AST → SQL. Fields are an allow-list of methods that write their own SQL, values are always bound, and depth, list size and query length are limited. |
| **Search safety** | [`Search`](app/services/search.rb) | The tenant scope is a separate `where`, and Rails parenthesizes the user's condition, so `x OR y` can't escape it. A `statement_timeout` stops a slow query holding a connection. **Keyset pagination** instead of OFFSET: stable when issues arrive between pages, and no re-reading of earlier rows. |
| **History + notifications** | [`Events`](app/services/events.rb), [`FanOutNotificationsJob`](app/jobs/fan_out_notifications_job.rb) | The history row is the outbox: it commits with the change, and [`OutboxRelayJob`](app/jobs/outbox_relay_job.rb) pushes it to Sidekiq afterwards, because Redis isn't in the Postgres transaction. See [below](#sidekiq-and-the-outbox). A unique index on `(user, event)` makes retries safe. Fan-out happens after the request, so a popular issue doesn't slow down whoever commented. |
| **Tenant isolation** | [`ApplicationController#project`](app/controllers/application_controller.rb), [`Issues::Finder`](app/services/issues/finder.rb), [`Issues::References`](app/services/issues/references.rb) | Lookups start from the user's memberships, so another tenant's project is a plain 404. Any assignee or parent a client names is checked against this project. |
| **Sprint completion** | [`Sprints::Complete`](app/services/sprints/complete.rb) | One `UPDATE … WHERE status not done RETURNING id`, not select-then-update. If someone is finishing an issue right now, Postgres waits for their row lock and re-checks, so it stays in the sprint. Points are snapshotted, so velocity stays right later. |
| **N+1** | `Issue.with_details`, spec "costs the same number of queries" | The board loads cards, status, assignee, reporter and parent in a fixed number of queries, whatever the number of cards. |

### Concurrency, case by case

| Situation | Technique | Where |
|---|---|---|
| Two creates at once | Atomic `UPDATE … RETURNING` on the project's counter (row lock) | `Project#next_number!` |
| Double click / client retry | Idempotency key + partial unique index | `Issues::Create` |
| Two people edit the same issue | Optimistic lock (`lock_version`), stale save gets 409 | `Issues::Update` |
| Move to a status | Pessimistic lock (`SELECT … FOR UPDATE`), then check the workflow | `Issues::Transition` |
| Two drags into the same gap | Lock the project row while reading neighbours | `Issues::MoveRank` |
| Two sprints started at once | Partial unique index: one active sprint per project | migration, `Sprints::Start` |
| Sprint closes while an issue is being finished | One `UPDATE … WHERE not done`, which waits for the row lock and re-checks | `Sprints::Complete` |
| Job retried | Unique `(user_id, issue_event_id)` | `FanOutNotificationsJob` |
| Jobs finish out of order | Sort the feed by event id, not notification id | `NotificationsController` |

#### Two creates at once: no duplicate numbers

```mermaid
sequenceDiagram
    participant A as Request A
    participant DB as projects row (ENG)
    participant B as Request B

    A->>DB: UPDATE counter = counter + 1 RETURNING
    note right of DB: A holds the row lock
    B->>DB: UPDATE counter = counter + 1 RETURNING
    note right of B: B waits for A
    DB-->>A: 42
    A->>DB: INSERT ENG-42, COMMIT (lock released)
    DB-->>B: 43
    B->>DB: INSERT ENG-43, COMMIT
```

Wrong answer to avoid: `SELECT MAX(number) + 1`. Both requests read 41 and both
write 42.

#### The same request twice at once: idempotency

```mermaid
sequenceDiagram
    participant A as Request A (key k1)
    participant DB as PostgreSQL
    participant B as Request B (key k1)

    A->>DB: find by key k1: none
    B->>DB: find by key k1: none
    A->>DB: bump counter (42), INSERT issue with key k1
    B->>DB: bump counter: waits for A's row lock
    A->>DB: COMMIT
    DB-->>B: counter = 43
    B->>DB: INSERT issue with key k1
    DB-->>B: unique violation (index_issues_idempotency)
    B->>DB: ROLLBACK (the bump to 43 is undone too)
    B->>DB: find by key k1: ENG-42
    note over B: returns 200 with ENG-42.<br/>The next issue will be ENG-43, so no gap.
```

Same key with a **different** body is a 409: a hash of the body
(`request_fingerprint`) is stored with the key.

#### Two people edit the same issue: optimistic locking

```mermaid
sequenceDiagram
    actor Ana
    actor Budi
    participant DB as issues row (version 0)

    Ana->>DB: GET ENG-7 (version 0)
    Budi->>DB: GET ENG-7 (version 0)
    Ana->>DB: PATCH {version: 0, title: "..."}
    DB-->>Ana: 200, now version 1
    Budi->>DB: PATCH {version: 0, description: "..."}
    DB-->>Budi: 409 stale_issue (now at version 1)
    note over Budi: reload, see Ana's change, then save again
```

Why not lock while Budi edits? People keep a form open for minutes. A database
lock held that long would block everyone else.

#### Drag and drop: one row per move

```mermaid
flowchart LR
    subgraph before["Before"]
        b1["ENG-1<br/>rank 0001"] --- b2["ENG-2<br/>rank 0002"] --- b3["ENG-3<br/>rank 0003"]
    end
    subgraph after["Drag ENG-3 between ENG-1 and ENG-2"]
        a1["ENG-1<br/>rank 0001"] --- a3["ENG-3<br/>rank 0001i<br/>(the only row written)"] --- a2["ENG-2<br/>rank 0002"]
    end
    before --> after
```

Ranks are strings sorted byte by byte (`COLLATE "C"`). There is always a string
between two others, so a move never renumbers its neighbours. Ranks grow when
the same gap is split over and over; past 32 characters `RebalanceRanksJob`
spaces them out again in a single UPDATE. Shown with 4-character ranks here;
real ones are 8 ([`Rank`](app/services/rank.rb)).

### Sidekiq and the outbox

Sidekiq keeps jobs in Redis, and **Redis isn't part of the Postgres
transaction**. Pushing a job straight from the request breaks in one of two ways:

| Where you push | What goes wrong |
|---|---|
| Inside the transaction | The transaction rolls back, but the job is already in Redis: it runs for an issue that never existed. A fast worker can also start before COMMIT and not find the row. |
| After COMMIT (`after_commit`) | The process dies, or Redis is down, between COMMIT and the push: the change is saved, but the notification is lost forever. |

`after_commit` (or Rails 7.2+ `enqueue_after_transaction_commit`) fixes the
first row only. It's fine for jobs you can afford to lose now and then. For
the rest, this app uses a **transactional outbox**:

1. [`Events.record`](app/services/events.rb) writes an `issue_events` row with
   `published_at = NULL` in the same transaction as the change.
2. After the outermost transaction commits
   (`ActiveRecord.after_all_transactions_commit`), it pushes an
   `OutboxRelayJob`. This is the fast path: notifications go out within
   milliseconds.
3. [`OutboxRelayJob`](app/jobs/outbox_relay_job.rb) claims unsent rows with
   `FOR UPDATE SKIP LOCKED`, pushes one `FanOutNotificationsJob` per event,
   and sets `published_at`. A partial index on the unsent rows keeps that query
   fast however much history piles up.
4. [sidekiq-cron](config/schedule.yml) also runs the relay every 10 seconds.
   This is the safety net: an event whose push failed in step 2 still goes out.

```mermaid
sequenceDiagram
    autonumber
    participant API as Request
    participant DB as PostgreSQL
    participant Q as Redis (Sidekiq)
    participant R as OutboxRelayJob
    participant W as FanOutNotificationsJob

    rect rgb(235, 245, 255)
    note over API,DB: one transaction
    API->>DB: INSERT issue
    API->>DB: INSERT issue_events (published_at = NULL)
    API->>DB: COMMIT
    end
    API-xQ: push OutboxRelayJob, but Redis is down
    note over DB: the event is safe in Postgres, still unsent
    Q->>R: 10 s later: the cron runs the relay
    R->>DB: SELECT unsent FOR UPDATE SKIP LOCKED LIMIT 100
    R->>Q: push FanOutNotificationsJob(event_id)
    R->>DB: UPDATE issue_events SET published_at = now()
    note over R,Q: crash after the push, before the UPDATE commits:<br/>the event stays unsent and is pushed again (at-least-once)
    Q->>W: run
    W->>DB: load the event by id (skip if it's gone)
    W->>DB: INSERT notifications<br/>unique (user, event): a duplicate is a no-op
```

The price is **at-least-once** delivery: a crash between the push and the
UPDATE sends an event twice. So every job is idempotent, and here the unique
`(user_id, issue_event_id)` index makes a second fan-out a no-op. The specs
simulate that crash and check that only one notification appears.

Sidekiq rules this app follows:

| Topic | What this app does |
|---|---|
| Job arguments | Pass ids, never records: arguments are stored as JSON, and the record may have changed or be gone. Each job reloads by id and returns if it's gone. |
| Retries | `FanOutNotificationsJob` retries 5 times with backoff, then goes to the Dead set. The relay doesn't retry, because the next cron run picks up what it missed. |
| Queues | `default` (relay, notifications) is polled 3× as often as `low` (rank rebalance): [`config/sidekiq.yml`](config/sidekiq.yml). |
| One at a time per project | Not built into free Sidekiq (that's Enterprise or the `sidekiq-unique-jobs` gem). `RebalanceRanks` locks the project row instead, so a second job waits, then finds nothing to do. |
| Jobs pushed from a transaction | Always after COMMIT, through `after_all_transactions_commit`: a job pushed earlier could run before its data is visible. |
| Ordering | Not guaranteed: many threads and processes. The notification feed sorts by event id. |
| Lost jobs | Free Sidekiq can lose a job that was running when a process was killed hard. Sidekiq Pro's `super_fetch` fixes that. Here the outbox covers the important part, the push. |

The line to say in an interview:

> "Sidekiq stores jobs in Redis, outside the Postgres transaction. So I write an
> outbox row in the same transaction, push a relay job after commit, and a
> sidekiq-cron run of the relay catches anything that didn't get pushed. The
> relay claims rows with `SKIP LOCKED`. That's at-least-once, so every job is
> idempotent."

### Workflow and sprint state machines

#### The default workflow

Each project's workflow is rows in `statuses` and `workflow_transitions`, so a
project can change its process without a deploy. This is the one a new project
gets ([`Project::DEFAULT_MOVES`](app/models/project.rb)).

```mermaid
stateDiagram-v2
    direction LR
    [*] --> ToDo
    ToDo --> InProgress
    InProgress --> ToDo
    InProgress --> InReview
    InReview --> InProgress
    InReview --> Done
    Done --> InProgress: reopen

    ToDo: To Do (todo)
    InProgress: In Progress (in_progress)
    InReview: In Review (in_progress)
    Done: Done (done)
```

The category in brackets drives behaviour: entering a `done` status sets
`resolved_at`, and sprint completion treats `done` issues as finished.

#### Sprints

```mermaid
stateDiagram-v2
    direction LR
    [*] --> future: create
    future --> active: start<br/>(only one active per project)<br/>snapshot committed_points
    active --> closed: complete<br/>unfinished issues go to the next sprint or the backlog<br/>snapshot completed_points
    closed --> [*]
```

### Search: JQL to SQL

[`Jql::Lexer`](app/services/jql/lexer.rb) →
[`Jql::Parser`](app/services/jql/parser.rb) →
[`Jql::Compiler`](app/services/jql/compiler.rb) →
[`Search`](app/services/search.rb).

```mermaid
flowchart TB
    text["'assignee = currentUser()<br/>AND status != Done<br/>ORDER BY priority DESC'"]
    tokens["Tokens<br/>word, op, string, (, ), ..."]
    ast["AST<br/>And(Clause, Clause)<br/>+ order by"]
    sql["SQL condition<br/>fields from an allow-list,<br/>values bound, names looked up<br/>inside the user's organization"]
    query["Final query<br/>WHERE project_id IN (my projects)<br/>AND ( user's condition )<br/>keyset page, 3 s timeout"]

    text -->|Lexer| tokens -->|Parser| ast -->|Compiler| sql -->|Search| query
```

The AST for `type = bug OR type = story AND priority = low`. AND binds tighter
than OR, like in SQL:

```mermaid
flowchart TB
    or["OR"] --> c1["type = bug"]
    or --> and["AND"]
    and --> c2["type = story"]
    and --> c3["priority = low"]
```

Worked through once, with `assignee = currentUser() AND status != Done`:

| Step | Result |
|---|---|
| Lexer | `word(assignee) op(=) word(currentUser) ( ) word(AND) word(status) op(!=) word(Done)` |
| Parser | `And(Clause(assignee, =, [currentUser()]), Clause(status, !=, ["Done"]))` |
| Compiler | `(assignee_id IN (SELECT id FROM users WHERE organization_id = 1 AND handle IN ('ana')) AND status_id NOT IN (SELECT id FROM statuses WHERE lower(name) IN ('done')))` |
| Search | `WHERE project_id IN (projects of ana) AND (…that…) ORDER BY created_at DESC, id DESC LIMIT 51` |

The user's text decides *which* of our SQL pieces are used, never what they say. An unknown field stops in the compiler with a message.
And why 51 and not 50? The extra row only answers "is there a next page?".

### Bugs found while building this

Good interview stories, all real. The first two were caught by specs, the third by running the app, the last three by reading the code again months later:

- **A silently lost move.** `update_columns` on a model with `lock_version` adds `AND lock_version = ?`. With an object older than the row it updated nothing, raised nothing, and the API still answered with the new rank.
- **The opposite surprise.** The fix `update_all(rank: x)` bumped `lock_version`, because Rails does that for Hash updates on locking models, which would fail everyone's open edits. The SQL string form does neither.
- **Notifications out of order.** Sorted by notification id, a newer comment could appear below an older one, because fan-out jobs run concurrently and finish in any order. They now sort by event id.

- **500 for something that had worked.** After the commit, the app pushes a job to Redis. With Redis down that raised an error, so the client heard "failed", sent it again, and there were two issues. What
  happens after the commit must never change the answer: now it's logged, and the cron does the work.
- **An issue in a closed sprint.** "Is it closed?" was checked before the transaction, and the sprint could close in between. Now planning takes a `FOR SHARE` lock on the sprint, which waits for `Complete`.
- **A story with children.** The rule "a parent must be an epic" was checked when a child was added, but not when the *parent* changed its type.

One more that was avoided rather than hit: `select_value("UPDATE … RETURNING")` goes through the query cache, so a second bump in one request could return the first number. See `ApplicationRecord.returning_values`.

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| Redis is down | everything can still be read and changed. Notifications wait, and are made when it is back |
| No worker is running | the same: unsent events pile up in Postgres |
| The app dies between commit and push | the cron finds the event within 10 seconds |
| A worker dies in the middle of a job | the job may run twice. The unique index keeps one notification |
| Someone writes a terrible query | stopped after 3 seconds, and nobody else notices |
| A client times out and sends again | the same issue comes back, if it sent an `Idempotency-Key`. Without one there are two |
| Postgres is down | everything is. A replica that takes over is the next thing to add |

## 8. Scaling further

None of this is built. It's what to draw when the interviewer says "now make it
100× bigger", and the order to add it in.

```mermaid
flowchart LR
    client["Clients"] --> lb["Load balancer"]
    lb --> api1["Rails API"] & api2["Rails API"] & api3["Rails API"]

    api1 & api2 & api3 --> router{"Route by<br/>organization_id"}
    router --> shard1[("Postgres shard 1<br/>primary")]
    router --> shard2[("Postgres shard 2<br/>primary")]
    shard1 -.-> replica1[("read replica")]
    shard2 -.-> replica2[("read replica")]

    api1 & api2 & api3 --> redis[("Redis<br/>board cache, pub/sub")]
    redis --> ws["WebSocket servers<br/>(live boards)"] --> client

    shard1 & shard2 -- "issue_events stream" --> indexer["Indexer"] --> es[("Elasticsearch<br/>search")]
    api1 & api2 & api3 -. "JQL compiled to ES DSL" .-> es

    client -- "presigned upload" --> s3[("S3<br/>attachments")]
```

| Step | When | Why it's safe |
|---|---|---|
| More API servers | CPU-bound | the app keeps no state; everything is in Postgres |
| Read replicas for search and history | reads dominate | an issue page still reads the primary, so you see your own edit |
| Cache the board per project | the board is the hottest read | the key includes a version that changes on every write to the project |
| Live boards | users want updates without refresh | pub/sub is only a hint to refetch; a lost message is a brief staleness |
| Elasticsearch | full text across huge tenants | fed from `issue_events`; Postgres stays the truth, search lags by seconds |
| Shard by `organization_id` | one Postgres is full | every query is already scoped to one organization; a project never spans two |

### More to say

- **Search at scale:** Postgres full text is fine for a tenant's data. For global relevance and facets, stream `issue_events` to Elasticsearch through a consumer, accept that it lags by seconds, and keep Postgres as the truth. JQL would then compile to the Elasticsearch DSL instead: same parser, new backend.
- **Sharding:** shard by `organization_id`. Almost every query is already scoped to one tenant, and a project never spans tenants. Add row-level security as a second line of defence. A noisy tenant moves to its own shard.
- **Read path:** cache the board per project with a version key that changes on every write to that project. Search and history can go to a replica, but an issue page should read from the primary so you see your own edit.
- **Realtime boards:** after commit, publish `{project, issue}` over Redis pub/sub to WebSocket servers, and clients refetch that card. It's a hint, not the truth, so a lost message is only a brief staleness. See ActionCable in `../../gojek/gojek-rails`.
- **Attachments:** the client uploads straight to S3 with a presigned URL, and the database stores only metadata. Never pass files through the app servers.
- **Webhooks:** consume events and deliver with an HMAC signature and retries, like `../../gojek/gopay`.
- **Issue counter contention:** the lock is per project and held briefly. If a bulk import hits it, reserve a block of numbers in one bump.
- **Rank alternative:** optimistic instead of locking: write without a lock, and on a unique violation re-read the neighbours and retry. That's better if moves were frequent; people drag a few cards a minute, so the lock is simpler.
- **History growth:** partition `issue_events` by month like `../logging-service`, and move old partitions to cheaper storage.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| Numbers from a counter row | no gaps, no doubles | creating issues in **one** project happens one after the other |
| Rank as a string | one row per drag | ranks grow, and need a tidy-up now and then |
| `409` for an old version | nobody's work is lost silently | sometimes somebody has to look again |
| Workflow as rows | a new process without a deploy | no code can say `if status == "Done"`; that's what the category is for |
| History row = outbox | one write for two purposes | history and notifications can't be changed separately |
| Search in Postgres | always up to date, one system | no typo tolerance, no good ranking over huge data |

## 10. Questions to expect

**Why not a Postgres sequence for the numbers?** It never gives a number back, so every rolled-back transaction leaves a gap. It's also one sequence per project, thousands of
them. If gaps are fine for you, sequences are faster.

**Why not a number with decimals for the rank?** Between 1 and 2 is 1.5, then 1.25, and after about 50 halvings a double has no room left. Two cards then get the same number,
without an error. A string can always get longer.

**How would you show changes live?** After the commit, publish "ENG-42 changed" to everyone who has the board open. They fetch that card. The message carries no data, so
nobody needs to check rights twice, and a lost one costs nothing but a moment.

**How do you delete an issue?** Not at all here. In a real product: a `deleted_at`, because history, links and numbers point at it. The number is never used again.

**How do custom fields work?** A `jsonb` column with a GIN index, plus a table that says which fields exist and which type they have. One table with a row per value looks cleaner, but
needs a join per field, and a board shows ten fields.

**One customer has 5 million issues and slows down the others. What now?** Move that tenant to its own shard. All data has an organization, so that's a copy and a switch. Until then: limits per
tenant.

**How do you check that no tenant sees another's data?** Every lookup starts from the user's memberships, the search adds its scope outside the user's condition, and there are specs with a second
company for each. Row-level security in Postgres would catch the query someone forgets next year.

## 11. Run

Needs Postgres, Redis and Ruby 3.4.13. Redis database 7 (tests use 8); set
`REDIS_URL` to change it.

```bash
bin/setup --skip-server && bin/rails db:seed
bin/rails server    # terminal 1: the API on :8098, Swagger UI at /docs
bin/jobs            # terminal 2: Sidekiq, which runs the jobs and the outbox cron
```

```bash
TOKEN=$(bin/rails 'demo:token[ana]')
H="Authorization: Bearer $TOKEN"

curl -s -H "$H" localhost:8098/v1/projects/ENG/board | jq '.columns[] | {name, cards: [.issues[].key]}'

# Drag ENG-8 to the top of the backlog: one row changes
curl -s -H "$H" -H 'Content-Type: application/json' -XPOST localhost:8098/v1/issues/ENG-8/rank -d '{"before":"ENG-1"}' | jq '{key, rank}'

# A move the workflow doesn't have: 409
curl -s -H "$H" -H 'Content-Type: application/json' -XPOST localhost:8098/v1/issues/ENG-8/transitions -d '{"to":"Done"}'

# JQL
curl -s -H "$H" -G localhost:8098/v1/search --data-urlencode 'jql=project = ENG AND priority >= high ORDER BY priority DESC' | jq '[.issues[] | {key, priority}]'

# Mention Budi, then read Budi's notifications (needs bin/jobs running)
curl -s -H "$H" -H 'Content-Type: application/json' -XPOST localhost:8098/v1/issues/ENG-4/comments -d '{"body":"@budi can you check?"}'
curl -s -H "Authorization: Bearer $(bin/rails 'demo:token[budi]')" localhost:8098/v1/notifications | jq '.notifications[0]'
```

Demo users: `ana` (admin), `budi`, `citra`, `dewi` (viewer) in Acme, and `eko` in Globex, who can't see any of it.

```bash
bundle exec rspec   # 97 examples
```
