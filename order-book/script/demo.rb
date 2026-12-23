# Forty traders who never give up, and an exchange that is killed again and again.
# At the end every answer that anybody got must still be true.
#
#   ruby script/demo.rb     uses port 8141
require "bundler/setup"
require "net/http"
require "tmpdir"
require_relative "../lib/exchange"

ROOT = File.expand_path("..", __dir__)
PORT = 8141
DIR = Dir.mktmpdir("exchange")
DATA = File.join(DIR, "data")
LOG = File.join(DIR, "log")
SECONDS = 16
TRADERS = 40
$stdout.sync = true
@failed = false

def now = Exchange.now

def start
  @pid = Process.spawn({ "PORT" => PORT.to_s, "DATA_DIR" => DATA, "THREADS" => "48" }, "bin/exchange", chdir: ROOT, out: [ LOG, "a" ], err: %i[child out])
  limit = now + 15
  until (Net::HTTP.get_response(URI("http://127.0.0.1:#{PORT}/up")).code == "200" rescue false)
    abort "it doesn't start, see #{LOG}" if now > limit
    sleep 0.05
  end
end

def stop(signal)
  Process.kill(signal, @pid)
  Process.wait(@pid)
  @pid = nil
end

def check(text, ok)
  puts "#{ok ? 'ok  ' : 'FAIL'} #{text}"
  @failed = true unless ok
end

class Trader
  attr_reader :answers, :retries, :token, :times

  def initialize(i)
    @random = Random.new(i)
    @answers = {} # client_id => the last order the exchange told us about
    @retries = 0
    @times = []
    @token = call("Post", "/v1/accounts", { name: "trader #{i}" })["token"]
  end

  # Until there is an answer. Orders have a client_id, so that is safe.
  def call(method, path, body = nil)
    loop do
      @http ||= Net::HTTP.start("127.0.0.1", PORT, open_timeout: 1, read_timeout: 6)
      request = Net::HTTP.const_get(method).new(path)
      request["Authorization"] = "Bearer #{@token}" if @token
      request.body = body.to_json if body
      response = @http.request(request)
      raise IOError, response.code if response.code.to_i >= 500

      return JSON.parse(response.body)
    rescue IOError, SystemCallError, Net::OpenTimeout, Net::ReadTimeout, Net::HTTPBadResponse
      @http = nil
      @retries += 1
      sleep 0.05
    end
  end

  def trade
    if @random.rand < 0.3 && (id = @answers.values.select { |order| order["status"] == "open" }.last(20).sample(random: @random)&.fetch("id"))
      result = call("Delete", "/v1/orders/#{id}")
    else
      kind = %w[limit limit limit limit market ioc fok post].sample(random: @random)
      order = { symbol: Exchange::SYMBOLS.sample(random: @random), side: %w[buy sell].sample(random: @random), kind:, quantity: @random.rand(1..20), price: kind == "market" ? nil : 1000 + @random.rand(-15..15), client_id: "c#{@count = @count.to_i + 1}" }
      started = now
      result = call("Post", "/v1/orders", order)
      @times << now - started
      # An impatient one sends it again although there was an answer.
      again = call("Post", "/v1/orders", order) if @random.rand < 0.05 && result["order"]
      raise "two orders from one: #{result} #{again}" if again && again["order"]["id"] != result["order"]["id"]
    end
    @answers[result["order"]["client_id"]] = result["order"] if result["order"]
  end
end

begin
  start
  traders = Array.new(TRADERS) { |i| Trader.new(i) }
  finish = now + SECONDS
  puts "#{TRADERS} traders, #{SECONDS} seconds"
  working = traders.map { |trader| Thread.new { trader.trade while now < finish } }
  [ [ 3, "killed" ], [ 7, "killed, with half a line at the end of the journal" ], [ 11, "a snapshot, then killed" ] ].each do |at, text|
    sleep [ at - (SECONDS - (finish - now)), 0 ].max
    if text.include?("snapshot")
      system({ "DATA_DIR" => DATA }, "bin/snapshot", chdir: ROOT, out: LOG) or raise "no snapshot"
      sleep 0.5
    end
    stop("KILL")
    File.open(File.join(DATA, "journal"), "a") { |file| file.write('1234abcd {"do":"place","acc') } if text.include?("half")
    began = now
    start
    puts "  #{at} s: #{text}; back after #{(now - began).round(2)} s (#{File.readlines(LOG).grep(/ready/).last.strip})"
  end
  working.each(&:join)
  live = traders.map { |trader| trader.call("Get", "/v1/account") }
  stop("TERM")

  whole = Exchange::Snapshot.recover(DATA, use: false)[0]
  quick, _, replayed = Exchange::Snapshot.recover(DATA)
  accounts = whole.accounts.values
  orders = traders.sum { |trader| trader.answers.size }
  times = traders.flat_map(&:times).sort
  puts "#{whole.sequence} commands, #{orders} orders, #{whole.dump['trades']} trades; traders asked again #{traders.sum(&:retries)} times; an answer took #{(times[times.size / 2] * 1000).round(1)} ms (median)"

  check "no money and no shares were made or lost", accounts.sum { |a| a.cash.free + a.cash.held } == accounts.size * Exchange::Engine::CASH &&
    Exchange::SYMBOLS.all? { |s| accounts.sum { |a| a.shares[s].free + a.shares[s].held } == accounts.size * Exchange::Engine::SHARES }
  check "nobody has less than nothing", accounts.all? { |a| [ a.cash, *a.shares.values ].all? { |h| h.free >= 0 && h.held >= 0 } }

  # What a trader was told can only have gone on since: never less filled, never open again.
  placed = {}
  Exchange::Journal.read(File.join(DATA, "journal")) { |command, _| (placed[[ command["account"], command["client_id"] ]] ||= []) << command["sequence"] if command["do"] == "place" }
  wrong = traders.sum do |trader|
    account = whole.accounts[whole.account_id(Digest::SHA256.hexdigest(trader.token))]
    trader.answers.count do |client_id, told|
      order = account.orders[told["id"]]
      next !placed[[ account.id, client_id ]]&.include?(told["id"]) if order.nil? # finished and forgotten, but in the journal

      order.quantity - order.left < told["filled"] || (told["status"] != "open" && order.status != told["status"])
    end
  end
  check "all #{orders} orders that somebody got an answer about are there, and nothing was taken back", wrong.zero?
  check "the running exchange said the same as the journal", live == live.map { |account| whole.show_account(account["id"]) }
  check "#{whole.sequence} commands from the beginning, or a snapshot and #{replayed}: the same state", whole.fingerprint == quick.fingerprint && replayed < whole.sequence
  check "enough happened to mean something", whole.sequence > 5000 && whole.dump["trades"] > 1000
ensure
  if @pid
    Process.kill("KILL", @pid)
    Process.wait(@pid)
  end
  FileUtils.rm_rf(DIR) unless @failed || $!
end
puts "files: #{DIR}" if @failed
exit(@failed ? 1 : 0)
