# Demo services (prints their API keys once) + today's partitions. Rerunning
# rotates the keys of existing demo services.
abort "development only" if Rails.env.production?

Partitions.maintain!
puts "Partitions: #{Partitions.existing.sort.map(&:iso8601).join(", ")}"
puts "API keys (store them; only a hash is saved):"
%w[api-gateway orders payments].each do |name|
  key = "lk_demo_#{name.tr("-", "_")}" # fixed in dev so the README examples work
  service = Service.find_or_initialize_by(name:)
  service.update!(api_key_digest: Service.digest(key))
  puts "  #{name.ljust(12)} #{key}"
end
