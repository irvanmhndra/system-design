require "rails_helper"

RSpec.describe Trips do
  def status(trip) = trip.reload.status
  def later(trip, seconds) = Trip.where(id: trip.id).update_all([ "created_at = created_at - make_interval(secs => :s), searching_since = searching_since - make_interval(secs => :s), offer_expires_at = offer_expires_at - make_interval(secs => :s)", { s: seconds } ])
  def refused = raise_error(AppError, /the trip is/)

  it "goes from the search to the end" do
    driver, trip = driver_at(500, 0), trip_at
    expect(Matcher.tick).to eq(1)
    expect(trip.reload).to have_attributes(status: "offered", driver_id: driver.id, pickup_meters: 500)
    expect(near).to eq([]) # has something to do
    described_class.accept(trip.id, driver)
    described_class.start(trip.id, driver)
    described_class.complete(trip.id, driver)
    expect(trip.reload).to have_attributes(status: "completed", ended_at: be_present)
    move(driver, 0, 0)
    expect(near).to eq([ driver.id ])
  end

  it "does nothing twice, and nothing out of order" do
    driver, trip = driver_at(500, 0), trip_at
    expect { described_class.accept(trip.id, driver) }.to raise_error(ActiveRecord::RecordNotFound)
    Matcher.tick
    expect { described_class.start(trip.id, driver) }.to refused
    2.times { described_class.accept(trip.id, driver) }
    expect { described_class.complete(trip.id, driver) }.to refused
    2.times { described_class.start(trip.id, driver) }
    expect { described_class.decline(trip.id, driver) }.to refused
    expect { described_class.cancel(trip.id, trip.rider) }.to refused
    2.times { described_class.complete(trip.id, driver) }
    expect(Offer.count).to eq(1)
  end

  it "asks the next one when somebody declines, doesn't answer, or gives up" do
    drivers, trip = [ 100, 200, 300, 400 ].map { |meters| driver_at(meters, 0) }, trip_at
    Matcher.tick
    described_class.decline(trip.id, drivers[0])
    Matcher.tick
    expect(trip.reload.driver_id).to eq(drivers[1].id)
    later(trip, 11)
    Matcher.tick
    expect(trip.reload.driver_id).to eq(drivers[2].id)
    described_class.accept(trip.id, drivers[2])
    described_class.decline(trip.id, drivers[2])
    drivers.first(3).each { |driver| move(driver, 10, 0) } # all near and free again
    Matcher.tick
    expect(trip.reload.driver_id).to eq(drivers[3].id)
    expect(trip.offers.order(:id).pluck(:outcome)).to eq(%w[declined expired cancelled open])
  end

  it "searches the full time again after a driver gave up late" do
    driver, trip = driver_at(100, 0), trip_at
    Matcher.tick
    described_class.accept(trip.id, driver)
    later(trip, 180) # the driver was on the way for three minutes, then turned round
    described_class.decline(trip.id, driver)
    other = driver_at(200, 0)
    Matcher.tick
    expect(trip.reload).to have_attributes(status: "offered", driver_id: other.id)
  end

  it "takes a late yes when nobody else has it, and not when somebody has" do
    late, trip = driver_at(100, 0), trip_at
    Matcher.tick
    later(trip, 11)
    expect(described_class.accept(trip.id, late).status).to eq("accepted")

    slow, other = driver_at(100, 0), trip_at
    Matcher.tick
    later(other, 11)
    Matcher.tick
    expect { described_class.accept(other.id, slow) }.to raise_error(ActiveRecord::RecordNotFound)
  end

  it "gives up after a while" do
    trip = trip_at
    Matcher.tick
    expect(status(trip)).to eq("searching")
    later(trip, 121)
    Matcher.tick
    expect(trip.reload).to have_attributes(status: "no_driver", ended_at: be_present)
    expect(trip_at(by: trip.rider).id).not_to eq(trip.id)
  end

  it "looks further away the longer somebody waits" do
    driver, trip = driver_at(3500, 0), trip_at
    expect(Matcher.tick).to eq(0)
    later(trip, 10)
    expect(Matcher.tick).to eq(1)
    expect(trip.reload.driver_id).to eq(driver.id)
  end

  it "doesn't leave the same rider out again and again" do
    driver_at(0, 0)
    patient, _new = trip_at(1500, 0), trip_at(100, 0)
    later(patient, 60)
    expect(Matcher.tick).to eq(1)
    expect(patient.reload).to have_attributes(status: "offered", pickup_meters: 1500)
  end

  it "lets a rider cancel until the ride starts, and frees the driver" do
    [ 0, 1, 2 ].each do |steps|
      driver, trip = driver_at(100, 0), trip_at
      Matcher.tick if steps > 0
      described_class.accept(trip.id, driver) if steps > 1
      2.times { described_class.cancel(trip.id, trip.rider) }
      expect(trip.reload).to have_attributes(status: "cancelled", driver_id: steps > 1 ? driver.id : nil)
      expect(Trip.current_for(driver.id)).to be_nil
      Locations.hide(driver.id)
    end
  end

  describe "at the same time" do
    it "makes one trip from many taps" do
      somebody = rider
      results = race(8) { described_class.request(somebody, NearbyHelpers::HERE, NearbyHelpers::HERE) }
      expect(results.map { |trip, _| trip.id }.uniq.size).to eq(1)
      expect(results.count { |_, created| created }).to eq(1)
    end

    it "never gives one driver to two riders" do
      5.times do
        driver = driver_at(100, 0)
        trips = Array.new(6) { trip_at }
        expect(race(6) { |i| described_class.offer(trips[i].id, driver.id, 100) }.count(true)).to eq(1)
        trips.each { |trip| described_class.cancel(trip.id, trip.rider) }
      end
    end

    it "never gives one rider to two drivers" do
      drivers, trip = Array.new(6) { |i| driver_at(100 * i, 0) }, trip_at
      expect(race(6) { |i| described_class.offer(trip.id, drivers[i].id, 100) }.count(true)).to eq(1)
    end

    it "matches everybody once with many matchers" do
      40.times { |i| driver_at(i * 20, 0) }
      trips = Array.new(40) { |i| trip_at(i * 20, 50) }
      race(4) { 3.times { Matcher.tick } }
      expect(trips.map { |trip| status(trip) }.uniq).to eq([ "offered" ])
      expect(Offer.count).to eq(40)
    end

    it "decides between accept, cancel and expiry" do
      10.times do
        driver, trip = driver_at(100, 0), trip_at
        Matcher.tick
        later(trip, 11)
        accepted, cancelled, = race(3) { |i| [ -> { described_class.accept(trip.id, driver) }, -> { described_class.cancel(trip.id, trip.rider) }, -> { described_class.expire_offers } ][i].call }
        expect(cancelled.status).to eq("cancelled") # always possible before the ride
        expect(status(trip)).to eq("cancelled")
        expect(accepted).to be_a(Trip).or be_a(ActiveRecord::RecordNotFound).or be_a(AppError)
        Locations.hide(driver.id)
        check_books_open(trip)
      end
    end

    def check_books_open(trip) = expect(trip.offers.where(outcome: %w[open accepted])).to be_empty
  end

  it "isn't fooled when Redis calls a busy driver free" do
    busy, trip = driver_at(100, 0), trip_at
    Matcher.tick
    move(busy, 100, 0) # as a request that began before the offer would
    other = trip_at
    expect(Matcher.tick).to eq(0)
    expect(near).to eq([]) # and it was put right
    driver_at(900, 0)
    expect(Matcher.tick).to eq(1)
    expect([ status(trip), status(other) ]).to eq(%w[offered offered])
  end
end
