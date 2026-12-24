require "rails_helper"

RSpec.describe Royalties do
  let(:november) { Date.new(2026, 11, 1) }
  let(:in_november) { Time.utc(2026, 11, 10, 9) }

  def settle(month = november) = Royalties.settle(month)
  def line(statement, name) = statement.lines.joins(:rights_holder).find_by(rights_holders: { name: })

  it "pays a play of 30 seconds and not one of 29.999" do
    song = track
    played(song, at: in_november, ms: 30_000)
    played(song, at: in_november + 1.hour, ms: 29_999)

    statement = settle
    expect(statement.streams).to eq(1)
    expect(statement.not_counted).to eq("too_short" => 1)
  end

  it "splits 70% of what subscribers paid by streams, exactly to the rupiah" do
    a = track("A", artist_name: "Artist A", holder_name: "Label A")
    b = track("B", artist_name: "Artist B", holder_name: "Label B")
    c = track("C", artist_name: "Artist C", holder_name: "Label C")
    played(a, at: in_november)
    played(b, at: in_november + 1.day)
    played(c, at: in_november + 2.days)

    statement = settle
    pool = (1 * 54_990 * 7 / 10r).floor
    expect(statement.pool_idr).to eq(pool)
    amounts = statement.lines.pluck(:amount_idr)
    # 38,493 / 3 = 12,831: equal shares split evenly; the sum is the pool whatever the shares.
    expect(amounts.sum).to eq(pool)
    expect(amounts.max - amounts.min).to be <= 1
  end

  it "gives the rupiah lost in rounding to the largest remainders" do
    parts = Royalties.apportion(100, { 1 => Rational(1), 2 => Rational(1), 3 => Rational(1) })
    expect(parts).to eq(1 => 34, 2 => 33, 3 => 33)

    parts = Royalties.apportion(10, { 1 => Rational(1), 2 => Rational(2), 3 => Rational(3) })
    # Exact: 1.67, 3.33, 5.0 → floors 1, 3, 5 (9), the extra rupiah goes to 1.67.
    expect(parts).to eq(1 => 2, 2 => 3, 3 => 5)
    expect(parts.values.sum).to eq(10)
  end

  it "counts at most 10 repeats of one track by one listener in one day" do
    song = track
    played(song, at: in_november, times: 25)
    played(song, at: in_november + 1.day, times: 3)

    statement = settle
    expect(statement.streams).to eq(13)
    expect(statement.not_counted).to eq("over_daily_repeats" => 15)
  end

  it "doesn't let short plays use up the repeats of a day" do
    song = track
    played(song, at: in_november, ms: 5_000, reason: "skipped", times: 12)
    played(song, at: in_november + 1.hour, times: 10)

    expect(settle.streams).to eq(10)
  end

  it "pays nothing for a listener's machine-like day, and the rest of their month normally" do
    song = track
    farm = track("Loop", artist_name: "Farm", holder_name: "Farm Records", duration_ms: 31_000)
    played(farm, by: "Bot", at: in_november.beginning_of_day, ms: 31_000, times: 1_001, every: 32.seconds)
    played(song, by: "Bot", at: in_november + 2.days)
    played(song, by: "Ana", at: in_november)

    statement = settle
    expect(statement.not_counted).to eq("machine_like_day" => 1_001)
    expect(statement.streams).to eq(2)
    expect(line(statement, "Farm Records")).to be_nil
  end

  it "pays a play that arrives after its month was settled in the next statement, once" do
    song = track
    played(song, at: in_november)
    november_statement = settle

    played(song, by: "Budi", at: in_november + 1.day) # offline in November, sent in December
    played(song, at: Time.utc(2026, 12, 3))
    travel_to Time.utc(2027, 1, 2)
    december = settle(Date.new(2026, 12, 1))

    expect(november_statement.reload.streams).to eq(1)
    expect(december.streams).to eq(2)
    expect(december.late_streams).to eq(1)
    expect(Play.where(statement_id: nil)).to be_empty
  end

  it "counts a late play against the repeats its day already used" do
    song = track
    played(song, at: in_november, times: 10)
    settle
    played(song, at: in_november + 2.hours) # the 11th of that day, arriving late

    travel_to Time.utc(2027, 1, 2)
    december = settle(Date.new(2026, 12, 1))
    expect(december.streams).to eq(0)
    expect(december.not_counted).to eq("over_daily_repeats" => 1)
  end

  it "leaves plays after the month for the next statement" do
    song = track
    played(song, at: Time.utc(2026, 11, 30, 23, 59))
    played(song, at: Time.utc(2026, 12, 1, 0, 0))

    expect(settle.streams).to eq(1)
    expect(Play.where(statement_id: nil).count).to eq(1)
  end

  it "settles a month once, also when two settlements start together" do
    played(track, at: in_november)

    results = race(3) { settle }
    expect(results.map(&:id).uniq.size).to eq(1)
    expect(Statement.count).to eq(1)
    expect(StatementLine.count).to eq(1)
  end

  it "refuses a month that hasn't ended" do
    expect { settle(Date.new(2026, 12, 1)) }.to raise_error(AppError) { |e| expect(e.code).to eq("month_not_over") }
    expect(Statement.count).to eq(0)
  end

  it "refuses a month before the last statement" do
    travel_to Time.utc(2027, 1, 2)
    settle(Date.new(2026, 12, 1))

    expect { settle }.to raise_error(AppError) { |e| expect(e.code).to eq("out_of_order") }
  end

  it "shows what a user-centric split would pay, with the same total" do
    pop = track("Hit", artist_name: "Pop Star", holder_name: "Big Label")
    niche = track("Deep cut", artist_name: "Jazz Trio", holder_name: "Small Label")
    # Ana streams a hit all day; Budi plays one jazz track. Both pay the same.
    10.times { |day| played(pop, by: "Ana", at: in_november + day.days, times: 9) }
    played(niche, by: "Budi", at: in_november)

    statement = settle
    big = line(statement, "Big Label")
    small = line(statement, "Small Label")
    pool = statement.pool_idr

    expect(big.amount_idr + small.amount_idr).to eq(pool)
    expect(big.user_centric_idr + small.user_centric_idr).to eq(pool)
    # Pro-rata: 90 streams of 91. User-centric: half each, Budi's money follows Budi.
    expect(small.amount_idr).to eq((pool / 91.0).round)
    expect(small.user_centric_idr).to eq(pool / 2)
  end

  it "settles an empty month" do
    user
    statement = settle

    expect(statement.streams).to eq(0)
    expect(statement.lines).to be_empty
    expect(statement.pool_idr).to eq(38_493)
  end
end
