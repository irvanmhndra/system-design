# GET /v1/search: JQL -> issues the caller may see, one page at a time.
module Search
  DEFAULT_LIMIT = 50
  MAX_LIMIT = 100
  MAX_QUERY_LENGTH = 2_000
  Result = Data.define(:issues, :next_cursor)

  module_function

  def call(user:, jql:, limit: nil, cursor: nil)
    query = parse(jql.to_s)
    field = query.order_field || "created"
    direction = query.order_direction || "desc"
    column = Jql::Compiler::SORTS[field] or
      raise AppError.new("invalid_jql", "can't sort by #{field}; try one of #{Jql::Compiler::SORTS.keys.join(", ")}", :unprocessable_content)
    limit = (limit.presence || DEFAULT_LIMIT).to_i.clamp(1, MAX_LIMIT)

    # Tenant scope first, in its own where(). Rails wraps the user's condition
    # in parentheses, so an OR inside it can't widen this.
    scope = Issue.where(project_id: ProjectMember.where(user_id: user.id).select(:project_id))
    condition = compile(query, user)
    scope = scope.where(condition) if condition
    scope = after_cursor(scope, cursor, field, direction, column) if cursor.present?
    scope = scope.with_details.order(Arel.sql("#{column} #{direction}, issues.id #{direction}")).limit(limit + 1)

    rows = with_timeout { scope.to_a }
    page = rows.first(limit)
    Result.new(issues: page, next_cursor: rows.size > limit ? encode_cursor(page.last, field, direction) : nil)
  rescue ActiveRecord::QueryCanceled
    raise AppError.new("search_timeout", "this search took too long; narrow it with project or status", :unprocessable_content)
  end

  def parse(jql)
    raise Jql::Error, "query is too long" if jql.length > MAX_QUERY_LENGTH

    Jql::Parser.parse(jql)
  rescue Jql::Error => e
    raise AppError.new("invalid_jql", e.message, :unprocessable_content)
  end

  def compile(query, user)
    Jql::Compiler.new(user).compile(query.where)
  rescue Jql::Error => e
    raise AppError.new("invalid_jql", e.message, :unprocessable_content)
  end

  # A user-written query can be slow. It must not hold a connection forever.
  def with_timeout
    Issue.transaction do
      Issue.connection.execute("SET LOCAL statement_timeout = '3s'")
      yield
    end
  end

  # Keyset pagination: "rows after the last one I saw", using the index, rather
  # than OFFSET, which reads and throws away every earlier row and shifts when
  # new issues arrive. id breaks ties when many rows share a sort value.
  def after_cursor(scope, cursor, field, direction, column)
    value, id = decode_cursor(cursor, field, direction)
    comparison = direction == "desc" ? "<" : ">"
    scope.where("(#{column}, issues.id) #{comparison} (?, ?)", value, id)
  end

  def encode_cursor(issue, field, direction)
    value = case field
    when "created" then issue.created_at.utc.iso8601(6)
    when "updated" then issue.updated_at.utc.iso8601(6)
    when "priority" then Issue.priorities.fetch(issue.priority)
    else issue.rank
    end
    Base64.urlsafe_encode64({ f: field, d: direction, v: value, i: issue.id }.to_json, padding: false)
  end

  # Cursors are opaque to clients but still come from them, so check every part.
  def decode_cursor(cursor, field, direction)
    data = JSON.parse(Base64.urlsafe_decode64(cursor))
    valid = data.is_a?(Hash) && data["f"] == field && data["d"] == direction && data["i"].is_a?(Integer) &&
            (field == "priority" ? data["v"].is_a?(Integer) : data["v"].is_a?(String))
    raise ArgumentError unless valid

    value = %w[created updated].include?(field) ? Time.iso8601(data["v"]) : data["v"]
    [ value, data["i"] ]
  rescue ArgumentError, JSON::ParserError
    raise AppError.new("invalid_cursor", "this cursor is invalid or belongs to a different sort order", :unprocessable_content)
  end
end
