require "digest"
require "fileutils"
require "json"
require "securerandom"
require "uri"
require "zlib"

# A small stock exchange. All money is whole rupiah, all quantities whole shares.
module Exchange
  SYMBOLS = %w[KOPI SATE BATIK].freeze
  MAX_PRICE = 1_000_000_000
  MAX_QUANTITY = 1_000_000

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

%w[book engine journal snapshot sequencer api].each { |file| require_relative "exchange/#{file}" }
