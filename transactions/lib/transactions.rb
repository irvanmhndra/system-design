require "fileutils"
require "json"
require "securerandom"
require "set"
require "socket"
require "zlib"

# A bank cut into shards, and two ways to move money between them: two-phase commit
# and sagas.
module Transactions
  ACCOUNTS = Array.new(30) { |i| format("A%02d", i) }.freeze
  CLOSED = %w[A07 A17 A27].freeze # money may leave and come back, but not arrive
  START = 1000
  TOTAL = ACCOUNTS.size * START

  # Said to whoever asked. The code says what to do next.
  class Refused < StandardError
    attr_reader :code

    def initialize(code, message = code.tr("_", " "))
      super(message)
      @code = code
    end
  end

  # The other side doesn't answer. Whatever was asked may or may not have happened.
  class Unreachable < StandardError; end

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  def self.shard_of(account, shards) = account[1..].to_i % shards
end

%w[journal shard coordinator books wire service client].each { |file| require_relative "transactions/#{file}" }
