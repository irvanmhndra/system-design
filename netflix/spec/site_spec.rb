require_relative "support/site"

RSpec.describe "The site" do
  let(:site) { Site.new(@dir) }

  after { site.close }

  def hold(*titles, on: %w[jakarta-1 jakarta-2])
    on.each { |name| titles.each { |title| site.apps[name].edge.place(title) } }
    site.until_true { on.all? { |name| site.ask("/api/ops").last["edges"].find { |edge| edge["name"] == name }["titles"].size >= titles.size } }
  end

  it "fills empty edges the first night: peers when they have it, the origin when they don't" do
    site.apps["jakarta-1"].edge.place("t000")
    site.until_true { site.ask("/api/ops").last["edges"].count { |edge| edge["up"] } == 4 }
    site.ask("/api/night", {})
    expect(site.until_true(8) { site.apps["jakarta-2"].edge.holds?("t000") }).to be(true)
    filled = site.ask("/status", on: site.urls["jakarta-2"]).last["filled_kb"]
    expect(filled.keys).to include("jakarta-1")
    expect(JSON.parse(File.read("#{@dir}/jakarta-2/titles.json"))).to include("t000") # after a crash it still has it
  end

  it "stops when the disk is full, instead of copying the same title for ever" do
    edge = site.urls["jakarta-1"]
    site.ask("/fill", { "titles" => Flix::Catalog.titles.first(17), "sources" => { "origin" => site.urls["origin"] } }, on: edge)
    site.until_true(20) { site.apps["jakarta-1"].edge.titles.size == 16 }
    sleep 1.5 # the seventeenth
    before = site.ask("/status", on: site.urls["origin"]).last["copied_kb"]
    sleep 1
    expect(site.ask("/status", on: site.urls["origin"]).last["copied_kb"]).to eq(before)
  end

  it "gives a player a playlist with every quality from every source, and the files" do
    hold("t001")
    status, play = site.ask("/api/play/t001?profile=ana&region=jakarta&link=50000")
    expect(status).to eq(200)
    expect(play["sources"].map(&:first)).to contain_exactly("jakarta-1", "jakarta-2", "origin")
    expect(play["sources"].last.first).to eq("origin")
    master = site.ask(play["master"]).last
    expect(master.scan("#EXT-X-STREAM-INF").size).to eq(3 * Flix::LADDER.size)
    expect(master).to include("EXT-X-CONTENT-STEERING")
    list = site.ask("/hls/t001/800/index.m3u8?link=50000", on: play["sources"][0][1]).last
    expect(list.scan(/^\d+\.ts/).size).to eq(15)
    status, file = site.ask("/hls/t001/800/14.ts?link=50000", on: play["sources"][0][1])
    expect([ status, file.bytesize ]).to eq([ 200, 400_000 ])
  end

  it "answers 404 for what it doesn't hold or doesn't exist, whatever the number looks like" do
    hold("t001")
    edge = site.urls["jakarta-1"]
    expect(%w[/hls/t119/800/0.ts /hls/t001/801/0.ts /hls/t001/800/15.ts /hls/t001/800/99.ts].map { |path| site.ask(path, on: edge).first }).to all(eq(404))
    expect(site.ask("/hls/t001/800/08.ts?link=100000", on: edge).first).to eq(200)
    expect(site.ask("/api/titles/t999").first).to eq(404)
  end

  it "keeps a player where it is while that source is fine, and moves it when it isn't" do
    hold("t001")
    pathway = ->(now) { site.ask("/api/steer/t001.json?region=jakarta&_HLS_pathway=#{now}").last["PATHWAY-PRIORITY"].first }
    expect([ pathway.("jakarta-1"), pathway.("jakarta-2") ]).to eq(%w[jakarta-1 jakarta-2])
    expect(pathway.("origin")).to start_with("jakarta") # the origin is never worth staying on
    site.ask("/freeze", { "seconds" => 5 }, on: site.urls["jakarta-1"])
    expect(site.until_true(5) { pathway.("jakarta-1") == "jakarta-2" }).to be(true)
  end

  it "stops sending in the middle of a file when it goes away" do
    hold("t001")
    done = nil
    reader = Thread.new { site.ask("/hls/t001/2400/0.ts?link=20000", on: site.urls["jakarta-1"]).tap { done = Flix.now } } # 0.5 s of sending
    sleep 0.15
    started = Flix.now
    site.ask("/freeze", { "seconds" => 2 }, on: site.urls["jakarta-1"])
    reader.join
    expect(done - started).to be > 1.8
  end

  it "keeps the new series to itself until it is released" do
    expect(site.ask("/api/play/t000").first).to eq(403)
    expect(site.ask("/api/master/t000.m3u8").first).to eq(403)
    site.ask("/api/release", {})
    expect(site.ask("/api/play/t000").first).to eq(200)
  end

  it "continues on another device, each profile on its own" do
    site.ask("/api/progress", { "profile" => "ana", "title" => "t001", "position" => 24.5, "at" => Flix.clock, "device" => "tv" })
    expect(site.ask("/api/play/t001?profile=ana").last["resume"]).to eq(24.5)
    expect(site.ask("/api/play/t001?profile=budi").last["resume"]).to eq(0.0)
    rows = site.ask("/api/home?profile=ana&region=jakarta").last["rows"]
    expect(rows.first).to include("title" => "Continue watching")
    expect(site.ask("/api/home?profile=budi&region=jakarta").last["rows"].map { |row| row["title"] }).not_to include("Continue watching")
  end

  it "doesn't let a device whose clock is ahead decide for good" do
    site.ask("/api/progress", { "profile" => "ana", "title" => "t001", "position" => 50, "at" => Flix.clock + 86_400, "device" => "wrong" })
    sleep 0.05
    site.ask("/api/progress", { "profile" => "ana", "title" => "t001", "position" => 20, "at" => Flix.clock, "device" => "tv" })
    expect(site.ask("/api/play/t001?profile=ana").last["resume"]).to eq(20.0)
  end

  it "searches names and genres in plain words, and refuses what isn't JSON or a number" do
    expect(site.ask("/api/search?q=monsoon%20letters").last["items"].map { |item| item["id"] }).to eq([ "t001" ])
    expect(site.ask("/api/search?q=%25").last["items"]).to eq([])
    expect(site.ask("/api/search?q=").last["items"]).to eq([])
    expect(site.ask("/api/progress", { "title" => "t001", "position" => "x", "at" => 1 }).first).to eq(422)
    form = Net::HTTP.post_form(URI("#{site.control}/api/release"), {})
    expect(form.code).to eq("422")
  end

  it "moves a player off the origin once an edge has the title, without counting another play" do
    site.until_true { site.ask("/api/ops").last["edges"].count { |edge| edge["up"] } == 4 }
    play = site.ask("/api/play/t001?region=jakarta").last
    expect(play["sources"].map(&:first)).to eq([ "origin" ])
    master = site.ask(play["master"]).last
    expect(master).to include("PATHWAY-ID=\"jakarta-1\"") # listed, to be chosen later
    hold("t001")
    expect(site.ask("/api/steer/t001.json?region=jakarta&_HLS_pathway=origin").last["PATHWAY-PRIORITY"].first).to start_with("jakarta")
    expect(site.ask("/api/ops").last["trending"]["jakarta"]).to eq([ [ "Monsoon Letters", 1 ] ])
  end

  # One viewer who watches t001 in Jakarta, by hand.
  def watch(viewers)
    allow(Flix::Catalog).to receive(:pick).and_return("t001")
    Thread.new { viewers.send(:watch, "jakarta", "one", Random.new(1), nil, 100_000) }
  end

  it "moves a viewer who started at the origin to an edge that gets the title meanwhile" do
    viewers = Flix::Viewers.new(site.control, per_region: 0)
    watching = watch(viewers)
    site.until_true { site.apps["origin"].send(:status)["served_kb"].positive? }
    site.apps["jakarta-1"].edge.place("t001")
    expect(site.until_true(15) { site.apps["jakarta-1"].send(:status)["served_kb"].positive? }).to be(true)
  ensure
    viewers.close
    watching.join
  end

  it "asks once, not twice, when there is no answer" do
    server = TCPServer.new("127.0.0.1", 0)
    started = Flix.now
    expect(Flix::Http.get("http://127.0.0.1:#{server.addr[1]}/", timeout: 0.3)).to be_nil
    expect(Flix.now - started).to be < 0.5
  ensure
    server.close
  end

  it "keeps a viewer watching when an edge goes away" do
    hold("t001")
    viewers = Flix::Viewers.new(site.control, per_region: 0, longest: 1)
    site.ask("/freeze", { "seconds" => 4 }, on: site.urls["jakarta-1"]) # steering doesn't know yet
    watch(viewers).join
    expect(viewers.results.first).to include("failovers" => 1, "stalls" => 0, "done" => true, "kb" => { "jakarta-2" => 75 })
    expect(site.ask("/api/ops").last["sessions"]["count"]).to eq(1)
  end
end

RSpec.describe "bin/edge" do
  it "stops when told to, with its port free again" do
    port = TCPServer.open("127.0.0.1", 0) { |server| server.addr[1] }
    pid = Process.spawn("bin/edge", "jakarta-1", "jakarta", port.to_s, "#{@dir}/edge", "#{@dir}/none", %i[out err] => "/dev/null")
    give_up_at = Flix.now + 10
    sleep 0.1 until Flix::Http.get("http://127.0.0.1:#{port}/status") || Flix.now > give_up_at
    Process.kill("TERM", pid)
    waiter = Process.detach(pid)
    expect(waiter.join(5)).not_to be_nil
    TCPServer.open("127.0.0.1", port, &:addr)
  ensure
    Process.kill("KILL", pid) rescue nil
  end
end
