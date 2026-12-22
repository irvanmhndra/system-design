require "sidekiq/test_api"

# Jobs go to an in-memory array instead of Redis. run_jobs runs them.
Sidekiq::Testing.fake!

module ApiHelpers
  def json = JSON.parse(response.body)

  def token_for(user, exp: 15.minutes.from_now, secret: Rails.configuration.x.jwt_secret, iss: Rails.configuration.x.jwt_issuer)
    JWT.encode({ sub: user.id, iss:, exp: exp.to_i }, secret, "HS256")
  end

  def auth(user) = { "Authorization" => "Bearer #{token_for(user)}" }

  def api_get(path, user, params: {}) = get(path, params:, headers: auth(user))
  def api_post(path, user, params: {}) = post(path, params:, headers: auth(user), as: :json)
  def api_patch(path, user, params: {}) = patch(path, params:, headers: auth(user), as: :json)

  def error_code = json.dig("error", "code")

  # Runs every queued job, including the ones those jobs queue (the relay
  # queues fan-outs), until nothing is left.
  def run_jobs = Sidekiq::Job.drain_all

  def queued_jobs = Sidekiq::Job.jobs.size

  # A small world: Acme with an ENG project, and Globex as the other tenant.
  def acme = @acme ||= Organization.create!(name: "Acme")
  def ana = @ana ||= acme.users.create!(handle: "ana", name: "Ana")
  def budi = @budi ||= acme.users.create!(handle: "budi", name: "Budi").tap { |u| eng.project_members.create!(user: u, role: "member") }
  def viewer = @viewer ||= acme.users.create!(handle: "vera", name: "Vera").tap { |u| eng.project_members.create!(user: u, role: "viewer") }
  def outsider = @outsider ||= acme.users.create!(handle: "omar", name: "Omar") # same organization, not in the project
  def eng = @eng ||= Projects::Create.call(creator: ana, key: "ENG", name: "Engineering")

  def globex = @globex ||= Organization.create!(name: "Globex")
  def eko = @eko ||= globex.users.create!(handle: "eko", name: "Eko")
  def sec = @sec ||= Projects::Create.call(creator: eko, key: "SEC", name: "Security")

  def new_issue(project = eng, actor = ana, **attrs)
    Issues::Create.call(project:, actor:, title: "An issue", **attrs)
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

RSpec.configure do |c|
  c.include ApiHelpers
  c.before { Sidekiq::Job.clear_all }
end
