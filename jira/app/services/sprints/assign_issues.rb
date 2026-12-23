module Sprints
  # Plan issues into a sprint, or back to the backlog (sprint: nil).
  module AssignIssues
    MAX_ISSUES = 200

    def self.call(project:, actor:, sprint:, keys:)
      keys = Array(keys).uniq
      if keys.empty? || keys.size > MAX_ISSUES
        raise AppError.new("invalid_issue_keys", "send between 1 and #{MAX_ISSUES} issue_keys", :unprocessable_content)
      end

      Issue.transaction do
        # Start and Complete lock this row FOR UPDATE, so they wait for us or we
        # for them. Otherwise a sprint could close in between, and an unfinished
        # issue would end up inside it. SHARE: several people can plan at once.
        sprint&.lock!("FOR SHARE")
        if sprint&.state == "closed"
          raise AppError.new("invalid_sprint_state", "a closed sprint can't take new issues", :conflict)
        end

        issues = keys.map do |key|
          Issues::Finder.in_project(project, key) or
            raise AppError.new("invalid_issue_keys", "#{key} is not an issue in this project", :unprocessable_content)
        end

        issues.sort_by(&:id).each do |issue| # consistent order, so two bulk moves can't deadlock
          issue.with_lock do
            next if issue.sprint_id == sprint&.id

            from = issue.sprint_id
            issue.update!(sprint:)
            Events.record(issue, actor, "sprint_changed", { from_sprint_id: from, to_sprint_id: sprint&.id })
          end
        end
        issues
      end
    end
  end
end
