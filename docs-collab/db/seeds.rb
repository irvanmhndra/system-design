# Demo data: bin/rails db:seed. Safe to run twice.
abort "development only" if Rails.env.production?

ana, budi, citra = %w[ana budi citra].map { |handle| User.find_or_create_by!(handle:) }
if Document.none?
  document = Document.create!(owner: ana, title: "Shopping list")
  Share.create!(document:, user: budi, role: "editor")
  Share.create!(document:, user: citra, role: "viewer")
  SubmitOperation.call(document:, user: ana, client_id: SecureRandom.uuid, seq: 1, base_revision: 0, ops: [ "Rice\nEggs 🥚\nCoffee\n" ])
end
puts "Seeded. Open http://localhost:8109/?user=ana and http://localhost:8109/?user=budi side by side."
