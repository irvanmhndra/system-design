module Issues
  # Moves an issue through its project's workflow. The rules are rows in
  # workflow_transitions, so each project can have its own process with no code
  # change. The row lock makes the check and the move one atomic step.
  module Transition
    def self.call(issue:, actor:, to:)
      project = issue.project
      target = project.statuses.find_by("lower(name) = lower(?)", to.to_s) or
        raise AppError.new("unknown_status", "this project has no status named #{to}", :unprocessable_content)

      issue.with_lock do
        current = issue.status
        next if current.id == target.id # already there: a retry or a double click

        allowed = project.workflow_transitions.exists?(from_status_id: current.id, to_status_id: target.id)
        unless allowed
          raise AppError.new("transition_not_allowed", "can't move from #{current.name} to #{target.name}", :conflict)
        end

        issue.update!(status: target, resolved_at: target.done? ? Time.current : nil)
        Events.record(issue, actor, "transitioned", { from: current.name, to: target.name })
      end
      issue
    end
  end
end
