module Metrics
  # Which series exist, and which have a label. A series is a set of labels, the name of
  # the metric is one of them: {"__name__" => "requests_total", "status" => "500"}.
  #
  # For each label and value there is a list of series, as in a search engine. A question
  # with three labels is the intersection of three lists.
  class Labels
    NAME = "__name__"

    def initialize
      @ids, @labels = {}, []
      @lists = Hash.new { |hash, pair| hash[pair] = Set.new }
    end

    def size = @labels.size
    def [](id) = @labels[id]
    def id(labels) = @ids[labels.sort]

    def add(labels)
      key = labels.sort
      @ids[key] ||= begin
        id = @labels.size
        @labels << key.to_h.freeze
        key.each { |pair| @lists[pair] << id }
        id
      end
    end

    # where: { "status" => "500", "path" => ["/a", "/b"] }
    def find(where)
      lists = where.map { |label, values| Array(values).map { |value| @lists.fetch([ label, value ], Set[]) }.reduce(:|) || Set[] }
      return @labels.each_index.to_a if lists.empty?

      lists.sort_by(&:size).reduce(:&).to_a
    end
  end
end
