require "fileutils"
require "json"
require "set"
require "socket"
require "zlib"

# Video on demand for three regions: a catalog that changes slowly, caches inside the
# viewers' networks filled every night, steering that tells each player where to go,
# and players that choose their quality and switch caches without stopping.
module Flix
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

  # For moments that must mean the same after a restart.
  def self.clock = Time.now.to_f

  # Rendezvous hashing: every caller ranks the same names the same way for a key, and
  # removing a name moves only the keys that ranked it first.
  def self.rank(key, names) = names.sort_by { |name| [ -Zlib.crc32("#{key}/#{name}"), name ] }
end

%w[catalog edge steering player bookmarks world journal http edge_app control_app viewers].each { |file| require_relative "flix/#{file}" }
