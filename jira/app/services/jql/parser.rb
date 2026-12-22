module Jql
  And = Data.define(:left, :right)
  Or = Data.define(:left, :right)
  Not = Data.define(:operand)
  Clause = Data.define(:field, :op, :values) # values are Strings and Functions
  Function = Data.define(:name)
  Query = Data.define(:where, :order_field, :order_direction)

  # Recursive descent. Each precedence level is one method, so AND binds tighter
  # than OR the same way it does in SQL:
  #
  #   query   := [or] [ORDER BY field [ASC|DESC]]
  #   or      := and (OR and)*
  #   and     := not (AND not)*
  #   not     := NOT not | primary
  #   primary := "(" or ")" | clause
  #   clause  := field op value | field [NOT] IN "(" value, ... ")" | field IS [NOT] EMPTY
  class Parser
    MAX_DEPTH = 20
    MAX_VALUES = 100

    def self.parse(source) = new(Lexer.tokenize(source)).query

    def initialize(tokens)
      @tokens = tokens
      @index = 0
      @depth = 0
    end

    def query
      where = keyword?("ORDER") || current.type == :eof ? nil : parse_or
      field, direction = parse_order
      fail_at(current, "expected AND, OR or the end of the query") unless current.type == :eof

      Query.new(where:, order_field: field, order_direction: direction)
    end

    private

    def parse_or
      node = parse_and
      node = Or.new(left: node, right: parse_and) while accept_keyword("OR")
      node
    end

    def parse_and
      node = parse_not
      node = And.new(left: node, right: parse_not) while accept_keyword("AND")
      node
    end

    def parse_not
      nested { accept_keyword("NOT") ? Not.new(operand: parse_not) : parse_primary }
    end

    def parse_primary
      return parse_clause unless current.type == :lparen

      advance
      nested do
        node = parse_or
        expect(:rparen, "a closing parenthesis")
        node
      end
    end

    def parse_clause
      field = expect(:word, "a field name").value.downcase

      if accept_keyword("IS")
        negated = accept_keyword("NOT")
        expect_keyword("EMPTY")
        Clause.new(field:, op: negated ? "is not empty" : "is empty", values: [])
      elsif accept_keyword("NOT")
        expect_keyword("IN")
        Clause.new(field:, op: "not in", values: parse_list)
      elsif accept_keyword("IN")
        Clause.new(field:, op: "in", values: parse_list)
      else
        op = expect(:op, "an operator").value
        Clause.new(field:, op:, values: [ parse_value ])
      end
    end

    def parse_list
      return [ parse_function ] unless current.type == :lparen # sprint in openSprints()

      expect(:lparen, "an opening parenthesis")
      values = [ parse_value ]
      values << parse_value while accept(:comma)
      expect(:rparen, "a closing parenthesis")
      raise Error, "a list can have at most #{MAX_VALUES} values" if values.size > MAX_VALUES

      values
    end

    def parse_value
      token = current
      fail_at(token, "expected a value") unless %i[word string].include?(token.type)
      advance
      return token.value if token.type == :string || !accept(:lparen)

      expect(:rparen, "a closing parenthesis")
      Function.new(name: token.value.downcase)
    end

    def parse_function
      value = parse_value
      raise Error, "IN needs a list like (a, b) or a function like openSprints()" unless value.is_a?(Function)

      value
    end

    def parse_order
      return [ nil, nil ] unless accept_keyword("ORDER")

      expect_keyword("BY")
      field = expect(:word, "a field to sort by").value.downcase
      direction = if accept_keyword("DESC") then "desc"
      elsif accept_keyword("ASC") then "asc"
      end
      [ field, direction ]
    end

    # User input decides the recursion depth, so it needs a limit.
    def nested
      @depth += 1
      raise Error, "query is nested too deeply" if @depth > MAX_DEPTH

      yield.tap { @depth -= 1 }
    end

    def current = @tokens[@index]

    def advance = @index += 1

    def accept(type)
      return false unless current.type == type

      advance
      true
    end

    def keyword?(word) = current.type == :word && current.value.casecmp?(word)

    def accept_keyword(word)
      return false unless keyword?(word)

      advance
      true
    end

    def expect_keyword(word)
      accept_keyword(word) or fail_at(current, "expected #{word}")
    end

    def expect(type, description)
      fail_at(current, "expected #{description}") unless current.type == type

      current.tap { advance }
    end

    def fail_at(token, message)
      found = token.type == :eof ? "the end of the query" : token.value.inspect
      raise Error, "#{message}, found #{found} at position #{token.position}"
    end
  end
end
