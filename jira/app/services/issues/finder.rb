module Issues
  # Looks an issue up by its key (ENG-42), only among projects the user is a
  # member of. Another tenant's issue is simply "not found".
  module Finder
    module_function

    def visible(user, key)
      project_key, number = parse(key)
      Issue.joins(project: :project_members)
           .where(projects: { key: project_key, organization_id: user.organization_id }, project_members: { user_id: user.id })
           .find_by!(number:)
    end

    def in_project(project, key)
      project_key, number = parse(key)
      project_key == project.key ? project.issues.find_by(number:) : nil
    rescue ActiveRecord::RecordNotFound
      nil
    end

    def parse(key)
      match = Issue::KEY_FORMAT.match(key.to_s) or raise ActiveRecord::RecordNotFound
      [ match[1], match[2].to_i ]
    end
  end
end
