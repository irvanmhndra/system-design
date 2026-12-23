module Nearby
  Settings = Struct.new(:redis_url, :prefix, :fresh_seconds, :offer_seconds, :search_seconds, :tick_seconds, :demo, keyword_init: true)

  class << self
    attr_accessor :settings
  end
end
