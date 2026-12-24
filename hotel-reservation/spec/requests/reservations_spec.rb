require "rails_helper"

RSpec.describe "Hotel reservations" do
  let(:hotel) { Hotel.create!(name: "Test Hotel", city: "Jakarta") }
  let(:deluxe) { hotel.room_types.create!(name: "Deluxe", capacity: 2, price_per_night: 900_000, total_rooms: 2) }
  let(:check_in) { Date.current + 10 }
  let(:check_out) { check_in + 2 } # 2 nights

  before { RoomInventory.open!(deluxe, from: Date.current, to: Date.current + 60) }

  def book(key: SecureRandom.uuid, rooms: 1, from: check_in, to: check_out, room_type: deluxe)
    post "/v1/reservations", as: :json, headers: { "Idempotency-Key" => key },
         params: { room_type_id: room_type.id, check_in: from, check_out: to, rooms:, guest: { name: "Ana", email: "ana@example.com" } }
  end

  def availability(from: check_in, to: check_out, rooms: 1)
    get "/v1/hotels/#{hotel.id}/availability", params: { check_in: from, check_out: to, rooms: }
    json["room_types"].first
  end

  def reserved_per_night = deluxe.inventories.where(date: check_in...check_out).order(:date).pluck(:reserved)

  it "books, holds the rooms, and locks the price" do
    book(rooms: 2)
    expect(response).to have_http_status(:created)
    expect(json).to include("status" => "pending", "nights" => 2, "rooms" => 2, "total_price" => 3_600_000)
    expect(reserved_per_night).to eq([ 2, 2 ])
    expect(availability).to include("rooms_left" => 0, "available" => false)
  end

  it "refuses when ANY night is full, and leaves the other nights untouched" do
    book(from: check_in + 1, to: check_in + 2, rooms: 2) # the 2nd night is now full
    book(rooms: 1)
    expect(response).to have_http_status(:conflict)
    expect(json.dig("error", "code")).to eq("sold_out")
    expect(reserved_per_night).to eq([ 0, 2 ]) # night 1 was taken, then rolled back
  end

  it "refuses dates that aren't on sale yet" do
    book(from: Date.current + 59, to: Date.current + 61)
    expect(json.dig("error", "code")).to eq("sold_out")
  end

  it "is idempotent: a retried request returns the same reservation" do
    2.times { book(key: "click-1") }
    expect(response).to have_http_status(:ok)
    expect(Reservation.count).to eq(1)
    expect(reserved_per_night).to eq([ 1, 1 ])

    book(key: "click-1", rooms: 2)
    expect(json.dig("error", "code")).to eq("idempotency_key_reused")
  end

  it "validates the stay" do
    book(from: check_in, to: check_in)
    expect(response).to have_http_status(:unprocessable_content)
    book(from: Date.current - 1, to: Date.current + 1)
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "confirms (idempotently) and cancels, giving the rooms back" do
    book
    id = json["id"]
    2.times { post "/v1/reservations/#{id}/confirm" }
    expect(json).to include("status" => "confirmed", "expires_at" => nil)

    post "/v1/reservations/#{id}/cancel"
    expect(json["status"]).to eq("cancelled")
    expect(reserved_per_night).to eq([ 0, 0 ])
  end

  it "expires unpaid holds and puts the rooms back on sale" do
    book
    id = json["id"]
    travel Reservation::HOLD_FOR + 1.second do
      ExpireReservationsJob.perform_now
      expect(Reservation.find(id).status).to eq("expired")
      expect(reserved_per_night).to eq([ 0, 0 ])

      post "/v1/reservations/#{id}/confirm" # payment arrived too late
      expect(json.dig("error", "code")).to eq("reservation_expired")
    end
  end

  it "won't confirm a hold that ran out, even before the job notices" do
    book
    travel Reservation::HOLD_FOR + 1.second do
      post "/v1/reservations/#{json["id"]}/confirm"
      expect(json.dig("error", "code")).to eq("reservation_expired")
      expect(reserved_per_night).to eq([ 0, 0 ])
    end
  end

  describe "concurrency" do
    # Real threads, real commits: transactional tests would hide the race.
    self.use_transactional_tests = false
    after { [ Reservation, RoomInventory, RoomType, Hotel ].each(&:delete_all) }

    it "never overbooks: 4 guests race for the last room, exactly 1 wins" do
      last_room = hotel.room_types.create!(name: "Suite", capacity: 4, price_per_night: 2_000_000, total_rooms: 1)
      RoomInventory.open!(last_room, from: Date.current, to: Date.current + 30)

      results = Array.new(4) do |i|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            Reservations::Create.call(idempotency_key: "race-#{i}", room_type_id: last_room.id, check_in:, check_out:,
                                      rooms: 1, guest_name: "Guest #{i}", guest_email: "g#{i}@example.com")
            :booked
          rescue ApplicationController::ApiError => e
            e.code
          end
        end
      end.map(&:value)

      expect(results.tally).to eq(:booked => 1, "sold_out" => 3)
      expect(last_room.inventories.where(date: check_in...check_out).pluck(:reserved)).to eq([ 1, 1 ])
    end

    it "gives both halves of a double click the same booking, also for the last room" do
      suite = hotel.room_types.create!(name: "Suite", capacity: 4, price_per_night: 2_000_000, total_rooms: 1)
      RoomInventory.open!(suite, from: Date.current, to: Date.current + 30)
      allow(RoomInventory).to receive(:take!).and_wrap_original do |original, *args|
        sleep 0.1 # both have looked for the key by now, and found nothing
        original.call(*args)
      end

      results = Array.new(2) do
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            Reservations::Create.call(idempotency_key: "double click", room_type_id: suite.id, check_in:, check_out:,
                                      rooms: 1, guest_name: "Ana", guest_email: "a@example.com").first.id
          rescue ApplicationController::ApiError => e
            e.code
          end
        end
      end.map(&:value)
      expect(results.uniq).to eq([ Reservation.sole.id ])
    end

    it "lets many guests book the same long stay at once, without a deadlock" do
      # A small table is read in the order its rows lie on disk, and every update
      # moves a row. So two bookings of the same week could take the nights in a
      # different order, each holding a night the other one wants.
      popular = hotel.room_types.create!(name: "Twin", capacity: 2, price_per_night: 700_000, total_rooms: 1000)
      RoomInventory.open!(popular, from: Date.current, to: Date.current + 30)
      # As autovacuum would: with real statistics, Postgres reads the nights in
      # the order they lie on disk (a seq or bitmap scan), not by date.
      RoomInventory.connection.execute("ANALYZE room_inventories")
      allow(RoomInventory).to receive(:take!).and_wrap_original do |original, *args|
        original.call(*args).tap { sleep 0.01 } # others queue up behind the nights we hold
      end

      errors = Array.new(4) do |i|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            Array.new(40) do |n|
              Reservations::Create.call(idempotency_key: "week-#{i}-#{n}", room_type_id: popular.id, check_in:,
                                        check_out: check_in + 7, rooms: 1, guest_name: "Guest", guest_email: "g@example.com")
              nil
            rescue ActiveRecord::Deadlocked => e
              e.class.name
            end.compact
          end
        end
      end.flat_map(&:value)

      expect(errors).to be_empty
      expect(popular.inventories.where(date: check_in...check_in + 7).distinct.pluck(:reserved)).to eq([ 160 ])
    end

    it "can expire holds while somebody books the same nights, without a deadlock" do
      RoomInventory.open!(deluxe, from: Date.current, to: Date.current + 60)
      book = lambda do |key, from, to|
        Reservations::Create.call(idempotency_key: key, room_type_id: deluxe.id, check_in: from, check_out: to,
                                  rooms: 1, guest_name: "Ana", guest_email: "a@example.com").first
      end
      # The later nights expire first, so the job goes through the nights in the opposite order of a booking.
      book.call("late nights", check_in + 2, check_in + 4).update!(expires_at: 2.minutes.ago)
      book.call("early nights", check_in, check_in + 2).update!(expires_at: 1.minute.ago)

      allow(Reservations::Lifecycle).to receive(:expire_now).and_wrap_original do |original, reservation|
        original.call(reservation)
        sleep 0.3 # long enough for the booking to start
      end
      job = Thread.new { ActiveRecord::Base.connection_pool.with_connection { ExpireReservationsJob.new.perform } }
      sleep 0.15
      expect(book.call("all four", check_in, check_in + 4).status).to eq("pending")
      job.join
      expect(deluxe.inventories.where(date: check_in...check_in + 4).order(:date).pluck(:reserved)).to eq([ 1, 1, 1, 1 ])
    end
  end

  describe "browsing" do
    it "lists hotels by city with their room types" do
      deluxe
      get "/v1/hotels", params: { city: "Jakarta" }
      expect(json["hotels"].first["room_types"].first).to include("name" => "Deluxe", "price_per_night" => 900_000)
    end

    it "prices the whole stay and reports the tightest night" do
      book(from: check_in + 1, to: check_in + 2) # 1 of 2 rooms gone on night 2
      expect(availability(rooms: 1)).to include("rooms_left" => 1, "available" => true, "total_price" => 1_800_000)
      expect(availability(rooms: 2)).to include("available" => false)
    end
  end
end
