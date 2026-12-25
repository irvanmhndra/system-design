require "json"
require "pg"
require "rack"
require "redis-client"
require "securerandom"
require "time"
require "zlib"

module Leaderboard
  class Invalid < StandardError; end
  # Redis is empty or away. The points are safe, the ranks come back after a rebuild.
  class Unavailable < StandardError; end
end

require_relative "leaderboard/value"
require_relative "leaderboard/periods"
require_relative "leaderboard/store"
require_relative "leaderboard/ranks"
require_relative "leaderboard/service"
require_relative "leaderboard/api"
