# Hotel reservation ("Design Booking.com / a hotel reservation system")

*Reported in an Employment Hero engineering interview.* The core question is
always the same: **how do you never sell the same room twice** when many
people book at once, and what happens to rooms people hold but never pay for?

## 1. Requirements
- Search a hotel's availability for a date range; book N rooms of a room type; pay (confirm); cancel.
- **No overbooking**, ever. Double-clicking "Book" makes one reservation.
- Unpaid bookings release their rooms after 15 minutes.

## 2. Estimates
5,000 hotels × 20 room types × 365 nights ≈ 36M inventory rows: fine for one
Postgres. Bookings are a few per second; searches ≫ bookings, so cache or
replicate the read side, and keep the write side strictly consistent.

## 3. API

| Method | Path | Notes |
|---|---|---|
| GET | `/v1/hotels?city=` | hotels + room types |
| GET | `/v1/hotels/:id/availability?check_in=&check_out=&rooms=` | per room type: `rooms_left` (the tightest night), `total_price` |
| POST | `/v1/reservations` + `Idempotency-Key` | `{room_type_id, check_in, check_out, rooms, guest: {name, email}}` → `201 pending` · `200` replay · `409 sold_out` |
| GET | `/v1/reservations/:id` | |
| POST | `/v1/reservations/:id/confirm` | payment succeeded (idempotent) · `409 reservation_expired` |
| POST | `/v1/reservations/:id/cancel` | rooms go back on sale |

## 4. Data model — [`db/migrate/…_create_hotel_tables.rb`](db/migrate/20261012000002_create_hotel_tables.rb)

`hotels` → `room_types` → **`room_inventories(room_type_id, date, total, reserved)`** and `reservations`.

The key insight: you don't book room #304. You book **"one Deluxe for the
night of Oct 20"**, so inventory is a counter per room type per night. A room
number is assigned at check-in. A CHECK constraint `0 <= reserved <= total`
makes overbooking impossible even if the code has a bug.

## 5. Deep dives (read in this order)

| Topic | File | The idea |
|---|---|---|
| **Taking rooms atomically** | [`app/models/room_inventory.rb`](app/models/room_inventory.rb) `take!` | One `UPDATE … SET reserved = reserved + n WHERE … AND reserved + n <= total`. Row locks serialize racers; if fewer rows than nights were updated, some night was full → raise → the whole transaction rolls back. |
| The race it prevents | `spec/requests/reservations_spec.rb` "never overbooks" | 4 threads, real commits, 1 room: exactly 1 booking succeeds. The naive SELECT-then-UPDATE lets several through. |
| Availability | [`app/services/availability.rb`](app/services/availability.rb) | One `GROUP BY room_type HAVING COUNT(*) = nights` with `MIN(total - reserved)`: a stay is only as available as its fullest night. |
| Idempotency | [`app/services/reservations/create.rb`](app/services/reservations/create.rb) | Unique `idempotency_key`; same key + different booking → `409`. |
| Holds that expire | [`app/services/reservations/lifecycle.rb`](app/services/reservations/lifecycle.rb), [`app/jobs/expire_reservations_job.rb`](app/jobs/expire_reservations_job.rb) | `pending` holds rooms 15 min; a job every minute expires them with `FOR UPDATE SKIP LOCKED`. Confirm and expire lock the reservation row, so a late payment can't race the expiry. |
| A bug the tests caught | `Lifecycle.confirm!` | Raising inside `with_lock` rolled back the expiry it had just done, so the rooms stayed held. Errors are now raised **after** the transaction. |
| Inventory window | [`app/jobs/open_inventory_job.rb`](app/jobs/open_inventory_job.rb) | Daily job keeps 365 nights on sale (`insert_all` + unique key = idempotent). |

## 6. Alternatives and scaling (say these out loud)
- **Pessimistic** (`SELECT … FOR UPDATE`, then update) works too. **Optimistic**
  (a version column, retry on conflict) is better when conflicts are rare.
  The conditional UPDATE is the simplest correct option.
- **Overbooking on purpose:** hotels sell ~110% because of no-shows. Allow it
  with `reserved <= total * 1.1` and a policy for walking guests.
- **Scale:** shard by `hotel_id` (a booking never spans hotels). Serve search
  from a cache or replica, accept that it's slightly stale, and let the
  booking UPDATE be the source of truth. A 409 at checkout is acceptable;
  overbooking isn't.
- **Payments:** a hold → pay → confirm saga with expiry as the compensation,
  like `../../gojek/gopay`.

## Run

```bash
bin/rails db:prepare db:seed && bin/rails server   # :8096 (Solid Queue runs the expiry job)
curl 'localhost:8096/v1/hotels/1/availability?check_in=2026-12-01&check_out=2026-12-03'
curl -XPOST localhost:8096/v1/reservations -H 'Content-Type: application/json' -H 'Idempotency-Key: k1' \
  -d '{"room_type_id":3,"check_in":"2026-12-01","check_out":"2026-12-03","rooms":1,"guest":{"name":"Ana","email":"ana@example.com"}}'
bundle exec rspec
```
