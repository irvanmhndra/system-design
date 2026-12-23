require "puma"
require "puma/server"
require "puma/events"

# Real web servers in this process: an origin, two edges in Jakarta, one in Medan, and
# the control plane. No video files, so the edges send zeros of the right size.
class Site
  attr_reader :apps, :urls, :control

  def initialize(dir, night: nil, kbps: 1_000_000)
    @servers = []
    @apps = { "origin" => "-", "jakarta-1" => "jakarta", "jakarta-2" => "jakarta", "medan-1" => "medan" }.to_h do |name, region|
      [ name, Flix::EdgeApp.new(name, region:, dir: "#{dir}/#{name}", media: "#{dir}/none", kbps:, capacity_kb: 16 * Flix::Catalog.title_kb) ]
    end
    @urls = @apps.transform_values { |app| serve(app) }
    edges = @apps.except("origin").to_h { |name, app| [ name, { "region" => app.edge.region, "url" => @urls[name] } ] }
    @app = Flix::ControlApp.new(dir: "#{dir}/control", edges:, origin: @urls["origin"], media: "#{dir}/none", night:, sync: false)
    @control = serve(@app)
  end

  def serve(app)
    server = Puma::Server.new(app, nil, min_threads: 0, max_threads: 16)
    port = server.add_tcp_listener("127.0.0.1", 0).addr[1]
    server.run
    @servers << server
    "http://127.0.0.1:#{port}"
  end

  # The answer's status and body, whatever the status.
  def ask(path, body = nil, on: control)
    uri = URI("#{on}#{path}")
    response = body ? Net::HTTP.post(uri, JSON.generate(body), "content-type" => "application/json") : Net::HTTP.get_response(uri)
    [ response.code.to_i, response.content_type == "application/json" ? JSON.parse(response.body) : response.body ]
  end

  def until_true(seconds = 5)
    give_up_at = Flix.now + seconds
    sleep 0.05 until (result = yield) || Flix.now > give_up_at
    result
  end

  def close
    @app.close
    @servers.each { |server| server.stop(true) }
    @apps.each_value(&:close)
  end
end
