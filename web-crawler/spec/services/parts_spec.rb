require "rails_helper"
require "socket"

RSpec.describe "The parts of the crawler" do
  describe NormalizeUrl do
    {
      "HTTP://Example.COM:80" => "http://example.com/",
      "https://a.com/a/./b/../c#x" => "https://a.com/a/c",
      "https://a.com/%7euser/%2f" => "https://a.com/~user/%2F",
      "https://a.com/?b=2&a=1&utm_source=x&fbclid=y" => "https://a.com/?a=1&b=2",
      "https://a.com./x" => "https://a.com/x",
      "https://a.com/é b" => "https://a.com/%C3%A9%20b",
      "javascript:alert(1)" => nil, "ftp://a.com/" => nil, "https://" => nil, "https://user:pw@a.com/" => nil, "" => nil, "http://[bad" => nil
    }.each { |url, expected| it("turns #{url.inspect} into #{expected.inspect}") { expect(described_class.call(url)).to eq(expected) } }

    it "resolves relative links and drops endless ones" do
      expect(described_class.call("../c?x=1", base: "https://a.com/a/b/")).to eq("https://a.com/a/c?x=1")
      expect(described_class.call("//b.com", base: "https://a.com/")).to eq("https://b.com/")
      expect(described_class.call("/#{"x" * 1000}", base: "https://a.com/")).to be_nil
    end
  end

  describe Robots do
    def allowed(text, path) = described_class.new(text).allow?("https://a.com#{path}")

    it "lets the longest rule win" do
      text = "User-agent: *\nDisallow: /shop\nAllow: /shop/public # comment\nDisallow: /*.pdf$\nDisallow:"
      expect(%w[/ /shop/x /shop/public/x /a.pdf /a.pdf?x].map { |path| allowed(text, path) }).to eq([ true, false, true, false, true ])
    end

    it "uses the group with our name instead of the general one" do
      text = "User-agent: *\nDisallow: /\n\nUser-agent: other\nUser-agent: LearningCrawler\nDisallow: /x\nCrawl-delay: 500"
      expect([ allowed(text, "/"), allowed(text, "/x") ]).to eq([ true, false ])
      expect(described_class.new(text).delay).to eq(60)
      expect(allowed("nonsense\n\xff", "/")).to be(true)
    end

    it "isn't slowed down by a hostile rule" do
      text = "User-agent: *\nDisallow: /#{"a*" * 200}b$"
      expect(Timeout.timeout(1) { allowed(text, "/#{"a" * 900}") }).to be(true)
    end
  end

  describe SafeAddress do
    it "knows private addresses in every disguise" do
      private_ones = %w[127.0.0.1 10.1.2.3 169.254.169.254 192.168.1.1 172.16.0.1 0.0.0.0 ::1 ::ffff:10.0.0.1 fd00::1 fe80::1 64:ff9b::a00:1]
      expect(private_ones.select { |address| described_class.public?(address) }).to eq([])
      expect(%w[8.8.8.8 172.32.0.1 2606:4700::1111].all? { |address| described_class.public?(address) }).to be(true)
    end

    it "checks what the name points to, and the port" do
      allow(described_class).to receive(:lookup).and_return([ "10.0.0.1" ])
      expect { described_class.for(URI("http://innocent.com/")) }.to raise_error(SafeAddress::Refused, "private address")
      expect { described_class.for(URI("http://innocent.com:6379/")) }.to raise_error(SafeAddress::Refused, "port 6379")
    end
  end

  describe Simhash do
    it "is close for a few changed words and far for another text" do
      text = words(1, 400)
      a, b, c = [ text, text.sub("w", "changed"), words(2, 400) ].map { |t| described_class.of(t) }
      expect(described_class.distance(a, b)).to be <= Simhash::CLOSE
      expect(described_class.distance(a, c)).to be > 15
      expect(described_class.bands(a) & described_class.bands(b)).not_to be_empty
      expect(described_class.to_unsigned(described_class.to_signed(a))).to eq(a)
      expect(described_class.of("too short")).to be_nil
    end
  end

  describe "Simhash with a big menu" do
    it "looks at the article, not at the menu every page has" do
      menu = "link " * 200
      a, b = [ words(1), words(2) ].map { |text| Simhash.of("#{text} #{menu}") }
      expect(Simhash.distance(a, b)).to be > 15
    end
  end

  # A real server on a real socket.
  describe Http do
    def serve
      server = TCPServer.new("127.0.0.1", 0)
      thread = Thread.new do
        socket = server.accept
        nil while socket.gets&.chomp&.present?
        yield socket
      rescue SystemCallError, IOError
        nil # the client hung up, as it should
      ensure
        socket&.close
      end
      allow(SafeAddress).to receive(:for).and_return("127.0.0.1")
      yield_url = "http://site.test:#{server.addr[1]}/"
      result = begin
        described_class.get(yield_url)
      rescue StandardError => e
        e
      end
      thread.kill
      server.close
      result
    end

    it "reads a page" do
      response = serve { |socket| socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nETag: v1\r\nContent-Length: 2\r\n\r\nhi") }
      expect(response).to have_attributes(status: 200, body: "hi", html?: true)
      expect(response.headers["etag"]).to eq("v1")
    end

    it "hangs up on a page that never ends" do
      result = serve do |socket|
        socket.write("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n")
        loop { socket.write("x" * 100_000) }
      end
      expect(result).to be_a(Http::TooLarge)
    end

    it "counts the size after decompression" do
      bomb = Zlib.gzip("0" * 20.megabytes)
      result = serve { |socket| socket.write("HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: #{bomb.bytesize}\r\n\r\n#{bomb}") }
      expect(bomb.bytesize).to be < 50_000
      expect(result).to be_a(Http::TooLarge)
    end

    it "gives up on a server that sends one byte at a time, or nonsense" do
      stub_const("Http::TOTAL_TIMEOUT", 0.3)
      slow = serve { |socket| socket.write("HTTP/1.1 200 OK\r\n\r\n") && loop { socket.write("x") && sleep(0.05) } }
      expect(slow).to be_a(Http::Failed)
      expect(serve { |socket| socket.write("hello there\r\n\r\n") }).to be_a(Http::Failed)
    end
  end
end
