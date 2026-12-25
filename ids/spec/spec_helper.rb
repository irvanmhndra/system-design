require_relative "../lib/ids"

DATABASE = ENV.fetch("DATABASE_URL", "postgres://127.0.0.1/ids_test")
raise "these specs empty the database: use one that ends in _test" unless DATABASE.split("?").first.end_with?("_test")

module Helpers
  # A clock that does what we say. Pausing moves it on.
  class Clock
    attr_accessor :now

    def initialize(now = Ids::Layout::EPOCH + 1_000_000) = @now = now
    def call = @now
    def pause = ->(ms) { @now += ms }
  end

  def db = @db ||= PG.connect(DATABASE)
  def registry(**) = Ids::Registry.new(DATABASE, **).tap { |it| registries << it }
  def registries = @registries ||= []
  def wide = [ 0, Ids::Layout::LAST_TIME ]
end

RSpec.configure do |config|
  config.disable_monkey_patching!
  config.order = :random
  Kernel.srand config.seed
  config.include Helpers
  config.before { db.exec("SET client_min_messages = warning; DROP TABLE IF EXISTS workers, blocks") }
  config.after { [ *registries, db ].each(&:close) }
end
