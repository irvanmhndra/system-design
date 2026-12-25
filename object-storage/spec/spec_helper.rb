require "tmpdir"
require_relative "../lib/storage"

DATABASE = ENV.fetch("DATABASE_URL", "postgres://127.0.0.1/storage_test")
raise "these specs empty the database: use one that ends in _test" unless DATABASE.split("?").first.end_with?("_test")

module Helpers
  # A node that can be switched off, or be slow to forget.
  class Switch
    attr_accessor :off

    def initialize(node) = @node = node
    def name = @node.name
    %i[put get delete check stats compact].each do |method|
      define_method(method) do |*arguments|
        raise Storage::Unavailable, "#{name} is off" if off

        @node.public_send(method, *arguments)
      end
    end
  end

  def db = @db ||= PG.connect(DATABASE)
  def nodes = @nodes ||= (1..8).to_h { |n| [ "n#{n}", Switch.new(Storage::Node.new("n#{n}", File.join(@dir, "n#{n}"), volume_size: 20_000)) ] }
  def catalog = @catalog ||= Storage::Catalog.new(DATABASE)
  def shards = @shards ||= Storage::Shards.new(nodes)
  def gateway = @gateway ||= Storage::Gateway.new(catalog, shards, stripe: 1000)
  def keeper(**) = Storage::Keeper.new(catalog, shards, trash: 0, **)
  def put(key, data, bucket: "photos") = gateway.put(bucket, key, StringIO.new(data))
  def get(key, **) = gateway.get("photos", key, **)
  def shard_count = nodes.values.sum { it.stats[:shards] }
end

RSpec.configure do |config|
  config.disable_monkey_patching!
  config.order = :random
  Kernel.srand config.seed
  config.include Helpers
  config.before(:suite) { Storage::Catalog.prepare(DATABASE) }
  config.around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  end
  config.before { db.exec("SET client_min_messages = warning; TRUNCATE blobs, stripes, objects, uploads, parts CASCADE") }
  config.before { gateway } # threads in a spec must find it ready
  config.after { @db&.close }
end
