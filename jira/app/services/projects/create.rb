module Projects
  # A new project with the default workflow, and its creator as admin.
  module Create
    def self.call(creator:, key:, name:)
      Project.transaction do
        project = Project.create!(organization_id: creator.organization_id, key: key.to_s.upcase, name:)
        project.project_members.create!(user: creator, role: "admin")

        statuses = Project::DEFAULT_WORKFLOW.each_with_index.to_h do |(status_name, category), position|
          [ status_name, project.statuses.create!(name: status_name, category:, position:) ]
        end
        Project::DEFAULT_MOVES.each do |from, targets|
          targets.each { |to| project.workflow_transitions.create!(from_status: statuses.fetch(from), to_status: statuses.fetch(to)) }
        end
        project
      end
    rescue ActiveRecord::RecordNotUnique
      raise AppError.new("project_key_taken", "this organization already has a project with that key", :conflict)
    end
  end
end
