require "sidekiq/test_api"

# Jobs go to an in-memory array instead of Redis. run_jobs runs them.
Sidekiq::Testing.fake!

module ApiHelpers
  def json = JSON.parse(response.body)
  def error_code = json.dig("error", "code")
  def run_jobs = Sidekiq::Job.drain_all

  # What the cron does every 5 seconds, then the workers.
  def tick
    DispatchJob.new.perform
    run_jobs
  end

  def shop = @shop ||= Client.create!(name: "shop", api_key_digest: Client.digest("key-shop"))
  def auth(key = nil) = { "Authorization" => "Bearer #{key || (shop && "key-shop")}" }
  def api_get(path, **) = get(path, headers: auth(**))
  def api_post(path, params = {}, headers: {}) = post(path, params:, headers: auth.merge(headers), as: :json)
  def api_put(path, params = {}) = put(path, params:, headers: auth, as: :json)

  def ana = @ana ||= User.create!(name: "Ana", email: "ana@example.com", phone: "+62811", push_token: "ana-phone")

  def template(key, **attributes)
    Template.find_or_create_by!(key:) do |t|
      t.assign_attributes({ category: "transactional", priority: "default", channels: %w[email], subject: "Hi", body: "Hello" }.merge(attributes))
    end
  end

  def login_code = template("login_code", category: "security", priority: "critical", channels: %w[sms], ttl_seconds: 300, body: "{{code}}")
  def shipped = template("shipped", channels: %w[email push], subject: "Order {{order}}", body: "Order {{order}} shipped")
  def sale = template("sale", category: "marketing", priority: "bulk")

  # Accepts a notification and returns its first delivery.
  def notify(template, user: ana, **options)
    notification, = AcceptNotification.call(client: shop, user_id: user.id, template_key: template.key, **options)
    notification.deliveries.first
  end

  def messages = FakeProviderMessage.order(:id)
  def break_provider(name, mode) = Providers.fake(name, mode)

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

RSpec.configure do |c|
  c.include ApiHelpers
  c.before { Sidekiq::Job.clear_all }
end
