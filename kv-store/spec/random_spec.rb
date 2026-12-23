# Everything at once, in random order: people add items to carts while nodes crash,
# the network splits, a disk is lost, and nodes join and leave.
#
# There's one rule. Whoever was told "saved" finds the item in the end.
#
#   ROUNDS=100 bundle exec rspec spec/random_spec.rb
RSpec.describe "Random trouble" do
  def available = @cluster.nodes.keys

  def add_item(cart, item)
    node = @cluster[available.sample].coordinator
    # Sometimes people work with something they read long ago.
    @seen[cart] = nil if rand < 0.7
    @seen[cart] ||= node.read(cart, r: rand(1..2)).then { |record| [ record.values.flatten, record.context ] }
    items, context = @seen[cart]
    node.write(cart, value: (items | [ item ]).sort, context:, w: 2, strict: rand < 0.3)
    @saved[cart] << item
  rescue KvStore::NotEnoughReplicas, KvStore::TooManySiblings
    @seen[cart] = nil # not saved, or maybe saved: nobody was promised anything
  end

  def trouble
    down = @ids - available
    case rand(8)
    when 0, 1 then @cluster.crash(available.sample) if down.size < 2
    when 2, 3 then @cluster.start(down.sample) if down.any?
    when 4 then available.shuffle.then { |ids| @cluster.split(ids.first(2), ids.drop(2)) }
    when 5 then @cluster.heal
    when 6
      @ids << "n6" if down.empty? && @ids.size == 5 && @cluster.add("n6")
    when 7
      id = available.sample
      if down.empty? && !@lost_disk
        @lost_disk = true
        table = @cluster[(available - [ id ]).first].membership.table
        @cluster.finish
        @cluster.wipe(id)
        @cluster.start(id).membership.merge(table)
        @cluster[id].membership.start_heartbeat((@cluster.now * 1000).to_i)
      elsif @ids.size == 6
        @cluster[id].leave
      end
    end
  rescue KvStore::BadRequest, KvStore::Unreachable
    nil # not possible right now
  end

  Integer(ENV.fetch("ROUNDS", 10)).times do |round|
    it "never loses a saved item (round #{round + 1})" do
      @cluster = SimulatedCluster.new(@dir)
      @ids = available
      @saved = Hash.new { |hash, key| hash[key] = [] }
      @seen = {}
      @lost_disk = false

      150.times do |item|
        add_item("cart#{rand(6)}", item)
        trouble if rand < 0.25
        @cluster.run(rand(0.5..3)) if rand < 0.4
      end

      (@ids - available).each { |id| @cluster.start(id) }
      @cluster.heal
      @cluster.run(60)
      @cluster.finish

      expect(@saved.values.sum(&:size)).to be > 50
      @saved.each do |cart, items|
        owners = @cluster.owners(cart)
        expect(@cluster.holders(cart)).to eq(owners.sort), "#{cart} is on #{@cluster.holders(cart)}, not #{owners}"
        copies = owners.map { |id| @cluster[id].record(cart) }
        expect(copies.uniq(&:digest).size).to eq(1), "the copies of #{cart} differ"
        expect(items - copies.first.values.flatten).to be_empty
      end
    end
  end
end
