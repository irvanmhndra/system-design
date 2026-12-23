# A busy half minute: hundreds of phones, and everything that can stop, stops.
# Afterwards what the phones remember is compared with the database.
#
#   ruby script/demo.rb     needs redis-server and Postgres; ports 8131, 8132, 8134
require "net/http"
require "json"
require "tmpdir"
require "securerandom"
require "pg"

ROOT = File.expand_path("..", __dir__)
REDIS = 8134
API = [ 8131, 8132 ].freeze
DATABASE = "nearby_demo"
DIR = Dir.mktmpdir("nearby")
SECONDS = 22
DRIVERS = 240
RIDERS = 90
CITY = [ -6.2, 106.82 ].freeze
METER = 1 / 111_195.0
ENVIRONMENT = {
  "RAILS_ENV" => "production", "SECRET_KEY_BASE" => SecureRandom.hex(32), "RAILS_LOG_LEVEL" => "error", "RAILS_MAX_THREADS" => "8",
  "DATABASE_URL" => "postgres://#{ENV.fetch('PGUSER') { require 'etc'; Etc.getpwuid.name }}@127.0.0.1/#{DATABASE}", "REDIS_URL" => "redis://127.0.0.1:#{REDIS}/0",
  "OFFER_SECONDS" => "2", "FRESH_SECONDS" => "4", "TICK_SECONDS" => "0.3", "SEARCH_SECONDS" => "12", "DEMO" => "0"
}.freeze
@pids = {}
@failed = false
$stdout.sync = true

def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

def run(name, env, *command)
  @pids[name] = Process.spawn(env, *command, chdir: ROOT, out: [ File.join(DIR, "#{name}.log"), "a" ], err: [ :child, :out ])
end

def redis_up = run(:redis, {}, "redis-server", "--port", REDIS.to_s, "--bind", "127.0.0.1", "--save", "", "--appendonly", "no", "--dir", DIR)
def matcher_up(name) = run(name, ENVIRONMENT, "bin/matcher")
def api_up(port) = run(port, ENVIRONMENT.merge("PORT" => port.to_s, "PIDFILE" => File.join(DIR, "#{port}.pid")), "bundle", "exec", "puma", "-C", "config/puma.rb")

def stop(name, signal = "TERM")
  pid = @pids.delete(name) or return
  Process.kill("CONT", pid)
  Process.kill(signal, pid)
  Process.wait(pid)
rescue Errno::ESRCH, Errno::ECHILD
  nil
end

def wait_for(port)
  deadline = now + 30
  until (Net::HTTP.get_response(URI("http://127.0.0.1:#{port}/up")).code == "200" rescue false)
    abort "port #{port} doesn't answer, see #{DIR}" if now > deadline
    sleep 0.1
  end
end

def check(text, ok)
  puts "#{ok ? 'ok  ' : 'FAIL'} #{text}"
  @failed = true unless ok
end

# A phone. When a server doesn't answer it tries the other one, again and again:
# every request may be repeated.
class Phone
  attr_reader :retries

  def initialize = (@connections, @retries, @turn = {}, 0, rand(2))

  def call(method, path, body = nil, token: nil)
    20.times do
      port = API[@turn % API.size]
      http = @connections[port] ||= Net::HTTP.start("127.0.0.1", port, open_timeout: 1, read_timeout: 3)
      request = Net::HTTP.const_get(method).new(path, "Content-Type" => "application/json")
      request["Authorization"] = "Bearer #{token}" if token
      request.body = body.to_json if body
      response = http.request(request)
      raise IOError, "503" if response.code == "503"

      return [ response.code.to_i, response.body.to_s.empty? ? nil : JSON.parse(response.body) ]
    rescue IOError, SystemCallError, Net::OpenTimeout, Net::ReadTimeout, Net::HTTPBadResponse
      @connections.delete(port)
      @retries += 1
      @turn += 1
      sleep 0.1
    end
    raise "no server answered"
  end
end

def somewhere = [ CITY[0] + rand(-3000..3000) * METER, CITY[1] + rand(-3000..3000) * METER ]
def towards(at, to, meters)
  far = Math.hypot(at[0] - to[0], at[1] - to[1]) / METER
  far <= meters ? to : at.zip(to).map { |a, b| a + (b - a) * meters / far }
end

