module ApiHelpers
  def json = JSON.parse(response.body)
  def error_code = json.dig("error", "code")
  def failure = [ response.status, error_code ]

  def auth(user)
    now = Time.now.to_i
    token = JWT.encode({ sub: user.id, iss: Rails.configuration.x.jwt_issuer, iat: now, exp: now + 36_000 }, Rails.configuration.x.jwt_secret, "HS256")
    { "Authorization" => "Bearer #{token}" }
  end

  def api_get(path, as: ana) = get(path, headers: auth(as))
  def api_post(path, params = {}, as: ana) = post(path, params:, headers: auth(as), as: :json)
  def api_delete(path, as: ana) = delete(path, headers: auth(as))

  def user(handle) = User.find_or_create_by!(handle:)
  def ana = user("ana")
  def budi = user("budi")

  # Section A: 2 rows of 5.
  def event
    @event ||= Event.create!(name: "Jazz", on_sale_at: 1.hour.ago, shoppers: 50).tap do |event|
      Seat.insert_all!([ 1, 2 ].product((1..5).to_a).map { |row, number| { event_id: event.id, section: "A", row:, number:, price_cents: 1000 } })
    end
  end

  def seats = event.seats.order(:row, :number).to_a
  def hold(*seats, as: ana) = HoldSeats.exact(event:, user: as, seat_ids: seats.map(&:id))
  def pay(order, card: "tok_visa") = PayOrder.call(order, card:)
  def run_out(order) = expire_at(order, 1.second.ago)

  # The database's clock decides, and travel_to doesn't move that one.
  def expire_at(order, time)
    order.update_columns(expires_at: time)
    Seat.where(order_id: order.id).where.not(held_until: nil).update_all(held_until: time)
  end

  # Runs the block in N threads released at the same moment, each with its own
  # connection, and returns each thread's result (or the error it raised).
  def race(count)
    ready = Queue.new
    go = Queue.new
    threads = Array.new(count) do |index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          go.pop
          begin
            yield index
          rescue StandardError => e
            e
          end
        end
      end
    end
    count.times { ready.pop }
    count.times { go << true }
    threads.map(&:value)
  end
end

RSpec.configure { |c| c.include ApiHelpers }
