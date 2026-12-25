# Eight nodes and a gateway, each its own process. Files are written, replaced and
# deleted while one node is killed, bits are flipped on another one, and a third is
# killed after the repair.
require "bundler/setup"
require "tmpdir"
require_relative "../lib/storage"

URL = ENV.fetch("DATABASE_URL", "postgres://127.0.0.1/storage_test")
raise "the demo empties the database: use one that ends in _test" unless URL.end_with?("_test")

DIR = Dir.mktmpdir
Storage::Catalog.prepare(URL)
PG.connect(URL).tap { |db| db.exec("TRUNCATE blobs, stripes, objects, uploads, parts CASCADE") }.close
ports = (1..8).to_h { |n| [ "n#{n}", 8360 + n ] }
start = lambda do |*command, port, **environment|
  pid = spawn(environment.transform_keys(&:to_s), *command, out: File::NULL, err: File::NULL)
  100.times do
    TCPSocket.new("127.0.0.1", port).close
    break
  rescue SystemCallError
    sleep 0.05
  end
  pid
end
nodes = ports.to_h { |name, port| [ name, start.("bin/node", name, port.to_s, File.join(DIR, name), port, VOLUME: "4000000") ] }
gateway = start.("bin/server", 8360, DATABASE_URL: URL, PORT: "8360", NODES: ports.map { it.join(":") }.join(","))
kill = ->(name) { Process.kill(:KILL, nodes[name]); Process.wait(nodes.delete(name)) }

lock, expected, counts = Mutex.new, {}, Hash.new(0)
running = true
writers = Array.new(4) do |writer|
  Thread.new do
    random = Random.new(writer)
    Net::HTTP.start("127.0.0.1", 8360, read_timeout: 30) do |http|
      while running
        key = "w#{writer}/#{random.rand(60)}"
        if random.rand < 0.15
          code, body = http.delete("/files/#{key}").code, nil
        else
          body = random.bytes((10**random.rand(2.0..5.7)).to_i)
          code = http.put("/files/#{key}", body).code
        end
        lock.synchronize { counts[code] += 1; expected[key] = body if code.start_with?("2") }
        sleep 0.005
      end
    end
  end
end
check = lambda do |title|
  wrong = expected.count do |key, body|
    answer = Net::HTTP.get_response("127.0.0.1", "/files/#{key}", 8360)
    body ? answer.body.b != body : answer.code != "404"
  end
  puts "#{wrong.zero? ? "ok " : "BAD"} #{title}"
  wrong.zero?
end

sleep 3
kill.("n1")
puts "killed n1 while files are being written"
sleep 3
running = false
writers.each(&:join)
files = expected.compact
puts "#{counts.values.sum} writes and deletes: #{counts.map { |code, count| "#{count}x #{code}" }.join(", ")}"
good = [ check.("all #{files.size} files are right with a dead node") ]

volumes = Dir[File.join(DIR, "n2", "*.vol")]
flipped = volumes.sum do |path|
  (File.size(path) / 100_000).times { |n| File.open(path, "r+b") { |file| file.pwrite("\x5a".b * 3, n * 100_000 + 50_000) } }
end
puts "wrote #{flipped} times garbage into the files of n2"
good << check.("all files are right with a dead node and a broken disk")

clients = ports.to_h { |name, port| [ name, Storage::NodeClient.new(name, port, timeout: 30) ] }
keeper = Storage::Keeper.new(Storage::Catalog.new(URL), Storage::Shards.new(clients), trash: 0)
puts "repair: #{keeper.repair(dead: [ "n1" ]).map { |what, count| "#{count} shards #{what}" }.join(", ")}"
good << keeper.repair(dead: [ "n1" ]).empty?
kill.("n3")
kill.("n4")
good << check.("all files are right after the repair, with two more nodes killed")

clients = clients.slice(*nodes.keys)
nodes["n3"] = start.("bin/node", "n3", "8363", File.join(DIR, "n3"), 8363)
nodes["n4"] = start.("bin/node", "n4", "8364", File.join(DIR, "n4"), 8364)
clients = ports.except("n1").to_h { |name, port| [ name, Storage::NodeClient.new(name, port, timeout: 30) ] }
keeper = Storage::Keeper.new(Storage::Catalog.new(URL), Storage::Shards.new(clients), trash: 0)
disk = -> { clients.values.sum { it.stats[:disk] } }
before = disk.()
keeper.take_out_trash
clients.each_value(&:compact)
bytes = files.values.sum(&:bytesize)
puts "disk: %.1f MB before cleaning up, %.1f MB after, for %.1f MB of files (%.2fx)" % [ before / 1e6, disk.() / 1e6, bytes / 1e6, disk.() / bytes.to_f ]
good << check.("all files are right after cleaning up")

[ gateway, *nodes.values ].each { |pid| Process.kill(:TERM, pid) }
[ gateway, *nodes.values ].each { |pid| Process.wait(pid) }
FileUtils.rm_rf(DIR)
exit 1 unless good.all?
