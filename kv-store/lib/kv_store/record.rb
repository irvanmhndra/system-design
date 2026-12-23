module KvStore
  # Everything a node knows about one key: usually one version, more after two
  # people wrote at the same time.
  #
  # Every write gets a `dot`, a name nobody else ever uses: [who, number]. And it
  # carries its `context`: what its author had seen, as "all of n1's writes up to
  # 5, all of n2's up to 3". That answers the only question that matters:
  #
  #   Did the author of B know about A?  Then B replaces A.
  #   Otherwise they are concurrent, and both are kept.
  #
  # Clocks on the wall are never compared, because no two are ever equal.
  # This is a "dotted version vector".
  class Record
    Version = Struct.new(:dot, :context, :value, :deleted, :at) do
      def knows?(other) = context.fetch(other.dot.first, 0) >= other.dot.last
    end

    attr_reader :versions

    def self.load(bytes)
      from_h(JSON.parse(bytes.dup.force_encoding(Encoding::UTF_8)))
    end

    def self.from_h(list)
      new(list.map { |v| Version.new(v["dot"], v["context"], v["value"], v["deleted"] || false, v["at"]) })
    end

    def initialize(versions = [])
      @versions = versions.sort_by(&:dot)
    end

    EMPTY = new.freeze

    # Both records together, minus what somebody knowingly replaced. The order of
    # merging doesn't matter, and merging twice changes nothing. So it's fine when
    # messages arrive late, twice, or in the wrong order.
    def merge(other)
      all = (versions + other.versions).uniq(&:dot)
      Record.new(all.reject { |version| all.any? { |newer| newer.knows?(version) } })
    end

    def write(dot:, context:, value:, deleted:, at:)
      merge(Record.new([ Version.new(dot, context, value, deleted, at) ]))
    end

    # What someone has seen after reading this record.
    def context
      versions.each_with_object({}) do |version, seen|
        [ *version.context, version.dot ].each { |actor, number| seen[actor] = [ seen.fetch(actor, 0), number ].max }
      end
    end

    def values = versions.reject(&:deleted).map(&:value).uniq
    def empty? = versions.empty?
    def deleted? = versions.any? && versions.all?(&:deleted)
    def forgettable?(before) = deleted? && versions.all? { |version| version.at < before }
    def mentions?(actor) = context.key?(actor)

    # The same dots always mean the same content, so comparing them is enough.
    def digest
      @digest ||= Digest::SHA256.digest(JSON.generate(versions.map(&:dot))).unpack1("Q>")
    end

    def ==(other) = other.is_a?(Record) && versions.map(&:dot) == other.versions.map(&:dot)

    def to_h_list
      versions.map do |v|
        { "dot" => v.dot, "context" => v.context, "value" => v.value, "at" => v.at }.tap { |h| h["deleted"] = true if v.deleted }
      end
    end

    def dump = JSON.generate(to_h_list)
  end
end
