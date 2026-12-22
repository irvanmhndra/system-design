module Issues
  # Editing fields. Uses optimistic concurrency, because a person can look at an
  # issue for minutes before saving and we can't hold a lock that long: the
  # client sends the `version` it read, and if someone saved in between, the
  # edit is refused with 409 instead of silently overwriting their change.
  module Update
    FIELDS = %w[title description priority story_points issue_type].freeze

    def self.call(issue:, actor:, version:, attrs:)
      project = issue.project
      changes = {}

      issue.with_lock do
        if version.to_i != issue.lock_version
          raise AppError.new("stale_issue", "this issue changed since you read it (now at version #{issue.lock_version}); reload and retry", :conflict)
        end

        issue.assign_attributes(attrs.slice(*FIELDS))
        new_assignee = assign_assignee(issue, project, attrs)
        assign_parent(issue, project, attrs)

        changes = issue.changes.except("updated_at", "lock_version")
        next if changes.empty?

        issue.save!
        Watcher.add(issue, new_assignee)
        Events.record(issue, actor, "updated", { changes: })
      end
      issue
    end

    def self.assign_assignee(issue, project, attrs)
      return nil unless attrs.key?("assignee")

      issue.assignee = References.assignee(project, attrs["assignee"])
    end
    private_class_method :assign_assignee

    def self.assign_parent(issue, project, attrs)
      return unless attrs.key?("parent")

      issue.parent = References.parent(project, attrs["parent"], issue.issue_type)
    end
    private_class_method :assign_parent
  end
end
