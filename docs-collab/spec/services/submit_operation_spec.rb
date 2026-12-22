require "rails_helper"

RSpec.describe SubmitOperation do
  before { submit([ "hello" ]) }

  it "moves a late change past what others did meanwhile" do
    submit([ "oh, ", 5 ])
    expect(submit([ 5, "!" ], base: 1).ops).to eq([ 9, "!" ])
    expect(document.reload).to have_attributes(content: "oh, hello!", revision: 3)
  end

  it "applies a repeated request once" do
    same = tab
    first = submit([ 5, "!" ], base: 1, **same)
    submit([ 6, "?" ])
    expect(submit([ 5, "!" ], base: 1, **same)).to eq(first)
    expect(document.reload.content).to eq("hello!?")
  end

  it "loses nothing when 8 people type at once" do
    users = Array.new(8) { |i| user("u#{i}") }
    id = document.id
    results = race(8) do |i|
      5.times.map { |n| described_class.call(document: Document.find(id), user: users[i], base_revision: 1, ops: [ 5, "<#{i}#{n}>" ], **tab).revision }
    end
    expect(results.flatten.sort).to eq((2..41).to_a)
    content = document.reload.content
    expect(content.scan(/<\d\d>/).uniq.size).to eq(40)
    expect(document.content_at(41)).to eq(content)
  end

  it "applies the same request once, also when both arrive together" do
    same = tab
    document
    ana
    results = race(4) { described_class.call(document: @document, user: @document.owner, base_revision: 1, ops: [ 5, "!" ], **same) }
    expect(results.map(&:revision).uniq).to eq([ 2 ])
    expect(document.reload.content).to eq("hello!")
  end

  it "keeps history, with snapshots to get there quickly" do
    stub_const("Snapshot::EVERY", 3)
    texts = [ "", "hello" ] + (2..8).map { |n| submit([ n.to_s, document.reload.content.length ]) && document.reload.content }
    expect(Snapshot.pluck(:revision)).to eq([ 3, 6 ])
    expect((0..8).map { |n| document.content_at(n) }).to eq(texts)
    Operation.where(revision: ..6).delete_all # 7 and 8 only need the snapshot
    expect(document.content_at(8)).to eq(texts.last)
  end

  it "refuses what doesn't fit" do
    expect { submit([ 4 ]) }.to raise_error(AppError, /5/)
    expect { submit([ 5 ], base: 9) }.to raise_error(AppError, /doesn't exist/)
    stub_const("#{described_class}::MAX_LENGTH", 6)
    expect { submit([ 5, "ab" ]) }.to raise_error(AppError, /at most/)
    submit([ 5, "a" ])
    stub_const("#{described_class}::MAX_BEHIND", 0)
    expect { submit([ 5 ], base: 1) }.to raise_error(AppError, /load the document again/)
    expect(document.reload.revision).to eq(2)
  end

  it "announces small changes whole and big ones by number" do
    messages = []
    allow(ActionCable.server).to receive(:broadcast) { |_, message| messages << message }
    submit([ 5, "!" ])
    submit([ 6, "🥚" * 2000 ])
    expect(messages.first).to include(type: "operation", revision: 2, ops: [ 5, "!" ])
    expect(messages.last).to eq({ type: "operation", revision: 3 })
  end

  it "saves the change even if nobody can be told" do
    allow(ActionCable.server).to receive(:broadcast).and_raise(PG::ConnectionBad)
    submit([ 5, "!" ])
    expect(document.reload.content).to eq("hello!")
  end
end
