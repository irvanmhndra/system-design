require "digest"
require "fileutils"
require "json"
require "securerandom"
require "set"
require "socket"
require "zlib"

# Several machines that agree on one log, as long as most of them are there.
module Raft
  # Said to a client. The code says what to do next; leader is where to ask instead.
  class Refused < StandardError
    attr_reader :code, :leader

    def initialize(code, message = code.tr("_", " "), leader: nil)
      super(message)
      @code = code
      @leader = leader
    end
  end

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

%w[storage node store checker wire server client].each { |file| require_relative "raft/#{file}" }
