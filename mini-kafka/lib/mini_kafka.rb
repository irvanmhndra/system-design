require "digest"
require "fileutils"
require "json"
require "monitor"
require "securerandom"
require "socket"
require "zlib"

# A small Kafka: topics made of partitions, each one a log that several brokers copy.
module MiniKafka
  OFFSETS = "__offsets".freeze # where consumer groups write down how far they are

  # Said to a client. The code tells it what to do next.
  class Refused < StandardError
    attr_reader :code

    def initialize(code, message = code.tr("_", " "))
      super(message)
      @code = code
    end
  end

  def self.now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
end

%w[batch log partition state wire controller groups broker cluster producer consumer].each { |file| require_relative "mini_kafka/#{file}" }
