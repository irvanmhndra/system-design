require "json"
require "net/http"
require "openssl"
require "securerandom"

# A payment provider that behaves as badly as real ones do on a bad day. No Rails
# and no database: it is the other company. Everything is in memory.
#
# What happens is decided by the card token, on the first attempt:
#
#   tok_ok              works                       tok_declined        the bank says no
#   tok_timeout         takes the money, but the    tok_lost            never gets the question
#                       answer never arrives        tok_error           takes the money, answers 500
#   tok_down            503 three times             tok_refund_fails    works, its refunds don't
#   tok_capture_fails   authorizes, can't capture   tok_unsure          never answers, and tells nobody
#
# chaos: 0.2 does one of timeout, lost and error to a fifth of all other calls.
class FakeProvider
  FEE_BPS = 100
  attr_accessor :chaos, :hang, :webhook_url, :webhook_delay, :operations, :reports, :webhooks_sent

  def initialize(secret:, webhook_url: nil, chaos: 0.0, hang: 30, webhook_delay: 0.0..0.3, seed: 1)
    @secret = secret
    @webhook_url = webhook_url
    @chaos = chaos
    @hang = hang # longer than anybody's timeout
    @webhook_delay = webhook_delay
    @random = Random.new(seed)
    @lock = Mutex.new
    @operations = {} # key => operation
    @attempts = Hash.new(0)
    @reports = {}
    @webhooks_sent = 0
    @queue = Queue.new
    4.times { Thread.new { loop { send_webhook(*@queue.pop) } } }
  end

  def call(env)
    path = env["PATH_INFO"]
    return answer(401, error: "unauthorized") unless env["HTTP_AUTHORIZATION"] == "Bearer #{@secret}"

    body = JSON.parse(env["rack.input"]&.read.to_s.then { |text| text.empty? ? "{}" : text })
    case [ env["REQUEST_METHOD"], path ]
    in [ "POST", "/v1/operations" ] then operate(body)
    in [ "GET", "/v1/operations" ] then answer(200, operations: @lock.synchronize { @operations.values })
    in [ "GET", "/v1/settlements" ] then answer(200, reports: @lock.synchronize { @reports.keys })
    in [ "POST", "/v1/settlements" ] then answer(201, close_report(faults: body["faults"] || []))
    in [ "GET", %r{\A/v1/settlements/(\w+)\z} ] then (report = @reports[path.split("/").last]) ? answer(200, report) : answer(404, error: "not_found")
    else answer(404, error: "not_found")
    end
  end

  # The report of everything since the last one, with mistakes on request:
  # missing, wrong_amount, unknown, twice, wrong_total. The mistakes made are in
  # "faults", which a real provider wouldn't tell.
  def close_report(faults: [])
    @lock.synchronize do
      open = @operations.values.select { |op| op[:status] == "succeeded" && %w[charge capture refund].include?(op[:kind]) && !op[:reported] }
      made = {}
      faults.each do |fault|
        case fault
        when "missing" then (op = open.find { |o| o[:kind] != "refund" && !made.value?(o[:key]) }) && open.delete(op) && made[fault] = op[:key]
        when "unknown" then made[fault] = "op_#{SecureRandom.alphanumeric(22)}"
        end
      end
      lines = open.map { |op| line(op) }
      if faults.include?("wrong_amount") && lines.any?
        lines.last[:amount] += 100
        made["wrong_amount"] = lines.last[:key]
      end
      lines << line(key: made["unknown"], id: "prv_x", kind: "charge", amount: 777, currency: "USD") if made["unknown"]
      if faults.include?("twice") && lines.any?
        lines << lines.first.dup
        made["twice"] = lines.first[:key]
      end
      totals = lines.group_by { |l| l[:currency] }.transform_values { |list| list.sum { |l| l[:amount] - l[:fee] } }
      if faults.include?("wrong_total") && totals.any?
        totals[totals.keys.first] += 1
        made["wrong_total"] = true
      end
      open.each { |op| op[:reported] = true }
      id = "set#{@reports.size + 1}#{SecureRandom.alphanumeric(8)}"
      @reports[id] = { id:, closed_at: Time.now.utc.iso8601(3), lines:, totals:, faults: made }
    end
  end

  private

  def line(op)
    amount = op[:kind] == "refund" ? -op[:amount] : op[:amount]
    { key: op[:key], id: op[:id], kind: op[:kind], amount:, currency: op[:currency], fee: op[:kind] == "refund" ? 0 : op[:amount] * FEE_BPS / 10_000 }
  end

  def operate(body)
    key = body.fetch("key")
    trouble = @lock.synchronize { trouble_for(body, @attempts[key] += 1) }
    case trouble
    when :down then return answer(503, error: "maintenance")
    when :lost
      sleep @hang
      return answer(504, error: "lost")
    end

    operation, new = @lock.synchronize { [ @operations[key], !@operations.key?(key) ].then { |known, is_new| is_new ? [ @operations[key] = execute(body), true ] : [ known, false ] } }
    return answer(422, error: "the key was used for something else") if operation.values_at(:kind, :amount, :currency) != body.values_at("kind", "amount", "currency")

    announce(operation) if new && trouble != :unsure
    case trouble
    when :timeout, :unsure
      sleep @hang
    when :error then return answer(500, error: "internal")
    end
    answer(200, operation.slice(:id, :key, :kind, :status, :code, :amount))
  end

  def trouble_for(body, attempt)
    return :unsure if body["source"] == "tok_unsure"
    return :down if body["source"] == "tok_down" && attempt <= 3
    return if attempt > 1

    first = %w[charge authorize].include?(body["kind"])
    case body["source"]
    when "tok_timeout" then :timeout if first
    when "tok_lost" then :lost if first
    when "tok_error" then :error if first
    else @random.rand < @chaos ? %i[timeout lost error].sample(random: @random) : nil
    end
  end

  def execute(body)
    kind, amount, source = body.values_at("kind", "amount", "source")
    original = @operations.values.find { |op| op[:id] == body["original"] } if body["original"]
    code = refusal(kind, amount, source, original)
    if code.nil? && original
      original[:captured] = amount if kind == "capture"
      original[:voided] = true if kind == "void"
      original[:refunded] += amount if kind == "refund"
    end
    { id: "prv_#{SecureRandom.alphanumeric(16)}", key: body["key"], kind:, amount:, currency: body["currency"], source:, original: body["original"],
      status: code ? "declined" : "succeeded", code:, captured: kind == "charge" && !code ? amount : 0, refunded: 0, voided: false }
  end

  # It checks for itself, as a real one does: our mistakes would show up here.
  def refusal(kind, amount, source, original)
    case kind
    when "charge", "authorize" then "card_declined" if source == "tok_declined"
    when "capture"
      return "capture_failed" if source == "tok_capture_fails"

      "invalid_capture" if original.nil? || original[:kind] != "authorize" || original[:captured].positive? || original[:voided] || amount > original[:amount]
    when "void" then "invalid_void" if original.nil? || original[:captured].positive? || original[:voided]
    when "refund"
      return "refund_failed" if source == "tok_refund_fails"

      "invalid_refund" if original.nil? || original[:refunded] + amount > original[:captured]
    when "payout" then "account_closed" if amount == 666
    end
  end

  # Every message twice: receivers have to cope with it.
  def announce(operation)
    return unless @webhook_url

    event = JSON.generate(id: "pev_#{SecureRandom.alphanumeric(16)}", type: "operation.updated", data: operation.slice(:id, :key, :kind, :status, :code, :amount))
    2.times { @queue << [ event, Process.clock_gettime(Process::CLOCK_MONOTONIC) + @random.rand(@webhook_delay), 1 ] }
  end

  def send_webhook(event, due, attempt)
    wait = due - Process.clock_gettime(Process::CLOCK_MONOTONIC)
    sleep wait if wait.positive?
    at = Time.now.to_i
    uri = URI(@webhook_url)
    signature = "t=#{at},v1=#{OpenSSL::HMAC.hexdigest('SHA256', @secret, "#{at}.#{event}")}"
    response = Net::HTTP.start(uri.host, uri.port, open_timeout: 2, read_timeout: 5) { |http| http.post(uri.path, event, "Content-Type" => "application/json", "Provider-Signature" => signature) }
    raise "HTTP #{response.code}" unless response.code == "204"

    @lock.synchronize { @webhooks_sent += 1 }
  rescue StandardError
    @queue << [ event, Process.clock_gettime(Process::CLOCK_MONOTONIC) + attempt, attempt + 1 ] if attempt < 5
  end

  def answer(status, body) = [ status, { "content-type" => "application/json" }, [ JSON.generate(body) ] ]
end
