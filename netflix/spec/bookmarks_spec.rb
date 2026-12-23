RSpec.describe Flix::Bookmarks do
  let(:journal) { Flix::Journal::Memory.new }
  subject(:marks) { described_class.new(journal) }

  it "keeps the newest position by the player's clock, not the last to arrive" do
    marks.save("ana", "t001", 30, at: 100, device: "tv")
    expect(marks.save("ana", "t001", 12, at: 90, device: "phone")).to be(false) # late, older
    expect(marks.at("ana", "t001")).to eq(30.0)
    marks.save("ana", "t001", 40, at: 110, device: "phone")
    expect(marks.at("ana", "t001")).to eq(40.0)
  end

  it "breaks a tie on time the same way everywhere" do
    marks.save("ana", "t001", 30, at: 100, device: "phone")
    marks.save("ana", "t001", 20, at: 100, device: "tv")
    marks.save("ana", "t001", 25, at: 100, device: "laptop")
    expect(marks.at("ana", "t001")).to eq(20.0)
  end

  it "remembers after a restart, and continues only what was started and not finished" do
    marks.save("ana", "t001", 30, at: 1, device: "tv")
    marks.save("ana", "t002", 59, at: 2, device: "tv") # finished
    marks.save("ana", "t003", 2, at: 3, device: "tv") # barely started
    marks.save("ana", "t004", 10, at: 4, device: "tv")
    again = described_class.new(journal)
    expect(again.continuing("ana").map { |mark| mark["title"] }).to eq(%w[t004 t001])
    expect(again.watched("ana")).to eq(%w[t004 t003 t002 t001])
    expect(again.continuing("bob")).to eq([])
  end

  it "refuses titles that don't exist, and keeps positions inside the title" do
    expect { marks.save("ana", "t999", 1, at: 1, device: "tv") }.to raise_error(Flix::Refused)
    marks.save("ana", "t001", 500, at: 1, device: "tv")
    expect(marks.at("ana", "t001")).to eq(60.0)
  end
end

RSpec.describe Flix::Rows do
  it "recommends what the same profiles watched, most often first, leaving out what was seen" do
    histories = { "a" => %w[t001 t002 t003], "b" => %w[t001 t002], "c" => %w[t001 t004], "d" => %w[t005] }
    together = described_class.together(histories)
    expect(described_class.because("t001", together, Set["t001"])).to eq(%w[t002 t003 t004])
    expect(described_class.because("t001", together, Set["t001", "t002"])).to eq(%w[t003 t004])
    expect(described_class.because("t009", together, Set[])).to eq([])
  end
end
