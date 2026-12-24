RSpec.describe "Recovery" do
  let(:journal) { File.join(@dir, "journal") }

  def start(sync: false, **) = Exchange::Sequencer.new(@dir, sync:, **)

  # Runs a sequencer for the block and closes it. Returns its last state.
  def session(**)
    sequencer = start(**)
    yield sequencer if block_given?
    sequencer.close
    sequencer.engine.fingerprint
  end

  def open(sequencer, name) = sequencer.submit({ "do" => "open", "name" => name, "digest" => SecureRandom.hex })["id"]
  def order(sequencer, account, side, quantity, price, client_id: nil)
    sequencer.submit({ "do" => "place", "account" => account, "symbol" => "KOPI", "side" => side, "kind" => "limit", "price" => price, "quantity" => quantity, "client_id" => client_id })
  end

  def busy_day(sequencer, count = 200)
    people = Array.new(4) { |i| open(sequencer, "p#{i}") }
    count.times { order(sequencer, people.sample, %w[buy sell].sample, rand(1..9), rand(95..105)) }
  end

  it "comes back as it was, from the journal alone" do
    before = session { |sequencer| busy_day(sequencer) }
    sequencer = start
    expect([ sequencer.engine.fingerprint, sequencer.replayed ]).to eq([ before, 204 ])
    sequencer.close
  end

  it "comes back faster from a snapshot, and to the same" do
    session { |sequencer| busy_day(sequencer) }
    path = Exchange::Snapshot.take(@dir)
    before = session { |sequencer| busy_day(sequencer, 10) }
    engine, _, replayed = Exchange::Snapshot.recover(@dir)
    expect([ engine.fingerprint, replayed ]).to eq([ before, 14 ])
    expect(Exchange::Snapshot.recover(@dir, use: false)[0].fingerprint).to eq(before)

    # A broken snapshot is only slower.
    File.write(path, File.read(path).sub("position", "Position"))
    engine, _, replayed = Exchange::Snapshot.recover(@dir)
    expect([ engine.fingerprint, replayed ]).to eq([ before, 218 ])
  end

  it "doesn't believe a snapshot that knows more than the journal" do
    session { |sequencer| busy_day(sequencer, 20) }
    short = File.size(journal)
    session { |sequencer| busy_day(sequencer, 20) }
    Exchange::Snapshot.take(@dir)
    File.truncate(journal, short) # the power failed before the disk had the rest
    expect(Exchange::Snapshot.recover(@dir)[0].sequence).to eq(24)
    session { |sequencer| busy_day(sequencer, 30) } # the same numbers again, for other commands
    expect(Exchange::Snapshot.recover(@dir)[0].fingerprint).to eq(Exchange::Snapshot.recover(@dir, use: false)[0].fingerprint)
  end

  it "doesn't believe a snapshot of another history that is just as long" do
    session { |sequencer| open(sequencer, "Ann") }
    short = File.size(journal)
    session { |sequencer| open(sequencer, "Bob") }
    Exchange::Snapshot.take(@dir)
    long = File.size(journal)
    File.truncate(journal, short) # the power failed before the disk had Bob
    session { |sequencer| open(sequencer, "Eve") }
    expect(File.size(journal)).to eq(long) # same number, same place, somebody else
    expect(Exchange::Snapshot.recover(@dir)[0].accounts[2].name).to eq("Eve")
  end

  it "keeps the last two snapshots" do
    session { |sequencer| busy_day(sequencer, 5) }
    4.times do
      session { |sequencer| busy_day(sequencer, 5) }
      Exchange::Snapshot.take(@dir)
    end
    expect(Exchange::Snapshot.all(@dir).size).to eq(2)
  end

  it "drops half a line at the end, wherever it was cut" do
    session { |sequencer| busy_day(sequencer, 3) }
    whole = File.binread(journal)
    last = whole.lines.last.bytesize
    [ 1, 2, 9, 20, last - 1 ].each do |missing|
      File.binwrite(journal, whole[0...-missing])
      sequencer = start
      expect(sequencer.engine.sequence).to eq(6)
      open(sequencer, "new")
      sequencer.close
      expect(session).to be_a(String)
      expect(File.binread(journal)).to start_with(whole[0...-last])
    end
  end

  it "doesn't start when something in the middle is broken" do
    session { |sequencer| busy_day(sequencer, 10) }
    text = File.binread(journal)
    text.setbyte(300, text.getbyte(300) ^ 1)
    File.binwrite(journal, text)
    expect { start }.to raise_error(Exchange::Journal::Damaged)
    expect(File.binread(journal)).to eq(text) # and nothing was cut off
  end

  it "doesn't start when a command is missing" do
    session { |sequencer| busy_day(sequencer, 10) }
    lines = File.binread(journal).lines
    lines.delete_at(5)
    File.binwrite(journal, lines.join)
    expect { start }.to raise_error(ArgumentError, "expected 6, got 7")
  end

  it "can be read while somebody writes" do
    session { |sequencer| busy_day(sequencer, 3) }
    lines = File.binread(journal).lines
    File.binwrite(journal, lines[0, 4].join + lines[4][0, 30])
    allow(Exchange::Journal).to receive(:parse).and_wrap_original do |original, line|
      # Just now the rest arrives.
      File.open(journal, "ab") { |file| file.write(lines[4][30..], *lines[5..]) } unless line.end_with?("\n")
      original.call(line)
    end
    expect(Exchange::Journal.read(journal)).to eq(lines[0, 4].sum(&:bytesize))
  end

  it "leaves nothing of the broken end behind" do
    session { |sequencer| busy_day(sequencer, 3) }
    size = File.size(journal)
    File.open(journal, "a") { |file| file.write("x" * 5000) }
    session
    expect(File.size(journal)).to eq(size)
  end

  it "answers after the disk has it" do
    steps = []
    allow_any_instance_of(Exchange::Journal).to receive(:to_disk) { steps << :disk }
    allow_any_instance_of(Exchange::Engine).to receive(:apply).and_wrap_original { |original, command| (steps << :apply) && original.call(command) }
    sequencer = start(sync: true)
    open(sequencer, "Ann")
    sequencer.close
    expect(steps).to eq(%i[disk apply])
  end

  it "lets only one work on a journal" do
    session do
      expect { start }.to raise_error(Exchange::Sequencer::Busy)
    end
    session
  end

  it "answers only what is on the disk, and stops when the disk fails" do
    failure = Queue.new
    sequencer = start(on_failure: ->(error) { failure << error })
    ann = open(sequencer, "Ann")
    allow_any_instance_of(Exchange::Journal).to receive(:append).and_raise(Errno::ENOSPC)
    expect { sequencer.submit({ "do" => "cancel", "account" => ann, "order" => 1 }, seconds: 0.1) }.to raise_error(Exchange::Sequencer::Unknown)
    expect(failure.pop(timeout: 1)).to be_a(Errno::ENOSPC)
    expect(sequencer.engine.sequence).to eq(1)
  end

  it "writes many commands at once" do
    calls = []
    slow = Queue.new
    allow_any_instance_of(Exchange::Journal).to receive(:append).and_wrap_original do |original, commands|
      calls << commands.size
      slow.pop if calls.size == 1
      original.call(commands)
    end
    session do |sequencer|
      threads = Array.new(30) { |i| Thread.new { open(sequencer, "p#{i}") } }
      sleep 0.01 until threads.count(&:stop?) == 30 && calls.any?
      slow << true
      expect(threads.map(&:value).sort).to eq((1..30).to_a)
    end
    expect(calls.size).to be <= 3
  end

  it "says no at once when too many wait" do
    stub_const("Exchange::Sequencer::WAITING", 2)
    session do |sequencer|
      gate = Queue.new
      threads = [ Thread.new { sequencer.read { gate.pop } } ]
      sleep 0.01 until threads[0].stop?
      sleep 0.05
      threads += Array.new(2) { Thread.new { sequencer.read { 1 } } }
      sleep 0.05
      expect { sequencer.read { 1 } }.to raise_error(Exchange::Sequencer::Full)
      gate << 1
      expect(threads.map(&:value)).to eq([ 1, 1, 1 ])
    end
  end

  it "never lets the time go back" do
    times = [ 100, 50, 200 ]
    session(clock: -> { times.shift }) { |sequencer| 3.times { open(sequencer, "x") } }
    at = []
    Exchange::Journal.read(journal) { |command, _| at << command["at"] }
    expect(at).to eq([ 100, 100, 200 ])
  end
end
