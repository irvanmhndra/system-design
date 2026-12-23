# Answers "what starts with this?": finds the shards, asks them, merges, filters.
#
# It never waits for Postgres. What it needs from there (the active version, the
# nodes, the blocked words) is a copy in memory, refreshed twice a second by one
# request while the others go on with the old copy. When Postgres is down, the
# last copy simply stays.
class Gateway
  Result = Data.define(:version, :suggestions, :complete)
  View = Data.define(:version, :layout, :nodes, :blocklist)

  def self.instance = @instance ||= new

  attr_reader :client, :cache

  def initialize
    @client = ShardClient.new
    @cache = LruCache.new(Typeahead.settings.cache_entries)
    @refreshing = Mutex.new
    @refreshed_at = nil
  end

  def suggest(prefix, limit)
    view = current
    return Result.new(version: nil, suggestions: [], complete: false) unless view.version # nothing was built yet

    rows, complete = rows(view, prefix)
    unless complete
      # Two versions may have gone by since our copy: look again, once.
      newer = refresh
      if newer.version != view.version
        view = newer
        rows, complete = rows(view, prefix)
      end
    end
    # Filtered after the cache, so that a blocked word goes at once. The nodes
    # send more than anybody asks for, so there are others to take its place.
    texts = rows.map(&:first).reject { |text| view.blocklist.blocked?(text) }
    Result.new(version: view.version, suggestions: texts.first(limit), complete:)
  end

  # When a shard is away, many requests want this at once: one does it for all.
  def refresh
    before = @refreshed_at
    @refreshing.synchronize { before == @refreshed_at ? load_view : @view }
  end

  private

  def current
    return refresh unless @view

    if Typeahead.now - @refreshed_at > Typeahead.settings.refresh_seconds && @refreshing.try_lock
      begin
        load_view
      ensure
        @refreshing.unlock
      end
    end
    @view
  end

  def load_view
    ActiveRecord::Base.uncached do
      version = Serving.row.active_id
      layout = version == @view&.version ? @view&.layout : Layout.new(Snapshot.find(version).shards.pluck("from"))
      nodes = Node.live.pluck(:shard, :address).group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
      @view = View.new(version:, layout:, nodes:, blocklist: Blocklist.current)
    end
  rescue ActiveRecord::ActiveRecordError => e
    raise unless @view

    Rails.logger.warn("gateway: going on with the last view: #{e.class}")
    @view
  ensure
    @refreshed_at = Typeahead.now
  end

  # The version is part of the key, so a new version starts with an empty cache,
  # and the entries of the old one fall out by themselves.
  def rows(view, prefix)
    key = [ view.version, prefix ]
    if (hit = @cache[key])
      return [ hit, true ]
    end

    shards = view.layout.for(prefix)
    answers = @client.ask(shards.to_h { |shard| [ shard, view.nodes.fetch(shard, []) ] },
                          version: view.version, prefix:, limit: Typeahead.settings.top)
    rows = answers.values.flatten(1).sort_by { |text, score| [ -score, text.b ] }.first(Typeahead.settings.top)
    complete = answers.size == shards.size
    @cache[key] = rows.freeze if complete # half an answer must not stay
    [ rows, complete ]
  end
end