@over = false   # no new rides
@closed = false # everybody goes home
@log = Queue.new # what the phones believe
@waits = Queue.new
@rounds = Queue.new # how long a group of phones needed to send their places

def drive(drivers, phone)
  number = 0
  until @closed
    began = now
    drivers.each do |driver|
      number += 1
      _, answer = phone.call("Put", "/v1/driver/location", { lat: driver[:at][0], lng: driver[:at][1], number: }, token: driver[:token])
      trip = answer["trip"]
      if trip.nil?
        driver[:at] = towards(driver[:at], driver[:to], 40)
        driver[:to] = somewhere if driver[:at] == driver[:to]
        next
      end
      id = trip["id"]
      case trip["status"]
      when "offered"
        choice = driver[:choices][id] ||= rand
        next if choice > 0.92 # doesn't look at the phone

        code, = phone.call("Post", "/v1/trips/#{id}/#{choice > 0.85 ? 'decline' : 'accept'}", token: driver[:token])
        @log << [ :accepted, id, driver[:id] ] if code == 200
      when "accepted"
        if driver[:choices][id].to_f < 0.03 # a flat tire
          phone.call("Post", "/v1/trips/#{id}/decline", token: driver[:token])
          next
        end
        target = trip["pickup"].values_at("lat", "lng")
        driver[:at] = towards(driver[:at], target, 500)
        phone.call("Post", "/v1/trips/#{id}/start", token: driver[:token]) if driver[:at] == target
      when "riding"
        target = trip["dropoff"].values_at("lat", "lng")
        driver[:at] = towards(driver[:at], target, 900)
        next unless driver[:at] == target

        code, = phone.call("Post", "/v1/trips/#{id}/complete", token: driver[:token])
        @log << [ :completed, id, driver[:id] ] if code == 200
      end
    end
    @rounds << now - began
    sleep [ 0.6 - (now - began), 0 ].max
  end
end

def ride(riders, phone)
  until riders.empty?
    riders.reject! do |rider|
      if rider[:trip].nil?
        next true if @over
        next if now < rider[:next]

        body = { pickup: %i[lat lng].zip(somewhere).to_h, dropoff: %i[lat lng].zip(somewhere).to_h }
        # An impatient thumb: twice, at the same moment.
        answers = rand < 0.2 ? Array.new(2) { Thread.new { Phone.new.call("Post", "/v1/trips", body, token: rider[:token]) } }.map(&:value) : [ phone.call("Post", "/v1/trips", body, token: rider[:token]) ]
        @log << [ :two_trips, answers ] if answers.map { |_, trip| trip["id"] }.uniq.size > 1
        rider.merge!(trip: answers[0][1]["id"], since: now, met: false, cancels: rand < 0.1 && now + rand)
        next
      end
      _, trip = phone.call("Get", "/v1/trips/#{rider[:trip]}", token: rider[:token])
      if %w[completed cancelled no_driver].include?(trip["status"])
        rider.merge!(trip: nil, next: now + rand)
      elsif rider[:cancels] && now > rider[:cancels]
        rider[:cancels] = false
        phone.call("Post", "/v1/trips/#{rider[:trip]}/cancel", token: rider[:token])
      elsif !rider[:met] && trip["driver"]
        rider[:met] = true
        @waits << now - rider[:since]
      end
      false
    end
    sleep 0.2
  end
end

