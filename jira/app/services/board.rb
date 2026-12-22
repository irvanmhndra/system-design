# What a board screen needs in one call: a column per status, cards in rank order.
module Board
  def self.call(project, sprint)
    statuses = project.statuses.to_a
    issues = sprint ? sprint.issues.with_details.order(:rank).group_by(&:status_id) : {}

    {
      project: project.key,
      sprint:,
      columns: statuses.map { |status| status.summary.merge(issues: issues.fetch(status.id, [])) }
    }
  end
end
