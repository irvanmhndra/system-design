require "tmpdir"
require_relative "../lib/kv_store"
require_relative "support/simulated_cluster"

RSpec.configure do |config|
  config.disable_monkey_patching!
  config.order = :random
  Kernel.srand config.seed
  config.around do |example|
    Dir.mktmpdir("kv") do |dir|
      @dir = dir
      example.run
    end
  end
end
