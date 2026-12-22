module ApiHelpers
  def json = JSON.parse(response.body)
  def failure = [ response.status, json.dig("error", "code") ]
  def auth(user) = { "Authorization" => "Bearer #{user.token}" }
  def api_get(path, as: ana) = get(path, headers: auth(as))
  def api_post(path, params = {}, as: ana) = post(path, params:, headers: auth(as), as: :json)
  def api_put(path, params = {}, as: ana) = put(path, params:, headers: auth(as), as: :json)

  def user(handle) = User.find_or_create_by!(handle:)
  def ana = user("ana")
  def budi = user("budi")
  def document = @document ||= Document.create!(owner: ana, title: "Notes")
  def share(with, role) = Share.create!(document:, user: with, role:)

  # Each tab numbers its own changes.
  def tab = { client_id: SecureRandom.uuid, seq: 1 }
  def submit(ops, base: document.reload.revision, **options) = SubmitOperation.call(document:, user: ana, base_revision: base, ops:, **tab, **options)

  # A random change that fits the text. Emoji and accents included.
  def random_ops(text, random)
    ops, left = [], text.length
    while left.positive?
      size = random.rand(1..left)
      case random.rand(3)
      when 0 then ops << size && left -= size
      when 1 then ops << -size && left -= size
      else ops << [ "a", "hello", "🥚", "é", "👩‍🍳" ].sample(random:)
      end
    end
    Ot.build(ops + [ [ "", "end" ].sample(random:) ])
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
