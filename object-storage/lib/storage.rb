require "digest"
require "fileutils"
require "json"
require "net/http"
require "pg"
require "rack"
require "securerandom"
require "time"
require "zlib"

module Storage
  class NotFound < StandardError; end
  class Invalid < StandardError; end
  class Corrupt < StandardError; end
  # Too many nodes are away to do this safely. Nothing was changed, try again later.
  class Unavailable < StandardError; end
end

require_relative "storage/erasure"
require_relative "storage/volume"
require_relative "storage/node"
require_relative "storage/node_http"
require_relative "storage/catalog"
require_relative "storage/shards"
require_relative "storage/gateway"
require_relative "storage/keeper"
require_relative "storage/api"
