require "digest"
require "fileutils"
require "json"
require "securerandom"
require "zlib"

module KvStore
  # The other node didn't answer. It may be down, slow, or behind a broken
  # network. From here those three look exactly the same.
  class Unreachable < StandardError; end

  # Fewer nodes confirmed than the request asked for.
  class NotEnoughReplicas < StandardError; end

  class TooManySiblings < StandardError; end
  class BadRequest < StandardError; end

  Config = Struct.new(
    :n,               # copies of every key
    :r,               # answers a read waits for
    :w,               # confirmations a write waits for
    :down_after,      # seconds without a new heartbeat before a node counts as down
    :suspect_for,     # seconds to avoid a node after it failed to answer once
    :settle,          # seconds for news of a join or leave to reach everyone
    :tombstone_grace, # seconds to remember that a key was deleted
    :max_siblings,
    keyword_init: true
  ) do
    def self.default
      new(n: 3, r: 2, w: 2, down_after: 3, suspect_for: 1, settle: 3, tombstone_grace: 10 * 86_400, max_siblings: 50)
    end
  end
end

%w[
  entry bloom_filter wal sstable storage
  record identity position hash_tree ring membership
  coordinator repair handoff transition node
].each { |file| require_relative "kv_store/#{file}" }
