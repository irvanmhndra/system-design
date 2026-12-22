module Jql
  # AST -> a SQL condition. This is the security boundary of search:
  #
  # - Field names never reach SQL. Each field is a method here that writes its
  #   own SQL, and an unknown field is an error.
  # - Values are always bound through sanitize_sql_array.
  # - Names are looked up in subqueries scoped to the caller's organization.
  #
  # The caller also ANDs the result with "projects I'm a member of", in parens,
  # so an OR in the query can't escape that scope.
  class Compiler
    SORTS = { "created" => "issues.created_at", "updated" => "issues.updated_at", "priority" => "issues.priority", "rank" => "issues.rank" }.freeze
    CATEGORIES = { "to do" => "todo", "todo" => "todo", "in progress" => "in_progress", "in_progress" => "in_progress", "done" => "done" }.freeze
    SPRINT_STATES = { "opensprints" => "active", "futuresprints" => "future", "closedsprints" => "closed" }.freeze
    RELATIVE_DATE = /\A-(\d{1,5})([hdw])\z/
    RELATIVE_UNITS = { "h" => :hours, "d" => :days, "w" => :weeks }.freeze
    NUMERIC_OPS = %w[= != > >= < <=].freeze
    SET_OPS = %w[= != in not\ in].freeze

    FIELDS = {
      "project" => :project, "status" => :status, "statuscategory" => :status_category,
      "assignee" => :assignee, "reporter" => :reporter, "type" => :type, "priority" => :priority,
      "points" => :points, "sprint" => :sprint, "created" => :created, "updated" => :updated, "text" => :text
    }.freeze

    def initialize(user)
      @user = user
    end

    def compile(node)
      case node
      when nil then nil
      when And then "(#{compile(node.left)} AND #{compile(node.right)})"
      when Or then "(#{compile(node.left)} OR #{compile(node.right)})"
      # COALESCE because NOT NULL is NULL: without it, NOT (assignee = ana) would
      # drop unassigned issues, which isn't what anyone reading that query means.
      when Not then "NOT COALESCE(#{compile(node.operand)}, FALSE)"
      when Clause then clause(node)
      end
    end

    private

    def clause(node)
      handler = FIELDS[node.field] or raise Error, "unknown field #{node.field.inspect}; try one of #{FIELDS.keys.join(", ")}"
      send(handler, node)
    end

    def project(node)
      keys = strings(node).map(&:upcase)
      membership(node, "issues.project_id", sql("SELECT id FROM projects WHERE organization_id = ? AND key IN (?)", @user.organization_id, keys))
    end

    def status(node)
      names = strings(node).map(&:downcase)
      membership(node, "issues.status_id", sql("SELECT id FROM statuses WHERE lower(name) IN (?)", names))
    end

    def status_category(node)
      categories = strings(node).map do |value|
        CATEGORIES[value.downcase] or raise Error, "unknown status category #{value.inspect}; try To Do, In Progress or Done"
      end
      membership(node, "issues.status_id", sql("SELECT id FROM statuses WHERE category IN (?)", categories))
    end

    def assignee(node) = person(node, "issues.assignee_id", nullable: true)

    def reporter(node) = person(node, "issues.reporter_id", nullable: false)

    def person(node, column, nullable:)
      return empty(node, column) if nullable && empty_op?(node)

      handles = node.values.map do |value|
        next @user.handle if value == Function.new(name: "currentuser")
        raise Error, "unknown function #{value.name}()" if value.is_a?(Function)

        value
      end
      membership(node, column, sql("SELECT id FROM users WHERE organization_id = ? AND handle IN (?)", @user.organization_id, handles))
    end

    def type(node)
      values = strings(node).map(&:downcase)
      negate_if_needed(node, sql("issues.issue_type IN (?)", values))
    end

    def priority(node)
      values = strings(node).map do |value|
        Issue.priorities[value.downcase] or raise Error, "unknown priority #{value.inspect}; try #{Issue.priorities.keys.join(", ")}"
      end
      return compare(node, "issues.priority", values.first) unless set_op?(node)

      negate_if_needed(node, sql("issues.priority IN (?)", values))
    end

    def points(node)
      return empty(node, "issues.story_points") if empty_op?(node)

      values = strings(node).map { |value| Integer(value, exception: false) || raise(Error, "points must be a whole number") }
      return compare(node, "issues.story_points", values.first) unless set_op?(node)

      negate_if_needed(node, sql("issues.story_points IN (?)", values))
    end

    def sprint(node)
      return empty(node, "issues.sprint_id") if empty_op?(node)

      ids = []
      states = []
      node.values.each do |value|
        if value.is_a?(Function)
          states << (SPRINT_STATES[value.name] || raise(Error, "unknown function #{value.name}(); try openSprints(), futureSprints() or closedSprints()"))
        else
          ids << (Integer(value, exception: false) || raise(Error, "sprint must be an id or a function like openSprints()"))
        end
      end
      membership(node, "issues.sprint_id", sql("SELECT id FROM sprints WHERE id IN (?) OR state IN (?)", ids.presence || [ 0 ], states.presence || [ "" ]))
    end

    def created(node) = date(node, "issues.created_at")

    def updated(node) = date(node, "issues.updated_at")

    def date(node, column)
      raise Error, "#{node.field} doesn't support #{node.op}" unless %w[> >= < <= =].include?(node.op)

      value = node.values.first
      raise Error, "#{node.field} needs a date like 2026-01-31 or -7d" unless value.is_a?(String)

      if (match = RELATIVE_DATE.match(value))
        return compare(node, column, match[1].to_i.public_send(RELATIVE_UNITS.fetch(match[2])).ago)
      end

      day = begin
        Date.iso8601(value)
      rescue Date::Error
        raise Error, "#{node.field} needs a date like 2026-01-31 or -7d"
      end
      # A date means the whole day, so `created = 2026-01-31` and `created <= 2026-01-31` include all of it.
      case node.op
      when "=" then sql("#{column} >= ? AND #{column} < ?", day, day + 1)
      when ">" then sql("#{column} >= ?", day + 1)
      when ">=" then sql("#{column} >= ?", day)
      when "<" then sql("#{column} < ?", day)
      when "<=" then sql("#{column} < ?", day + 1)
      end
    end

    def text(node)
      raise Error, "text only supports ~ and !~" unless %w[~ !~].include?(node.op)

      value = node.values.first
      raise Error, "text needs a string" unless value.is_a?(String)

      match = sql("issues.search_vector @@ websearch_to_tsquery('english', ?)", value)
      node.op == "~" ? match : "NOT #{match}"
    end

    # --- helpers ---

    def strings(node)
      raise Error, "#{node.field} doesn't support #{node.op}" if empty_op?(node)

      node.values.each { |value| raise Error, "#{node.field} doesn't take a function" if value.is_a?(Function) }
    end

    def membership(node, column, subquery)
      raise Error, "#{node.field} doesn't support #{node.op}" unless set_op?(node)

      "#{column} #{negated?(node) ? "NOT IN" : "IN"} (#{subquery})"
    end

    def negate_if_needed(node, condition)
      raise Error, "#{node.field} doesn't support #{node.op}" unless set_op?(node)

      negated?(node) ? "NOT (#{condition})" : condition
    end

    def compare(node, column, value)
      raise Error, "#{node.field} doesn't support #{node.op}" unless NUMERIC_OPS.include?(node.op)

      # The column comes from the field's own method, and the op from the allow-list above.
      sql("#{column} #{node.op == "!=" ? "<>" : node.op} ?", value)
    end

    def empty(node, column)
      raise Error, "#{node.field} doesn't support #{node.op}" unless empty_op?(node)

      node.op == "is empty" ? "#{column} IS NULL" : "#{column} IS NOT NULL"
    end

    def empty_op?(node) = node.op.in?([ "is empty", "is not empty" ])

    def set_op?(node) = SET_OPS.include?(node.op)

    def negated?(node) = node.op.in?([ "!=", "not in" ])

    def sql(template, *binds) = Issue.sanitize_sql_array([ template, *binds ])
  end
end
