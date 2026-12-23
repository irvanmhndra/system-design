# What every part agrees on: settings, Redis, time.
module Limits
  Settings = Struct.new(:redis_url, :redis_timeout, :prefix, :rules_file, :reload_seconds, :instances, :breaker_failures, :breaker_seconds,
                        :lease_seconds, :memory, keyword_init: true)

  class << self
    attr_accessor :settings

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
