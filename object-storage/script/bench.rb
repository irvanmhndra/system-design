# What erasure coding costs, and why small shards go into big files.
require "bundler/setup"
require "tmpdir"
require_relative "../lib/storage"

clock = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
time = ->(&work) { from = clock.(); work.call; clock.() - from }
bytes = SecureRandom.bytes(4 * 1024 * 1024)
erasure = Storage::Erasure.new
pieces = erasure.encode(bytes)
speed = ->(name, &work) { puts "  %-40s %6.0f MB/s" % [ name, 10 * bytes.bytesize / 1e6 / time.() { 10.times(&work) } ] }
puts "4 MB into 4 + 2 pieces"
speed.("make the pieces") { erasure.encode(bytes) }
speed.("read, nothing missing") { erasure.decode(pieces.each_with_index.first(4).to_h { |piece, index| [ index, piece ] }, bytes.bytesize) }
speed.("read, two data pieces missing") { erasure.decode({ 2 => pieces[2], 3 => pieces[3], 4 => pieces[4], 5 => pieces[5] }, bytes.bytesize) }
speed.("CRC32") { Zlib.crc32(bytes) }

count = 20_000
Dir.mktmpdir do |dir|
  data = SecureRandom.bytes(2000)
  ids = Array.new(count) { SecureRandom.bytes(16) }
  puts "#{count} shards of 2 KB, a sync for each file, or for each 100 in a volume"
  files = File.join(dir, "files")
  FileUtils.mkdir_p(files)
  puts "  a file for each   %5.1f s" % time.() { ids.each_slice(100) { |slice| slice.each { |id| File.open(File.join(files, id.unpack1("H*")), "wb") { |file| file.write(data); file.fdatasync } } } }
  volume = Storage::Volume.new(File.join(dir, "00000001.vol"))
  puts "  one big file      %5.1f s" % time.() { ids.each_slice(100) { |slice| slice.each { |id| volume.append(1, id, data) }; volume.sync } }
  used = `du -sk #{files}`.to_i * 1024
  puts "  on disk: %.0f MB as files, %.0f MB as a volume, for %.0f MB" % [ used / 1e6, volume.size / 1e6, count * data.bytesize / 1e6 ]
  puts "  finding all shards again at the start: %.2f s" % time.() { volume.scan(last: true) }
end
