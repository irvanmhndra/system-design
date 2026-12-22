# Demo data: bin/rails db:seed. Safe to run twice.
abort "development only" if Rails.env.production?

%w[ana budi citra].each { |handle| User.find_or_create_by!(handle:) }
if Event.none?
  event = Event.create!(name: "Java Jazz 2027", on_sale_at: Time.current, shoppers: 100)
  Seat.insert_all!([ [ "A", 1_500_000 ], [ "B", 750_000 ] ].flat_map do |section, price_cents|
    (1..20).to_a.product((1..25).to_a).map { |row, number| { event_id: event.id, section:, row:, number:, price_cents: } }
  end)
end
puts "Seeded. Try: bin/rails demo:on_sale"
