require "net/http"

namespace :demo do
  desc "Send through the running API while providers break (needs bin/rails server and bin/jobs)"
  task run: :environment do
    abort "development only" unless Rails.env.development?
    base = URI(ENV.fetch("API_URL", "http://localhost:8106"))
    headers = { "Authorization" => "Bearer dev-key-shop", "Content-Type" => "application/json" }
    call = lambda do |verb, path, body = nil, extra = {}|
      response = Net::HTTP.start(base.host, base.port) { |http| http.send_request(verb, path, body&.to_json, headers.merge(extra)) }
      abort "#{verb} #{path}: #{response.code} #{response.body}" unless response.is_a?(Net::HTTPSuccess)
      JSON.parse(response.body)
    end
    # Polls until every delivery is finished, and says how long it took.
    wait_for = lambda do |id|
      started = Time.current
      loop do
        deliveries = call.("GET", "/v1/notifications/#{id}")["deliveries"]
        done = deliveries.none? { |delivery| %w[pending queued sending].include?(delivery["status"]) }
        if done || Time.current - started > 90
          puts "   #{deliveries.map { |d| "#{d["channel"]}: #{d["status"]}#{" (#{d["reason"]})" if d["reason"]}, #{d["failures"]} failures" }.join("; ")} after #{(Time.current - started).round(1)}s"
          break
        end
        sleep 0.2
      end
    end
    user_id = User.first.id
    code = ->(key) { call.("POST", "/v1/notifications", { user_id:, template: "login_code", data: { code: "123456" } }, { "Idempotency-Key" => key }) }
    run = SecureRandom.hex(4)

    begin
      puts "1. A login code, requested twice with the same Idempotency-Key"
      first, second = Array.new(2) { code.("#{run}-1") }
      puts "   same notification: #{first["id"] == second["id"]}"
      wait_for.(first["id"])

      puts "2. The SMS provider accepts messages but never answers"
      Providers.fake("textly", "timeout")
      id = code.("#{run}-2")["id"]
      sleep 3
      Providers.fake("textly", nil)
      wait_for.(id)
      delivery = Notification.find(id).deliveries.first
      puts "   SMS received by the user: #{FakeProviderMessage.where(idempotency_key: delivery.id).count}"

      puts "3. A campaign to #{User.count} people, and a login code in the middle of it"
      campaign = call.("POST", "/v1/campaigns", { template: "weekend_sale", data: { discount: "20%" } })
      sleep 8
      wait_for.(code.("#{run}-3")["id"])
      8.times do
        progress = call.("GET", "/v1/campaigns/#{campaign["id"]}")
        puts "   campaign: #{progress["recipients"]} recipients, #{progress["deliveries"]}"
        break if progress["deliveries"].keys.intersect?(%w[pending queued sending]) == false

        sleep 5
      end
    ensure
      Providers.fake("textly", nil)
    end
  end
end
