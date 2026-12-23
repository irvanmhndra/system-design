# What every part of the app agrees on: the settings, and what a phrase looks like.
module Typeahead
  MAX_LENGTH = 60 # characters

  Settings = Struct.new(:snapshot_dir, :shards, :top, :max_phrases, :min_count, :half_life_hours, :keep_days, :keep_snapshots,
                        :build_seconds, :min_size_ratio, :load_seconds, :node_ttl, :refresh_seconds, :hedge_ms, :timeout_ms,
                        :cache_entries, :dedup_seconds, :redis_url, :prefix, :admin_token, keyword_init: true)

  class << self
    attr_accessor :settings

    def redis = @redis ||= RedisClient.config(url: settings.redis_url).new_pool(size: Integer(ENV.fetch("REDIS_POOL", 20)), timeout: 2)
    def key(*parts) = "#{settings.prefix}#{parts.join(':')}"

    # What people type, made comparable: "  New   YORK" and "new york" are one
    # phrase. A trailing space stays: after "new " the next word begins, so
    # "newspaper" no longer fits.
    def prefix(text) = text.unicode_normalize(:nfkc).downcase.gsub(/[[:space:][:cntrl:]]+/, " ").lstrip

    def phrase(text) = prefix(text).rstrip

    def now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end
end
