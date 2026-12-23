module Issues
  # Drag and drop: put this issue right before or right after another one.
  #
  # Locks the project row while it reads the neighbours and writes, so two
  # people dropping cards into the same gap take turns. People move cards a few
  # times a minute, so serializing per project costs nothing. It writes one row
  # and doesn't bump lock_version: reordering shouldn't make someone's open
  # edit of the description fail as stale.
  module MoveRank
    def self.call(issue:, before: nil, after: nil)
      project = issue.project
      if before.present? == after.present?
        raise AppError.new("invalid_rank_target", "send exactly one of before or after", :unprocessable_content)
      end

      new_rank = nil
      project.with_lock do
        anchor = anchor_issue(project, before.presence || after.presence)
        raise AppError.new("invalid_rank_target", "an issue can't be ranked against itself", :unprocessable_content) if anchor.id == issue.id

        others = project.issues.where.not(id: issue.id)
        new_rank = if before.present?
          Rank.between(others.where(rank: ...anchor.rank).maximum(:rank), anchor.rank)
        else
          following = others.where("rank > ?", anchor.rank).minimum(:rank)
          following ? Rank.between(anchor.rank, following) : Rank.after(anchor.rank)
        end
        # Written as SQL on purpose, because lock_version makes the Rails helpers
        # do more than they say: update_columns adds "AND lock_version = ?" and
        # silently updates nothing if this object is older than the row, and
        # update_all with a Hash bumps lock_version.
        Issue.where(id: issue.id).update_all([ "rank = ?", new_rank ])
        if Rank.too_long?(new_rank)
          # After commit: a job pushed now could run before this rank is visible.
          ActiveRecord.after_all_transactions_commit { rebalance_later(project) }
        end
      end
      issue.reload
    end

    # Long ranks still sort correctly, so without Redis this can wait: the next
    # move into a crowded gap asks again.
    def self.rebalance_later(project)
      RebalanceRanksJob.perform_async(project.id)
    rescue RedisClient::Error => e
      Rails.logger.warn("Redis is down, ranks stay long for now: #{e.message}")
    end
    private_class_method :rebalance_later

    def self.anchor_issue(project, key)
      Finder.in_project(project, key) or
        raise AppError.new("invalid_rank_target", "#{key} is not an issue in this project", :unprocessable_content)
    end
    private_class_method :anchor_issue
  end
end
