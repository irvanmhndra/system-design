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

```mermaid
flowchart LR
  M["merchant's server"] -- "POST /v1/payments<br/>Idempotency-Key" --> API
  API -- "1. commit: I'm going to do this<br/>3. commit: what came of it" --> DB[("Postgres<br/>payments, operations,<br/>ledger, events")]
  API -- "2. charge, key = operation id" --> P["provider<br/>(fake, and unreliable)"]
  P -- "webhooks" --> API
  W["workers"] -- "operations without an answer:<br/>ask again, same key" --> P
  W -- "signed webhooks" --> M
  P -- "settlement report" --> W
  W --> DB
```

## Run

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

## One payment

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

## The ledger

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

## Two at the same time

| | |
|---|---|
| capture and cancel | the payment is locked; a unique index allows one of them to be pending |
| refunds of more than was paid | refunds on their way count as given |
| two payouts of everything | the balance row is locked, the second sees what is left |
| a payout and a refund | the refund took its money when it was asked for, not when it succeeded |
| a refund fails after the release | the money goes back to where the payment's money is now |

A refund may push a merchant below zero: the customer gets their money, and the
next payments make up for it. A payout never does.

## Reconciliation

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

## Webhooks to merchants

An event is written in the transaction of the change it tells about (an outbox),
and sent by a worker. At least once, in no promised order: receivers look at `id`
and `version`. The signature covers the time, so old messages can't be replayed.
Addresses in private networks are refused after the name is resolved, and exactly
that address is used.

## The demo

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

## What a real one does differently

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
