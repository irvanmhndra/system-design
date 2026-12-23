require "fileutils"
require "json"
require "securerandom"
require "set"
require "socket"
require "zlib"

# Rides in several cities at once: hexagon cells, a dispatch shard per city (two for
# Jakarta), and every trip as a durable workflow that survives the death of whoever
# runs it.
module Rides
  # Said to whoever asked. The code says what to do next.
  class Refused < StandardError
    attr_reader :code

    def initialize(code, message = code.tr("_", " "))
      super(message)
      @code = code
    end
  end

  # For measuring how long something takes, in one process.
  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)

  # For moments that must mean the same after a restart, like when a timer fires.
  def self.clock = Time.now.to_f
end

%w[hex map dispatch wallet journal workflow engine trip city check wire service breaker servers].each { |file| require_relative "rides/#{file}" }
