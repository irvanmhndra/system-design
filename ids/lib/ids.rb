require "json"
require "time"
require "pg"
require "rack"
require "securerandom"

module Ids
  # Nothing to give out right now. Ask another server, or this one a bit later.
  class Unavailable < StandardError; end
  class ClockBehind < Unavailable; end
  class OutsideLease < Unavailable; end
end

require_relative "ids/layout"
require_relative "ids/snowflake"
require_relative "ids/registry"
require_relative "ids/worker"
require_relative "ids/blocks"
require_relative "ids/uuid7"
require_relative "ids/api"
