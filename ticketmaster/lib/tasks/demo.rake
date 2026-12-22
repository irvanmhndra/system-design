require "net/http"

namespace :demo do
  def demo_token(user)
    abort "development only" if Rails.env.production?

    now = Time.now.to_i
    JWT.encode({ sub: user.id, iss: Rails.configuration.x.jwt_issuer, iat: now, exp: now + 3600 }, Rails.configuration.x.jwt_secret, "HS256")
  end

  desc "Print a 1-hour access token for a demo user, e.g. bin/rails 'demo:token[ana]'"
  task(:token, [ :handle ] => :environment) { |_, args| puts demo_token(User.find_by!(handle: args[:handle])) }

  desc "300 people want 100 seats, through the running server"
  task on_sale: :environment do
    people, base = 300, URI(ENV.fetch("API_URL", "http://localhost:8107"))
    run = SecureRandom.hex(3)
    event = Event.create!(name: "On sale #{run}", on_sale_at: Time.current, max_per_user: 2, shoppers: 20)
    Seat.insert_all!((1..10).to_a.product((1..10).to_a).map { |row, number| { event_id: event.id, section: "A", row:, number:, price_cents: 500_000 } })
    User.insert_all!((1..people).map { |n| { handle: "fan-#{run}-#{n}" } })
    tokens = User.where("handle LIKE ?", "fan-#{run}-%").map { |user| demo_token(user) }
    log = Queue.new
    puts "#{people} people, #{event.seats.count} seats, #{event.shoppers} may shop at a time"

    buy = lambda do |token|
      Net::HTTP.start(base.host, base.port, read_timeout: 60) do |http|
        call = lambda do |verb, path, body = nil|
          response = http.send_request(verb, path, body&.to_json, "Authorization" => "Bearer #{token}", "Content-Type" => "application/json")
          log << [ :http, response.code ]
          response.body.present? ? JSON.parse(response.body) : {}
        end
        answer = call.("POST", "/v1/events/#{event.id}/queue")
        until answer["status"] == "inside"
          sleep 0.5 # a real client waits ask_again_in seconds
          answer = call.("GET", "/v1/events/#{event.id}/queue")
        end
        order = call.("POST", "/v1/events/#{event.id}/orders", { section: "A", quantity: rand(1..2) })
        if order["error"]
          WaitingRoom.leave(event.id, JWT.decode(token, nil, false).first["sub"]) # gives up, closes the tab
          next log << [ :result, order["error"]["code"] ]
        end
        paid = call.("POST", "/v1/orders/#{order["id"]}/pay", { card: %w[tok_visa tok_visa tok_visa tok_timeout].sample })
        log << [ :result, paid["status"] || paid["error"]["code"] ]
      end
    end
    started = Time.current
    tokens.map { |token| Thread.new { buy.(token) } }.each(&:join)

    entries = Array.new(log.size) { log.pop }
    puts "#{entries.count { |kind, _| kind == :http }} requests in #{(Time.current - started).round(1)}s, by status: #{entries.filter_map { |kind, value| value if kind == :http }.tally}"
    puts "What people got: #{entries.filter_map { |kind, value| value if kind == :result }.tally}"

    puts "Asking the payment company about the payments that never got an answer"
    Order.where(event:, status: "paying").update_all(updated_at: 2.minutes.ago) # instead of waiting a minute
    SettlePaymentsJob.new.perform
    paid = Order.where(event:, status: "paid")
    sold = event.seats.where(status: "sold")
    charged = FakeCharge.where(idempotency_key: paid.map(&:payment_key), status: "succeeded").sum(:amount_cents)
    puts "Sold #{sold.count} seats, #{paid.sum(:quantity)} tickets in #{paid.count} orders, charged #{charged == sold.sum(:price_cents) ? "exactly right" : "WRONG"}"
    abort "OVERSOLD" unless sold.count == paid.sum(:quantity)
  end
end