admin = PG.connect(host: "127.0.0.1", dbname: "postgres")
begin
  admin.exec("DROP DATABASE IF EXISTS #{DATABASE} WITH (FORCE)")
  system(ENVIRONMENT.merge("DISABLE_DATABASE_ENVIRONMENT_CHECK" => "1"), "bin/rails", "db:create", "db:schema:load", chdir: ROOT, out: File.join(DIR, "setup.log"), err: %i[child out]) or abort "setup failed, see #{DIR}"
  redis_up
  API.each { |port| api_up(port) }
  matcher_up(:matcher_a)
  matcher_up(:matcher_b)
  API.each { |port| wait_for(port) }

  join = lambda do |role, count|
    Array.new(8) { |i| Thread.new { phone = Phone.new; Array.new(count / 8 + (i < count % 8 ? 1 : 0)) { phone.call("Post", "/v1/#{role}s", { name: role })[1] } } }.flat_map(&:value)
  end
  drivers = join.call("driver", DRIVERS).map { |who| { id: who["id"], token: who["token"], at: somewhere, to: somewhere, choices: {} } }
  riders = join.call("rider", RIDERS).map { |who| { token: who["token"], trip: nil, next: now + rand * 2 } }
  phones = []
  phone = -> { Phone.new.tap { |made| phones << made } }
  driving = drivers.each_slice(20).map { |group| mine = phone.call; Thread.new { drive(group, mine) } }
  riding = riders.each_slice(15).map { |group| mine = phone.call; Thread.new { ride(group, mine) } }
  puts "#{DRIVERS} drivers and #{RIDERS} riders, 2 API processes, 2 matchers, #{SECONDS} seconds"

  began = now
  [ [ 4, "a matcher is killed", -> { stop(:matcher_a, "KILL"); matcher_up(:matcher_a) } ],
    [ 7, "a matcher freezes for 4 seconds", -> { Process.kill("STOP", @pids[:matcher_b]) } ],
    [ 11, "Redis is killed; 2 seconds later there is a new, empty one", -> { Process.kill("CONT", @pids[:matcher_b]); stop(:redis, "KILL") } ],
    [ 13, nil, -> { redis_up } ],
    [ 16, "an API process is killed", -> { stop(API[0], "KILL"); api_up(API[0]) } ] ].each do |at, text, action|
    sleep [ at - (now - began), 0 ].max
    puts "  #{at} s: #{text}" if text
    action.call
  end
  sleep [ SECONDS - (now - began), 0 ].max
  @over = true
  late = now + 25
  sleep 0.2 while riding.any?(&:alive?) && now < late
  check "every rider's last trip came to an end", riding.none?(&:alive?)
  @closed = true
  driving.each { |thread| thread.join(5) }

  database = PG.connect(ENVIRONMENT["DATABASE_URL"])
  count = ->(sql) { database.exec(sql).getvalue(0, 0).to_i }
  statuses = database.exec("SELECT status, count(*) FROM trips GROUP BY 1 ORDER BY 2 DESC").values.to_h
  waits = Array.new(@waits.size) { @waits.pop }.sort
  puts "#{statuses.map { |status, number| "#{number} #{status}" }.join(', ')}; #{count.("SELECT count(*) FROM offers")} offers; phones tried again #{phones.sum(&:retries)} times"
  puts "a driver said yes after #{waits[waits.size / 2].round(1)} s (median), #{waits[(waits.size * 0.95).floor].round(1)} s (95%)"

  slowest = Array.new(@rounds.size) { @rounds.pop }.max
  puts "phones sent their places within #{slowest.round(1)} s#{' - too late, this computer is busy: drivers count as gone and riders wait' if slowest > 3}"

  check "enough happened to mean something", statuses["completed"].to_i > 50
  overlap = lambda do |who, from|
    count.("SELECT count(*) FROM trips a JOIN trips b ON a.#{who} = b.#{who} AND a.id < b.id AND a.#{from} < b.ended_at AND b.#{from} < a.ended_at WHERE a.#{from} IS NOT NULL AND b.#{from} IS NOT NULL")
  end
  check "no driver had two trips at once", overlap.call("driver_id", "accepted_at").zero?
  check "no rider had two trips at once", overlap.call("rider_id", "created_at").zero?
  log = Array.new(@log.size) { @log.pop }
  check "two taps never made two trips", log.none? { |kind, *| kind == :two_trips }
  believed = log.select { |kind, *| kind == :completed }.map { |_, id, driver| [ id, driver ] }.uniq.sort
  stored = database.exec("SELECT id, driver_id FROM trips WHERE status = 'completed' ORDER BY 1").values.map { |row| row.map(&:to_i) }
  check "drivers and database agree about all #{stored.size} rides", believed == stored
  check "no offer is left open", count.("SELECT count(*) FROM offers WHERE outcome = 'open'").zero?
  after = count.("SELECT count(*) FROM trips WHERE accepted_at > (SELECT min(created_at) FROM trips) + interval '15 seconds'")
  check "with a new, empty Redis it went on: #{after} rides were accepted after that", after > 20
  database.close
ensure
  @closed = @over = true
  @pids.keys.each { |name| stop(name) }
  admin.exec("DROP DATABASE IF EXISTS #{DATABASE} WITH (FORCE)")
  FileUtils.rm_rf(DIR) unless @failed || $!
end
puts "logs: #{DIR}" if @failed
exit(@failed ? 1 : 0)
