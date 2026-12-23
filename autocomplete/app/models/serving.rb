# The one row that says which version answers searches.
#
# Changing versions has two phases, because a search may touch several shards and
# the borders between shards move with every version. If shard 0 still had
# version 7 and shard 1 already 8, a phrase near the border could be in both
# answers, or in neither.
#
#   1. target = 8. Every node loads 8 next to 7, and says so in its row.
#   2. When all have it, active = 8, in one update. Nodes keep 7 for a while: an
#      API process that hasn't noticed yet still asks for 7.
#
# Every request names one version, so no answer is ever a mix.
class Serving < ApplicationRecord
  self.table_name = "serving"

  def self.row
    find_by(id: 1) || begin
      insert_all([ { id: 1 } ], unique_by: :id)
      find(1)
    end
  end

  # What nodes keep in memory.
  def versions = [ active_id, previous_id, target_id ].compact.uniq

  # Phase 1. A build never replaces a newer target, nor a version somebody pinned.
  def self.propose(version)
    row.with_lock_and_return do |serving|
      next false if serving.pinned || [ serving.target_id, serving.active_id ].compact.any? { |other| other > version }

      serving.update!(target_id: version, target_since: Time.current)
    end
  end

  # Back to an older version (or any other), and stay there until unpinned.
  # It takes the same two phases: the nodes may have dropped it long ago.
  def self.rollback!(version)
    row.with_lock_and_return do |serving|
      # Under the lock, so that prune can't delete its files at the same time.
      snapshot = Snapshot.find(version)
      raise AppError.new("not_ready", "version #{version} is #{snapshot.state}", :conflict) unless snapshot.state == "ready"

      serving.active_id == snapshot.id ? serving.update!(target_id: nil, pinned: true) : serving.update!(target_id: snapshot.id, target_since: Time.current, pinned: true)
      serving
    end
  end

  # Phase 2, tried again and again. Returns the new version when it changed.
  def self.advance
    row.with_lock_and_return do |serving|
      target = serving.target_id or next
      nodes = Node.live.pluck(:shard, :versions)
      loaded, missing = nodes.partition { |_, versions| versions.include?(target) }
      covered = loaded.map(&:first).uniq
      everywhere = Snapshot.find(target).shards.each_index.all? { |shard| covered.include?(shard) }
      late = serving.target_since < Time.current - Typeahead.settings.load_seconds

      if everywhere && (missing.empty? || late) # one broken node mustn't hold up the rest for ever
        serving.update!(previous_id: serving.active_id, active_id: target, target_id: nil)
        target
      elsif late
        Snapshot.where(id: target).update_all(state: "failed", error: "not every shard could load it")
        serving.update!(target_id: nil)
        nil
      end
    end
  end

  def with_lock_and_return
    result = nil
    with_lock { result = yield self }
    result
  end
end
