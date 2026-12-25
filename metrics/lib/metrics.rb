require "fileutils"
require "json"
require "net/http"
require "rack"
require "zlib"

module Metrics
  class Invalid < StandardError; end
end

require_relative "metrics/chunk"
require_relative "metrics/labels"
require_relative "metrics/wal"
require_relative "metrics/block"
require_relative "metrics/store"
require_relative "metrics/query"
require_relative "metrics/text"
require_relative "metrics/scraper"
require_relative "metrics/alerts"
require_relative "metrics/api"
