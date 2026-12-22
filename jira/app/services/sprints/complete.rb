module Sprints
  # Closes the sprint. Unfinished issues go to the next sprint, or the backlog.
  module Complete
    def self.call(sprint:, actor:, move_to: nil)
      sprint.with_lock do
        unless sprint.state == "active"
          raise AppError.new("invalid_sprint_state", "only the active sprint can be completed", :conflict)
        end
        if move_to && move_to.state != "future"
          raise AppError.new("invalid_sprint_state", "unfinished issues can only move to a future sprint", :conflict)
        end

        moved_ids = move_unfinished(sprint, move_to)
        record_moves(moved_ids, actor, sprint, move_to)

        # Whatever is still in the sprint after the move is what got finished.
        completed = sprint.issues.sum(:story_points)
        sprint.update!(state: "closed", completed_at: Time.current, completed_points: completed)
      end
      sprint
    end

    # One statement rather than select-then-update. If someone is transitioning
    # an issue right now, this waits for their row lock and re-checks the status,
    # so an issue finished at the last second stays in the sprint.
    def self.move_unfinished(sprint, move_to)
      sql = Issue.sanitize_sql_array([ <<~SQL.squish, move_to&.id, sprint.id, sprint.project_id ])
        UPDATE issues SET sprint_id = ?, lock_version = lock_version + 1, updated_at = now()
        WHERE sprint_id = ?
          AND status_id NOT IN (SELECT id FROM statuses WHERE project_id = ? AND category = 'done')
        RETURNING id
      SQL
      Issue.returning_values(sql)
    end
    private_class_method :move_unfinished

    # Bulk history rows. These don't notify anyone: closing a sprint would
    # otherwise email every watcher of every unfinished issue. They're written
    # already published, so the outbox relay skips them.
    def self.record_moves(issue_ids, actor, sprint, move_to)
      return if issue_ids.empty?

      now = Time.current
      data = { from_sprint_id: sprint.id, to_sprint_id: move_to&.id }
      IssueEvent.insert_all(issue_ids.map { |issue_id| { issue_id:, actor_id: actor.id, kind: "sprint_changed", data:, created_at: now, published_at: now } })
    end
    private_class_method :record_moves
  end
end
