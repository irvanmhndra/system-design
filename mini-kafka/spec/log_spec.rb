RSpec.describe MiniKafka::Log do
  def open(**) = described_class.new(File.join(@dir, "t-0"), segment_bytes: 600, **)
  def files = Dir[File.join(@dir, "t-0", "*")].sort

  def add(log, *values, epoch: 0, **)
    log.append(MiniKafka::Batch.stamp(MiniKafka::Batch.build(values.map { |value| [ nil, value ] }, **), log.end_offset, epoch))
  end

  def values(bytes)
    [].tap { |all| MiniKafka::Batch.each(bytes) { |batch, info| all.concat(MiniKafka::Batch.records(batch, info).map(&:last)) } }
  end

  it "keeps keys, values and what is empty, compressed or not" do
    records = [ [ "k", "héllo" ], [ nil, "" ], [ "", "x" * 500 ] ]
    [ true, false ].each { |compress| expect(MiniKafka::Batch.records(MiniKafka::Batch.build(records, compress:))).to eq(records) }
    bytes = MiniKafka::Batch.build(records)
    bytes.setbyte(60, bytes.getbyte(60) ^ 1)
    expect { MiniKafka::Batch.records(bytes) }.to raise_error(MiniKafka::Batch::Corrupt)
  end

  it "gives back what was written, from any offset, also after opening it again" do
    log = open
    all = []
    60.times { |i| add(log, *Array.new(rand(1..5)) { "#{i}-#{rand(10**rand(1..90))}".tap { |value| all << value } }) }
    expect(files.size).to be > 5
    2.times do
      expect(log.end_offset).to eq(all.size)
      all.size.times do |offset|
        limit = rand(offset..all.size)
        got = []
        MiniKafka::Batch.each(log.read(offset, [ 1, 300, 5000 ].sample, limit)) { |batch, info| got << [ info.base, MiniKafka::Batch.records(batch).map(&:last) ] }
        next if got.empty? && offset == limit

        got.each { |base, found| expect(found).to eq(all[base, found.size]) }
        # Whole batches: it begins at or before what was asked, and never passes the limit.
        expect(got.first[0]).to be <= offset if got.any?
        expect(got.last[0] + got.last[1].size).to be_between(offset + 1, limit) if got.any?
        expect(got).not_to be_empty if limit == all.size
      end
      log.close
      log = open
    end
    [ -1, all.size + 1 ].each { |offset| expect { log.read(offset, 10) }.to raise_error(MiniKafka::Refused, "out of range") }
  end

  it "reads as much as asked for, but a big batch whole" do
    log = open
    4.times { add(log, "a" * 40) }
    one = log.read(0, 1).bytesize
    expect(log.read(0, one * 2).bytesize).to eq(one * 2)
    expect(log.read(0, one * 3 - 1).bytesize).to eq(one * 2)
    add(log, "b" * 20_000)
    expect(values(log.read(4, 10))).to eq([ "b" * 20_000 ])
  end

  it "cuts off a batch that was only half written" do
    log = open
    3.times { |i| add(log, "v#{i}") }
    log.close
    whole = File.binread(files.last)
    [ 1, 30, 50 ].each do |missing|
      File.binwrite(files.last, whole[0...-missing])
      log = open
      expect([ log.end_offset, values(log.read(0, 9999)) ]).to eq([ 2, %w[v0 v1] ])
      add(log, "new")
      log.close
      expect(values(open.read(0, 9999))).to eq(%w[v0 v1 new])
    end
  end

  it "leaves no rest of a broken end that could be found later" do
    log = open
    add(log, "a")
    log.close
    File.open(files.last, "ab") { |file| file.write(MiniKafka::Batch.stamp(MiniKafka::Batch.build([ [ nil, "b" * 500 ] ]), 1, 0)[0...-9]) }
    log = open
    8.times { add(log, "c" * 60) } # the first segment is full and closed now
    log.close
    expect(open.end_offset).to eq(9)
  end

  it "doesn't believe a last batch that is long enough but wrong" do
    log = open
    2.times { |i| add(log, "v#{i}") }
    log.close
    bytes = File.binread(files.last)
    bytes.setbyte(-1, 0)
    File.binwrite(files.last, bytes)
    expect(open.end_offset).to eq(1)
  end

  it "doesn't open with something missing in the middle" do
    log = open
    30.times { |i| add(log, "v#{i}" * 10) }
    log.close
    File.truncate(files[1], File.size(files[1]) - 5)
    expect { open }.to raise_error(described_class::Damaged, /broken/)
    File.delete(files[1])
    expect { open }.to raise_error(described_class::Damaged, /follow/)
  end

  it "forgets the end, and what it knew from there" do
    log = open
    20.times { |i| add(log, "a#{i}" * 10, "b#{i}", epoch: i / 5, producer: 7, sequence: i * 2) }
    expect(log.epochs).to eq([ [ 0, 0 ], [ 1, 10 ], [ 2, 20 ], [ 3, 30 ] ])
    expect([ log.end_of_epoch(1), log.end_of_epoch(9), log.epoch_at(19), log.epoch_at(20) ]).to eq([ [ 1, 20 ], [ 3, 40 ], 1, 2 ])
    log.truncate(23) # in the middle of a batch
    expect([ log.end_offset, log.last_epoch, log.producers ]).to eq([ 22, 2, { 7 => [ 20, 2, 20 ] } ])
    add(log, "c", epoch: 5)
    log.truncate(20)
    expect([ log.end_offset, log.epochs.last, values(log.read(18, 999)) ]).to eq([ 20, [ 1, 10 ], [ "a9" * 10, "b9" ] ])
    log.reset(100)
    expect([ log.start_offset, log.end_offset, log.last_epoch, files.size ]).to eq([ 100, 100, nil, 1 ])
    add(log, "x")
    log.close
    expect([ open.start_offset, open.end_offset ]).to eq([ 100, 101 ])
  end

  it "deletes old segments, but nothing that isn't committed" do
    log = open
    40.times { |i| add(log, "v#{i}" * 10, time: i) }
    before = files.size
    log.clean(bytes: 1, older_than: nil, committed: 0)
    expect(files.size).to eq(before)
    log.clean(bytes: 1500, older_than: nil, committed: 40)
    expect(log.size).to be_between(1500, 2100)
    log.clean(bytes: nil, older_than: 39, committed: 40)
    expect([ files.size, log.end_offset ]).to eq([ 1, 40 ])
    expect { log.read(0, 10) }.to raise_error(MiniKafka::Refused)
  end

  it "leaves nothing behind when the disk is full" do
    log = open
    add(log, "a")
    allow_any_instance_of(File).to receive(:pwrite).and_wrap_original { |original, bytes, at| original.call(bytes[0, 10], at) }
    expect { add(log, "b") }.to raise_error(Errno::ENOSPC)
    expect(File.size(files.last)).to eq(log.size)
    RSpec::Mocks.space.reset_all
    add(log, "c")
    expect(values(log.read(0, 999))).to eq(%w[a c])
  end
end
