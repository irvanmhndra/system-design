RSpec.describe Transactions::Journal::Disk do
  def path = File.join(@dir, "journal")

  it "gives back what was written, and cuts only half a line at the end" do
    journal = described_class.new(path, sync: false)
    5.times { |i| journal.append({ "n" => i, "name" => "Zoë" }) }
    journal.wait
    journal.close
    whole = File.binread(path)
    File.binwrite(path, whole[0...-7])
    journal = described_class.new(path, sync: false)
    expect(journal.records.map { |record| record["n"] }).to eq([ 0, 1, 2, 3 ])
    expect(journal.records).to eq([]) # handed over once
    journal.append({ "n" => 9 })
    journal.close
    expect(described_class.new(path).records.map { |record| record["n"] }).to eq([ 0, 1, 2, 3, 9 ])
    text = File.binread(path)
    text.setbyte(14, text.getbyte(14) ^ 1) # "n":0 becomes "n":1, still good JSON
    File.binwrite(path, text)
    expect { described_class.new(path) }.to raise_error(Transactions::Journal::Damaged, /isn't the end/)
  end

  it "syncs once for everyone who waits together" do
    journal = described_class.new(path, sync: false)
    syncs = 0
    seqs = Array.new(50) { |i| journal.append({ "n" => i }) }
    journal.instance_variable_get(:@file).define_singleton_method(:fsync) { syncs += 1 }
    journal.instance_variable_set(:@sync, true)
    stub_const("RUBY_PLATFORM", "linux")
    threads = seqs.map { |seq| Thread.new { journal.wait(seq) } }
    threads.each(&:join)
    expect(syncs).to eq(1)
  end
end

RSpec.describe Transactions::Journal::Memory do
  it "forgets what nobody waited for" do
    journal = described_class.new
    journal.append({ "a" => 1 })
    journal.wait
    journal.append({ "a" => 2 })
    journal.crash!
    expect(journal.records).to eq([ { "a" => 1 } ])
  end
end
