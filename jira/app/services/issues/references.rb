module Issues
  # Turns ids and handles from a client into records, and refuses anything
  # outside this project. A foreign id gets the same answer as a missing one.
  module References
    module_function

    def assignee(project, handle)
      return nil if handle.blank?

      project.members.find_by(handle:) or
        raise AppError.new("invalid_assignee", "#{handle} is not a member of this project", :unprocessable_content)
    end

    def parent(project, key, issue_type)
      return nil if key.blank?
      raise AppError.new("invalid_parent", "an epic can't have a parent", :unprocessable_content) if issue_type == "epic"

      found = Issues::Finder.in_project(project, key)
      found&.issue_type == "epic" or
        raise AppError.new("invalid_parent", "the parent must be an epic in this project", :unprocessable_content)
      found
    end
  end
end
