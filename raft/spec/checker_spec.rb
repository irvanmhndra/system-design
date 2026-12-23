RSpec.describe Raft::Checker do
  Op = Raft::Checker::Op

  def write(value, call, ret) = Op.new(:write, value, nil, nil, call, ret)
  def read(value, call, ret) = Op.new(:read, nil, nil, value, call, ret)
  def cas(expect, value, ok, call, ret, seen: nil) = Op.new(:cas, value, expect, ok, call, ret, seen)
  def ok?(*ops) = described_class.linearizable?(ops)

  it "knows what may happen" do
    expect(ok?(write("a", 0, 1), read("a", 2, 3))).to be(true)
    expect(ok?(write("a", 0, 1), read(nil, 2, 3))).to be(false) # stale
    expect(ok?(write("a", 0, 5), read(nil, 1, 2), read("a", 3, 4))).to be(true) # during the write
    expect(ok?(write("a", 0, 5), read("a", 1, 2), read(nil, 3, 4))).to be(false) # and never back
    expect(ok?(write("a", 0, 10), write("b", 0, 10), read("b", 11, 12), read("a", 13, 14))).to be(false)
    expect(ok?(write("a", 0, 10), write("b", 0, 10), read("b", 5, 12), read("b", 13, 14))).to be(true)
    expect(ok?(write("a", 0, 1), read(nil, 1, 2))).to be(true) # at the same moment: still at once
  end

  it "lets an operation without an answer happen at any time, or never" do
    expect(ok?(write("a", 0, nil), read(nil, 1, 2), read("a", 10, 11))).to be(true)
    expect(ok?(write("a", 0, nil), read("a", 1, 2), read(nil, 10, 11))).to be(false)
    expect(ok?(write("a", 0, nil), read(nil, 1, 2))).to be(true)
    expect(ok?(write("a", 5, nil), read("a", 1, 2))).to be(false) # not before it was asked
  end

  it "compares and sets" do
    expect(ok?(write("a", 0, 1), cas("a", "b", true, 2, 3), read("b", 4, 5))).to be(true)
    expect(ok?(write("a", 0, 1), cas("x", "b", false, 2, 3, seen: "a"))).to be(true)
    expect(ok?(write("a", 0, 1), cas("x", "b", false, 2, 3, seen: "z"))).to be(false)
    expect(ok?(write("a", 0, 1), cas("a", "b", true, 2, 3), cas("a", "c", true, 4, 5))).to be(false)
    expect(ok?(write("a", 0, 1), cas("a", "b", nil, 2, nil), read("a", 4, 5), read("b", 6, 7))).to be(true)
  end

  it "takes the time it should" do
    random = Random.new(RSpec.configuration.seed)
    state = nil
    ops = []
    clock = 0.0
    # Eight clients at once, each operation at a random moment inside its call.
    3000.times do |i|
      call = clock + random.rand
      at = call + random.rand * 3
      kind = %i[read write write cas].sample(random:)
      op = case kind
      when :read then read(state, call, at + random.rand * 3)
      when :write then write("v#{i}", call, at + random.rand * 3).tap { state = "v#{i}" }
      else
        expect = random.rand < 0.5 ? state : "nope"
        done = expect == state
        cas(expect, "v#{i}", done, call, at + random.rand * 3, seen: done ? nil : state).tap { state = "v#{i}" if done }
      end
      ops << op
      clock = at
    end
    started = Raft.now
    expect(described_class.linearizable?(ops)).to be(true)
    expect(Raft.now - started).to be < 3
    stale = ops.each_index.select { |i| ops[i].kind == :read && ops[i].result != ops[i - 1].result }.last
    ops[stale] = read(ops[stale - 30].result, ops[stale].call, ops[stale].ret) if stale
    expect(described_class.linearizable?(ops)).to be(false)
  end
end
