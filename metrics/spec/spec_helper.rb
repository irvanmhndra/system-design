require "tmpdir"
require_relative "../lib/metrics"

module Helpers
  NAME = Metrics::Labels::NAME

  def open_store(**) = @store = Metrics::Store.new(@dir, block: 100_000, keep: 1_000_000, **)
  def store = @store || open_store
  def reopen
    store.close
    open_store
  end
  def add(time, name, value, **labels) = store.add(time, [ [ labels.transform_keys(&:to_s).merge(NAME => name), value ] ])
  def all(name, from = 0, to = 10**15, **labels) = store.read(labels.transform_keys(&:to_s).merge(NAME => name), from, to)
  def query(**) = Metrics::Query.new(**)
end

RSpec.configure do |config|
  config.disable_monkey_patching!
  config.order = :random
  Kernel.srand config.seed
  config.include Helpers
  config.around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
      @store&.close
    end
  end
end
