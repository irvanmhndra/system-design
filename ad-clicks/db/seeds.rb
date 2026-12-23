# An advertiser to try the API with. Prints its key once: bin/rails db:seed
unless Advertiser.exists?(name: "Acme")
  Checkpoint.ensure_all!
  advertiser, key = Advertiser.create_with_key!(name: "Acme")
  5.times { |i| advertiser.ads.create!(name: "Acme ad #{i + 1}") }
  puts "Acme's API key: #{key}"
end
