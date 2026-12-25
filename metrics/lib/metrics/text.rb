module Metrics
  # The format in which programs show their numbers, one line for each series:
  #
  #   requests_total{path="/pay",status="200"} 1027
  module Text
    LINE = /\A([a-zA-Z_:][\w:]*)(?:\{(.*)\})?\s+(\S+)\z/
    LABEL = /\G([a-zA-Z_]\w*)="((?:[^"\\]|\\.)*)"(?:,|\z)/
    SPECIAL = { "NaN" => Float::NAN, "+Inf" => Float::INFINITY, "-Inf" => -Float::INFINITY }.freeze

    module_function

    def parse(text)
      text.each_line.filter_map do |line|
        line = line.strip
        next if line.empty? || line.start_with?("#")

        name, labels, value = line.match(LINE)&.captures
        raise Invalid, "can't read #{line[0, 80].inspect}" unless name

        [ labels(labels.to_s).merge(Labels::NAME => name), SPECIAL[value] || Float(value) ]
      end
    rescue ArgumentError => error
      raise Invalid, error.message
    end

    def labels(text)
      found, at = {}, 0
      while at < text.size
        match = LABEL.match(text, at) or raise Invalid, "can't read labels #{text[0, 80].inspect}"
        found[match[1]] = match[2].gsub(/\\(.)/) { $1 == "n" ? "\n" : $1 }
        at = match.end(0)
      end
      found
    end

    def line(name, labels, value) = "#{name}{#{labels.map { |label, text| %(#{label}="#{text.gsub(/[\\"\n]/) { it == "\n" ? "\\n" : "\\#{it}" }}") }.join(",")}} #{value}\n"
  end
end
