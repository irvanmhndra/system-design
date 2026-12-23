RSpec.describe Rides::Breaker do
  subject(:breaker) { described_class.new(rest: 1.0, clock: -> { @now }) }

  before { @now = 10.0 }

  it "leaves a failing side alone for a while, then tries it again" do
    expect { breaker.call { raise IOError, "down" } }.to raise_error(IOError, "down")
    expect { breaker.call { :never } }.to raise_error(IOError, /resting/)
    @now += 1.1
    expect(breaker.call { :back }).to eq(:back)
    expect(breaker.call { :still }).to eq(:still)
  end

  it "doesn't count its own refusals as new failures" do
    expect { breaker.call { raise IOError } }.to raise_error(IOError)
    5.times { @now += 0.3 and (breaker.call { :never } rescue nil) }
    expect(breaker.call { :back }).to eq(:back) # 1.5 s after the only real failure
  end
end
