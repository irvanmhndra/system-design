# Payment system

"Design a payment system" (Stripe, or the part of a shop that takes money). A
customer pays, the money goes through a payment provider we don't control, and
later the merchant gets it, less our fee. Traffic is small next to a news feed.
What is hard: **every network call can fail in a way that leaves nobody knowing
whether money moved**, and no answer may ever be a guess.

The interesting parts:

- **"We don't know" is an answer.** A timeout isn't a no. The money may have been
  taken and only the answer got lost.
- **Idempotency keys** on both sides: from the client to us, and from us to the
  provider. Asking again is always safe.
- **A double-entry ledger** that can't lose a cent: Postgres refuses entries that
  don't add up to zero, and changes to old ones.
- **Reservations**: a refund or payout takes its money from the balance before
  the provider is asked, so two of them can't spend the same money.
- **Webhooks** in (twice, late, in any order) and out (an outbox, signed, retried).
- **Reconciliation**: the provider's report against our books, line by line. The
  last net for every bug nobody thought of, in our code or in theirs.

**In one minute:** write down what you are going to do, commit, ask the provider, write down what came of it. If nothing came back, the answer is "we don't know yet", never "failed", and
a worker asks again with the same key until there is an answer. Every movement of money is an entry in a ledger whose rows add up to zero, and once a day the provider's report is compared
with it line by line.

