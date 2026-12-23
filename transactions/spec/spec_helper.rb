require "tmpdir"
require_relative "../lib/transactions"

RSpec.configure do |config|
  config.disable_monkey_patching!
  config.order = :random
  Kernel.srand config.seed
  config.around do |example|
    Dir.mktmpdir("transactions") do |dir|
      @dir = dir
      example.run
    end
  end
end
