module Storage
  # Goes round in the background: makes lost shards again and takes out the trash.
  class Keeper
    # trash: how long deleted bytes stay. A download that has begun may still need them.
    def initialize(catalog, shards, trash: 3600, writing: 86_400, uploads: 7 * 86_400)
      @catalog, @shards = catalog, shards
      @ages = { trash:, writing:, uploads: }
    end

    # Reads every shard. dead: names of nodes that won't come back. A node that only
    # doesn't answer is left alone: a restart is no reason to copy a whole disk.
    def repair(dead: [])
      counts = Hash.new(0)
      @catalog.each_stripe do |stripes|
        fine = check(stripes, dead)
        stripes.each do |stripe|
          bad = stripe.ids.each_index.select { |index| fine[index_of(stripe, index)] == false }
          bad.each { |index| counts[restore(stripe, index, bad, dead)] += 1 }
        end
      end
      counts
    end

    def take_out_trash
      @catalog.expire(writing: @ages[:writing], uploads: @ages[:uploads])
      @catalog.enum_for(:each_trash, older_than: @ages[:trash]).count { |blob| purge(blob) }
    end

    private

    def index_of(stripe, index) = [ stripe.nodes[index], stripe.ids[index] ]

    # { [node, id] => true or false }, and nothing for nodes that don't answer.
    def check(stripes, dead)
      wanted = stripes.flat_map { |stripe| stripe.nodes.zip(stripe.ids) }.group_by(&:first)
      wanted.each_with_object({}) do |(name, pairs), result|
        ids = pairs.map(&:last)
        there = dead.include?(name) || !@shards.nodes.key?(name) ? [] : @shards.nodes[name].check(ids)
        ids.each { |id| result[[ name, id ]] = there.include?(id) }
      rescue Unavailable
        next
      end
    end

    # A new id on another node, then the catalog, and only then is the old one garbage.
    def restore(stripe, index, bad, dead)
      piece = @shards.erasure.rebuild(index, @shards.collect(stripe, besides: bad))
      stripe = @catalog.stripes([ stripe.blob ]).find { it.number == stripe.number } or return :gone
      old_id, old_node = stripe.ids[index], stripe.nodes[index]
      id, name = SecureRandom.bytes(16), @shards.choose(1, besides: stripe.nodes + dead)[0]
      return :no_room unless name

      @shards.nodes[name].put(id, piece)
      if @catalog.move_shard(stripe, index, id, name)
        @shards.nodes[old_node]&.delete([ old_id ]) unless dead.include?(old_node)
        :restored
      else
        @shards.nodes[name].delete([ id ]) # deleted by its owner in the meantime
        :gone
      end
    rescue Unavailable
      :failed
    end

    # The catalog forgets a blob when all nodes have. One that is away keeps it in the
    # trash, and we ask again in the next round.
    def purge(blob)
      stripes = @catalog.stripes([ blob ])
      stripes.flat_map { |stripe| stripe.nodes.zip(stripe.ids) }.group_by(&:first).each do |name, pairs|
        @shards.nodes[name]&.delete(pairs.map(&:last))
      end
      @catalog.forget(blob)
      true
    rescue Unavailable
      false
    end
  end
end
