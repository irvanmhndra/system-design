require_relative "spec_helper"

RSpec.describe Storage::Erasure do
  let(:erasure) { described_class.new(4, 2) }

  it "gives everything back from any 4 of 6 pieces" do
    [ 0, 1, 3, 4, 5, 999, 4096 ].each do |size|
      bytes = SecureRandom.bytes(size)
      pieces = erasure.encode(bytes)
      expect(pieces.map(&:bytesize).uniq.size).to eq(1)
      (0...6).to_a.combination(4) { |left| expect(erasure.decode(left.to_h { [ it, pieces[it] ] }, size)).to eq(bytes) }
    end
  end

  it "makes any lost piece again" do
    pieces = erasure.encode(SecureRandom.bytes(1000))
    6.times do |lost|
      left = (0...6).to_a.-([ lost ]).sample(4)
      expect(erasure.rebuild(lost, left.to_h { [ it, pieces[it] ] })).to eq(pieces[lost])
    end
  end

  it "works with all bytes and other shapes" do
    bytes = (0..255).to_a.pack("C*") * 3
    [ [ 1, 1 ], [ 2, 1 ], [ 3, 3 ], [ 10, 4 ] ].each do |data, parity|
      erasure = described_class.new(data, parity)
      pieces = erasure.encode(bytes)
      left = (0...data + parity).to_a.sample(data)
      expect(erasure.decode(left.to_h { [ it, pieces[it] ] }, bytes.bytesize)).to eq(bytes)
    end
  end

  it "multiplies like the textbook" do
    slow = lambda do |a, b|
      product = 0
      8.times { product ^= a << it if b[it] == 1 }
      14.downto(8) { product ^= 0x11d << it - 8 if product[it] == 1 }
      product
    end
    200.times do
      a, b = rand(256), rand(256)
      expect(described_class.multiply(a, b)).to eq(slow.(a, b))
    end
    (1..255).each { expect(described_class.multiply(it, described_class.invert(it))).to eq(1) }
  end

  it "refuses to guess from 3 pieces" do
    pieces = erasure.encode("hello world")
    expect { erasure.decode({ 0 => pieces[0], 1 => pieces[1], 4 => pieces[4] }, 11) }.to raise_error(Storage::Unavailable)
  end
end
