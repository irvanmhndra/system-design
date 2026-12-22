module Sprints
  module Start
    def self.call(sprint)
      sprint.with_lock do
        unless sprint.state == "future"
          raise AppError.new("invalid_sprint_state", "only a future sprint can be started", :conflict)
        end

        sprint.update!(state: "active", started_at: Time.current, committed_points: sprint.issues.sum(:story_points))
      end
      sprint
    rescue ActiveRecord::RecordNotUnique # index_sprints_one_active_per_project
      raise AppError.new("sprint_already_active", "this project already has an active sprint", :conflict)
    end
  end
end
