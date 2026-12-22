require "net/http"

# One GET, with limits on everything. The other side can be broken or hostile:
# endless pages, one byte a minute, 5 GB of zeros compressed to 5 MB.
module Http
  class Failed < StandardError; end   # no usable answer. Try again later
  class TooLarge < StandardError; end

  AGENT = "LearningCrawler/1.0"
  TOTAL_TIMEOUT = 20 # seconds, for everything together
  MAX_BYTES = 2.megabytes

  Response = Data.define(:status, :headers, :body, :seconds) do
    def html? = headers["content-type"].to_s.start_with?("text/html")
  end

  # Doesn't follow redirects: the target is a URL like any other, with its own
  # host, robots.txt and place in line.
  def self.get(url, headers = {})
    uri = URI.parse(url)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Timeout.timeout(TOTAL_TIMEOUT) do
      http = Net::HTTP.new(uri.hostname, uri.port, nil) # nil: no proxy
      http.ipaddr = SafeAddress.for(uri)
      http.use_ssl = uri.scheme == "https"
      http.max_retries = 0
      request = Net::HTTP::Get.new(uri, { "User-Agent" => AGENT, "Accept" => "text/html" }.merge(headers))
      http.start { http.request(request) { |response| return read(response, started) } }
    end
  rescue Timeout::Error, SystemCallError, SocketError, IOError, OpenSSL::SSL::SSLError, Net::ProtocolError, Net::HTTPBadResponse, Zlib::Error => e
    raise Failed, "#{e.class}: #{e.message}".truncate(200)
  end

  def self.read(response, started)
    body = +"".b
    # Counted after decompression, piece by piece, so a zip bomb stops here too.
    response.read_body do |piece|
      body << piece
      raise TooLarge, "more than #{MAX_BYTES} bytes" if body.bytesize > MAX_BYTES
    end
    Response.new(status: response.code.to_i, headers: response.to_hash.transform_values(&:first), body:,
                 seconds: Process.clock_gettime(Process::CLOCK_MONOTONIC) - started)
  end
  private_class_method :read
end
