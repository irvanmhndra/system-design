module Issues
  module Create
    IDEMPOTENCY_INDEX = "index_issues_idempotency".freeze

    # Runs in one short transaction: the counter's row lock also serializes
    # creates in this project, so "the last rank" can't change under us.
    #
    # With an idempotency_key, sending the same request again (a double click,
    # a client retrying after a timeout) returns the issue the first request
    # made instead of creating a second one. Check issue.previously_new_record?
    # to tell a new issue from a replay.
    def self.call(project:, actor:, title:, issue_type: "task", description: nil, priority: "medium", assignee: nil, parent: nil, story_points: nil,
                  idempotency_key: nil)
      fingerprint = idempotency_key && fingerprint(title:, issue_type:, description:, priority:, assignee:, parent:, story_points:)
      if idempotency_key && (existing = replay(project, actor, idempotency_key, fingerprint))
        return existing
      end

      assignee_user = References.assignee(project, assignee)
      parent_issue = References.parent(project, parent, issue_type)

      Issue.transaction do
        number = project.next_number!
        issue = project.issues.create!(
          number:, title:, issue_type:, description:, priority:, story_points:,
          rank: Rank.after(project.issues.maximum(:rank)),
          status: project.initial_status,
          reporter: actor, assignee: assignee_user, parent: parent_issue,
          idempotency_key:, request_fingerprint: fingerprint
        )
        Watcher.add(issue, [ actor, assignee_user ])
        Events.record(issue, actor, "created", { title: })
        issue
      end
    rescue ActiveRecord::RecordNotUnique => e
      raise unless idempotency_key && e.message.include?(IDEMPOTENCY_INDEX)

      # The same request is running in parallel and committed first. Our
      # transaction rolled back, including the counter bump, so no number is lost.
      replay(project, actor, idempotency_key, fingerprint)
    end

    # The issue an earlier request with this key created, or nil.
    def self.replay(project, actor, key, fingerprint)
      existing = project.issues.find_by(reporter: actor, idempotency_key: key) or return nil
      return existing if existing.request_fingerprint == fingerprint

      raise AppError.new("idempotency_key_reused", "this Idempotency-Key was already used for a different issue (#{existing.key})", :conflict)
    end
    private_class_method :replay

    # Same fields in, same fingerprint out, whatever order or type they arrived in.
    def self.fingerprint(**fields)
      normalized = fields.transform_values { |value| value.nil? ? nil : value.to_s }.sort.to_h
      Digest::SHA256.hexdigest(normalized.to_json)
    end
    private_class_method :fingerprint
  end
end
