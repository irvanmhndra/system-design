module Jql
  Token = Data.define(:type, :value, :position)

  # Text -> tokens. `status = "In Review"` => word(status) op(=) string(In Review)
  module Lexer
    PATTERNS = {
      space: /\s+/,
      string: /"(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'/,
      op: /!=|!~|>=|<=|=|~|>|</,
      lparen: /\(/,
      rparen: /\)/,
      comma: /,/,
      word: /-?[A-Za-z0-9_][\w.:\-]*/ # also ENG-12, 2026-01-31 and -7d
    }.freeze

    def self.tokenize(source)
      scanner = StringScanner.new(source)
      tokens = []
      until scanner.eos?
        position = scanner.pos
        type, = PATTERNS.find { |_, pattern| scanner.scan(pattern) }
        raise Error, "unexpected character #{scanner.peek(1).inspect} at position #{position}" unless type
        next if type == :space

        value = scanner.matched
        value = value[1..-2].gsub(/\\(.)/, '\1') if type == :string
        tokens << Token.new(type:, value:, position:)
      end
      tokens << Token.new(type: :eof, value: nil, position: source.length)
    end
  end
end
