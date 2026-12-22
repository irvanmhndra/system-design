module Issues
  # Spaces a project's ranks evenly again once repeated moves into the same gap
  # have made them long. The order doesn't change.
  #
  # It's one UPDATE statement. The unique constraint on (project_id, rank) is
  # DEFERRABLE, so it's checked at the end of the statement rather than per row;
  # otherwise two rows swapping values would collide halfway through.
  module RebalanceRanks
    def self.call(project)
      project.with_lock do
        ids = project.issues.order(:rank).pluck(:id)
        next if ids.empty? || project.issues.where("length(rank) > ?", Rank::MAX_LENGTH).none?

        connection = Issue.connection
        values = ids.each_with_index.map { |id, index| "(#{Integer(id)}, #{connection.quote(Rank.spaced(index))})" }.join(", ")
        connection.update(<<~SQL.squish, "Rebalance ranks")
          UPDATE issues SET rank = ranks.rank
          FROM (VALUES #{values}) AS ranks(id, rank)
          WHERE issues.id = ranks.id
        SQL
      end
    end
  end
end
