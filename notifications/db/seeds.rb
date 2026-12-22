# Demo data: bin/rails db:seed. Safe to run twice.
if Rails.env.development?
  Client.find_or_create_by!(api_key_digest: Client.digest("dev-key-shop")) { |client| client.name = "shop" }
end

[
  { key: "login_code", category: "security", priority: "critical", channels: %w[sms], ttl_seconds: 300,
    subject: "Your code", body: "{{code}} is your login code. It works for 5 minutes." },
  { key: "order_shipped", category: "transactional", priority: "default", channels: %w[email push],
    subject: "Order {{order}} is on its way", body: "Hi {{name}}, order {{order}} has shipped." },
  { key: "weekend_sale", category: "marketing", priority: "bulk", channels: %w[email],
    subject: "{{discount}} off this weekend", body: "Everything is {{discount}} off until Sunday." }
].each { |attributes| Template.find_or_create_by!(key: attributes[:key]) { |template| template.assign_attributes(attributes) } }

if User.none?
  User.insert_all!((1..2500).map do |n|
    { name: "User #{n}", email: "user#{n}@example.com", phone: "+62800#{n}", push_token: (n.odd? ? "device-#{n}" : nil),
      quiet_from: nil, quiet_to: nil }
  end)
end
puts "Seeded. Start bin/jobs, then try: bin/rails demo:run"