Contents: [requirements](#1-requirements) · [estimates](#2-estimates) · [architecture](#3-architecture) · [API](#4-api) ·
[data model](#5-data-model) · [deep dives](#6-deep-dives) · [failures](#7-what-happens-when-something-breaks) · [scaling](#8-scaling-further) ·
[trade-offs](#9-trade-offs) · [interview questions](#10-questions-to-expect) · [run](#11-run)

## 1. Requirements

**What it does**

- A merchant charges a customer, at once or in two steps (reserve now, take later), cancels and refunds, also in parts.
- The money becomes available to the merchant after 7 days (a minute in development), less our fee. They can have it paid out.
- Merchants are told what happened, by signed webhooks.
- The provider's settlement reports are compared with our books.

**How well**

- **Never charge twice, never lose a cent, never guess.**
- Any request may be repeated, by anybody, at any time.
- Every number can be explained later: who, when, why.
- Correct first, then available, then fast. A payment may take 5 seconds, it may not be wrong.

**Left out on purpose:** card data (the provider keeps it), disputes, fraud checks, changing currencies.

## 2. Estimates

1 million payments a day:

| | |
|---|---|
| Payments | 1M / 86,400 s ≈ **12/s**, perhaps 200/s on a sales day |
| Calls to the provider | about the same, 1 to 3 seconds each: 200/s × 2 s = 400 waiting at once |
| Ledger postings | ~10 per payment over its life: 10M rows a day × 100 bytes = 1 GB a day |
| Webhooks out | 2 to 4 per payment: ~40/s |
| Kept for | 10 years, by law in many countries: 3.6 TB |

**What follows from this**

- This is *small*. One Postgres does it, so there is no reason to give up transactions. Nobody should start a payment system with microservices and eventual consistency.
- Waiting for the provider is what needs capacity: threads, not CPU.
- The ledger is what grows. Partition by month, and keep daily sums.

## 3. Architecture

```mermaid
flowchart TB
  M["merchant's server"] -- "POST /v1/payments<br/>Idempotency-Key" --> API
  API -- "1. commit: I'm going to do this<br/>3. commit: what came of it" --> DB[("Postgres<br/>payments, operations,<br/>ledger, events")]
  API -- "2. charge, key = operation id" --> P["provider<br/>(fake, and unreliable)"]
  P -- "webhooks" --> API
  W["workers"] -- "operations without an answer:<br/>ask again, same key" --> P
  W -- "signed webhooks" --> M
  P -- "settlement report" --> W
  W --> DB
```

### One payment, and an answer that got lost

```mermaid
sequenceDiagram
  participant C as client
  participant A as API
  participant D as Postgres
  participant P as provider
  participant W as worker
  C->>A: pay 10.00, key order-17
  A->>D: commit: key + payment (processing) + operation (pending)
  A->>P: charge 10.00, key op_x
  P-->>P: takes the money
  Note over A,P: the answer gets lost
  A->>C: 202 processing
  W->>P: charge 10.00, key op_x (again)
  P->>W: that one succeeded already
  W->>D: commit: captured + ledger entry + event
  W->>C: webhook payment.captured
  C->>A: pay 10.00, key order-17 (again)
  A->>C: 201, the same payment, captured
```

The provider is never called inside a transaction, and never before the intention
is stored. Whatever dies between two steps leaves a `pending` operation whose
lease runs out, and a worker asks again ([operations.rb](app/services/operations.rb)).

The outcome can arrive from three sides: the call, a webhook, a report. Whoever
is first books it, under a lock; the others find it done
([settle.rb](app/services/settle.rb)). If one says yes and another no, that is a
discrepancy for a person.

After 12 attempts it still isn't "failed". It stops and calls a person.

### The client's key

- It is stored in the same transaction as the operation. There is no moment with
  one and not the other.
- Two requests at the same moment: the second insert waits for the first.
- The same key with another amount is refused (422).
- What is stored is *which operation*, not a copy of the answer. Asking again
  tells how it ended, not how it looked then.
- A refused request (409, 422) rolls the key back: nothing happened.

### The states of a payment

```mermaid
stateDiagram-v2
    [*] --> processing
    processing --> captured : charge succeeded
    processing --> authorized : only reserved
    processing --> failed : the bank said no
    authorized --> captured : capture
    authorized --> canceled : void
    captured --> captured : refund, all or a part
```

A state only says what is certain. What is on its way is an *operation* with its own state: `pending`, `succeeded` or `failed`. So there is no `refunding` or `capturing`, and no
question what `refunding` means when two refunds run at once.

## 4. API

The contract is [`docs/openapi.yaml`](docs/openapi.yaml). Everything that moves money needs an `Idempotency-Key`.

| | | |
|---|---|---|
| `POST` | `/v1/merchants` | open an account. The API key is shown once |
| `POST` | `/v1/payments` | charge, or reserve with `"capture": false` |
| `POST` | `/v1/payments/:id/capture`, `/void`, `/refunds` | |
| `GET` | `/v1/payments`, `/v1/payments/:id` | |
| `GET` | `/v1/balance`, `POST /v1/payouts` | |
| `GET` | `/v1/events` | what webhooks would have said |
| `POST` | `/v1/provider/webhooks` | for the provider, signed |
| `GET` | `/v1/admin/audit`, `/v1/admin/discrepancies` | do the books add up? What needs a person? |

```
POST /v1/payments            Idempotency-Key: order-17
{"amount": 1000, "currency": "USD", "source": "tok_ok"}

201 {"id": "pay_x7…", "status": "captured", "amount": 1000, "captured_amount": 1000, "refunded_amount": 0, "fee": 59,
     "refund_pending_amount": 0, "pending_operation": null, "version": 2, …}
```

| Status | Means | The client |
|---|---|---|
| `201` | it's decided: look at `status`, it may be `failed` | shows the result |
| `202` | we don't know yet | shows "processing", waits for the webhook or asks again |
| `409` | not possible in this state, or not enough balance | tells the user |
| `422` | wrong request, or the key was used for another one | is wrong, fix it |
| `503`, or no answer | nothing is known | sends the same request **with the same key** |

## 5. Data model

[`create_payment_tables`](db/migrate/):

```mermaid
erDiagram
    merchants ||--o{ payments : takes
    merchants ||--o{ accounts : "pending, available"
    payments ||--o{ operations : "charge, capture, refund, …"
    merchants ||--o{ operations : payout
    idempotency_keys |o--|| operations : "stands for"
    entries ||--|{ postings : "add up to 0"
    accounts ||--o{ postings : ""
    merchants ||--o{ events : "is told"
    settlement_reports ||--o{ settlement_lines : ""
    payments {
        text status
        bigint amount "smallest unit, never a float"
        bigint captured_amount
        bigint refunded_amount
        timestamp available_at
    }
    operations {
        text uid "also the key at the provider"
        text kind
        text status "pending = we don't know"
        int attempts
        timestamp next_attempt_at "lease, or when to ask again"
        timestamp settled_at "seen in a report"
    }
    entries {
        text kind
        text reference "unique with kind"
    }
    postings {
        bigint amount "debit +, credit −"
    }
```

| Rule in the database | What it prevents |
|---|---|
| `(merchant_id, key)` is the primary key | two operations for one key |
| unique `payment_id` where an operation is pending | capture and void at once |
| unique `(kind, reference)` on entries | booking something twice |
| trigger at commit: the sum is 0 | a cent that appears or vanishes |
| trigger: no update, no delete | changing the past |
| `refunded_amount BETWEEN 0 AND captured_amount` | giving back more than was taken |

| Index | Which question it answers |
|---|---|
| `operations (next_attempt_at) WHERE pending` | "whom do we have to ask again?" |
| `operations (finished_at) WHERE succeeded AND not settled` | "what does the provider still owe us?" |
| `payments (available_at) WHERE not released` | "whose money is free now?" |
| `events (next_attempt_at) WHERE pending` | "which webhooks are due?" |

## 6. Deep dives

### 6.1 The ledger

A payment of 10.00 with a fee of 0.59, refunded by 4.00, then settled. Debit is
positive, credit negative; every row adds up to zero.

| | provider owes us | bank | merchant: pending | merchant: available | refunds in transit | our fees | provider's costs |
|---|---|---|---|---|---|---|---|
| capture | +10.00 | | −9.41 | | | −0.59 | |
| refund requested | | | +4.00 | | −4.00 | | |
| refund succeeded | −4.00 | | | | +4.00 | | |
| released after 7 days | | | +5.41 | −5.41 | | | |
| settled: payment | −10.00 | +9.90 | | | | | +0.10 |
| settled: refund | +4.00 | −4.00 | | | | | |

- **The database keeps the rules**, with a trigger that checks the sum at commit and
  one that refuses updates and deletes. Mistakes are corrected with a new entry.
- **The same thing can't be booked twice**: `(kind, reference)` is unique.
- **Only merchants have a running balance.** A payout must know and lock it. Our own
  accounts are in every payment; one row with a running total would make all
  payments wait in one line, so theirs is a sum over the postings.
- **Amounts are whole numbers** in the smallest unit. A fraction or a string is
  refused, not rounded.
- [audit.rb](app/services/audit.rb) checks that statuses, balances and postings
  tell the same story. It runs after every spec, too.

**How to read it.** Every column is an account, every row an event. In the row "capture" the provider owes us 10.00 more (+), we owe the merchant 9.41 more (−), and we earned 0.59 (−). When the
provider pays, its debt goes back to zero and the bank has the money. A column that should be empty in the end and isn't, like *refunds in transit*, shows exactly where something is stuck.

### 6.2 Two at the same time

| | |
|---|---|
| capture and cancel | the payment is locked; a unique index allows one of them to be pending |
| refunds of more than was paid | refunds on their way count as given |
| two payouts of everything | the balance row is locked, the second sees what is left |
| a payout and a refund | the refund took its money when it was asked for, not when it succeeded |
| a refund fails after the release | the money goes back to where the payment's money is now |

A refund may push a merchant below zero: the customer gets their money, and the
next payments make up for it. A payout never does.

### 6.3 Who may ask the provider?

Whoever holds the lease: `next_attempt_at` in the future means that somebody is at it.

```mermaid
stateDiagram-v2
    [*] --> leased : created together with its key, attempt 1
    leased --> done : a clear yes or no
    leased --> waiting : no answer
    waiting --> leased : the time is over, a worker or the client's retry takes it
    leased --> waiting : whoever had it died, the lease ran out
    waiting --> a_person : 12 attempts
    a_person --> done : a webhook or a report still tells
```

Two may still ask at once, when the first is only slow. That's harmless: both send the same key, and the provider does it once. The lease saves work, the key makes it right.

### 6.4 Reconciliation

[reconcile.rb](app/services/reconcile.rb) compares each line of the report:

| found | then |
|---|---|
| matches | the provider owes us less, the bank has more |
| we were still waiting for it | it is settled now: this ends even the longest "we don't know" |
| `wrong_amount`, `unknown_line`, `settled_twice`, `failed_here` | the bank gets what arrived; the difference goes to `suspense` |
| `missing` | still owed to us; closed by itself when a later report has it |
| `wrong_total` | the lines don't add up to the report's own total |

Each line is a transaction of its own and is booked once, so a broken import is
simply started again.

### 6.5 Webhooks to merchants

An event is written in the transaction of the change it tells about (an outbox),
and sent by a worker. At least once, in no promised order: receivers look at `id`
and `version`. The signature covers the time, so old messages can't be replayed.
Addresses in private networks are refused after the name is resolved, and exactly
that address is used.

### 6.6 The demo

`ruby script/demo.rb`: 10 customers, 3 merchants, 25 seconds. One in ten provider
calls times out after taking the money, gets lost, or fails after taking it.
Clients lose patience and repeat requests that are still running. The API is
killed twice, workers three times, and one is frozen for 5 seconds. One run:

```
2848 payments, 528 refunds, 47 payouts; clients asked again 261 times
ok   the provider took money exactly as often as we say (2390 times, 60105453)
ok   and gave back exactly as much (9743807)
ok   payouts agree, and no merchant was paid twice (41955152)
ok   the books add up
ok   all five mistakes in the report were found, and nothing else
ok   every webhook arrived (3897 events)
```

## 7. What happens when something breaks

| Broken | Effect |
|---|---|
| We die before the first commit | nothing happened. The client tries again |
| We die between the commit and the call | the operation is `pending`, a worker asks after the lease |
| The provider took the money, the answer got lost | the same: asking again returns the first result |
| The provider is down for an hour | payments answer `202` and are decided later. Shops that need a yes at once have to say no |
| The provider sends a webhook twice, or before its own answer | the first one books it, the others change nothing |
| The merchant's server is down | tried again for hours, then `dead`. They can read `/v1/events` |
| Postgres is down | `503`. No money moves without a record |
| Our code booked something wrong | the audit or the next report shows it. The correction is a new entry |
| The provider made a mistake | the difference is in `suspense`, with a discrepancy for a person |

## 8. Scaling further

- **Cards** are typed into the provider's form in the browser; we only see a token.
  This API refuses anything that looks like a card number.
- **3-D Secure, bank transfers, QRIS**: the customer has to do something first, so a
  payment waits for minutes or days in one more status, `requires_action`.
- **Several providers**, chosen by cost and health. A payment without an answer must
  never be tried at another one: that would be a new charge.
- **A circuit breaker.** When the provider hangs, every request here waits 5 seconds
  and takes a thread. Real ones stop asking for a while, and answer 202 at once.
- **Disputes** take money back months later, with a fee and a deadline.
- **Fraud checks**, limits for each merchant, and holding back more from new ones.
- **Keys expire.** Stripe forgets idempotency keys after a day or more; here they
  stay. A provider forgets them too, so asking again after that is a new charge:
  the retries must end before.
- **Scale**: partition by merchant. A payment touches one merchant, so it needs no
  transaction across shards. Old postings are summed up into daily balances.

## 9. Trade-offs

| Choice | What we get | What we pay |
|---|---|---|
| Commit before the call | nothing is ever forgotten | two transactions and a worker, instead of one simple method |
| "We don't know" as a state | never a wrong answer | every client has to handle `202` |
| Store the operation, not the answer | a retry sees how it ended | a retry may get another answer than the first request |
| Ledger that can't be changed | every number can be explained | more rows, and corrections are extra entries |
| Take a refund's money at the request | no double spending | a merchant sees less money while the refund is on its way |
| Running balance only for merchants | our own accounts don't become a queue | our totals are a sum over many rows |
| Wait for the provider in the request | most clients get a result at once | a slow provider blocks our threads |

## 10. Questions to expect

**Why not mark a payment as failed after a timeout?** Because the shop would let the customer pay again, and then there are two charges. "I don't know" is worse to look at and better to have.

**Client key and provider key: why two?** The client's key protects against the client sending twice. Ours protects against *us* sending twice. A request can be repeated on either side, without the other knowing.

**What if the provider has no idempotency keys?** Then after a timeout you may only *ask*: does a charge with my reference exist? If it can't answer that either, never repeat automatically, and wait for the report.

**Why double entry, isn't one `balance` column enough?** A column says how much. When it's wrong, nobody can say since when or why. Here a balance is the sum of its reasons.

**Why integers?** `0.1 + 0.2` isn't `0.3` in floating point. Cents are whole numbers. Watch out: the yen has no cents, and some currencies have three digits.

**Would you use a saga or two-phase commit?** The provider offers no two-phase commit. What's here is a saga of one step, with a retry instead of a compensation. A refund is the compensation, and it's a payment of its own.

**What do you put on the dashboard?** Age of the oldest `pending` operation, operations waiting for a person, the audit result, and the balance of `suspense`. All four should be close to zero.

## 11. Run

Needs only Postgres. No real provider, cards or money: the provider is
[lib/fake_provider.rb](lib/fake_provider.rb).

```bash
cd payments
bin/setup --skip-server
bin/rails server           # :8116, the dashboard and the API
bin/cluster                # in another terminal: the fake provider (:8117) and a worker
bundle exec rspec
ruby script/demo.rb        # a bad day, then the books are checked (ports 8118, 8119)
```

Open http://localhost:8116, open an account and take payments. The card decides
what goes wrong. `/docs` shows the API (development only).

```bash
curl -s localhost:8116/v1/merchants -H 'Content-Type: application/json' -d '{"name":"Kopi"}'     # {"api_key":"sk_…", …}
curl -s localhost:8116/v1/payments -H "Authorization: Bearer $KEY" -H 'Idempotency-Key: order-17' \
  -H 'Content-Type: application/json' -d '{"amount":1000,"currency":"USD","source":"tok_timeout"}'
curl -s localhost:8116/v1/admin/audit -H 'Authorization: Bearer dev-admin-token'
```

To read the code: [operations.rb](app/services/operations.rb), [idempotency.rb](app/services/idempotency.rb), [settle.rb](app/services/settle.rb),
[ledger.rb](app/services/ledger.rb), then [reconcile.rb](app/services/reconcile.rb).
