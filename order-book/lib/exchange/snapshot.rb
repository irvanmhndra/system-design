module Exchange
  # The state after some command, so that a start needn't replay years. Only a
  # shortcut: whenever a snapshot looks wrong, an older one or the whole journal does.
  module Snapshot
    KEEP = 2

    module_function

    def journal(dir) = File.join(dir, "journal")
    def all(dir) = Dir.glob(File.join(dir, "snapshot-*")).sort.reverse # the newest first

    # Returns [engine, where the journal's good part ends, how many commands were replayed].
    def recover(dir, use: true)
      engine, from = (use && all(dir).lazy.filter_map { |path| load(dir, path) }.first) || [ Engine.new, 0 ]
      start = engine.sequence
      good = Journal.read(journal(dir), from:) { |command, _| engine.apply(command) }
      [ engine, good, engine.sequence - start ]
    end

    # From another process, beside the running exchange: reading a file doesn't
    # stop anybody. The exchange itself would have to stand still for it.
    def take(dir)
      from = all(dir).lazy.filter_map { |path| load(dir, path) }.first
      engine, start = from || [ Engine.new, 0 ]
      last = start
      Journal.read(journal(dir), from: start) do |command, position|
        engine.apply(command)
        last = position
      end
      write(dir, engine, last)
    end

    def write(dir, engine, position)
      json = JSON.generate("position" => position, "line" => line_before(journal(dir), position), "state" => engine.dump)
      path = File.join(dir, "snapshot-%015d" % engine.sequence)
      File.open("#{path}.new", "w", 0o600) do |file|
        file.write("#{Digest::SHA256.hexdigest(json)}\n#{json}")
        file.flush
        file.fsync
      end
      File.rename("#{path}.new", path) # there is a whole one, or none
      File.open(dir, &:fsync)
      all(dir).drop(KEEP).each { |old| File.delete(old) }
      path
    end

    # nil when it can't be trusted.
    def load(dir, path)
      digest, json = File.read(path).split("\n", 2)
      return if json.nil? || Digest::SHA256.hexdigest(json) != digest

      data = JSON.parse(json)
      # The snapshot's last command must be in the journal, right before this
      # position. After a power cut it could be missing: the snapshot had read
      # it, but the disk hadn't. Then others came, and one of them can have the same
      # number and end at the same byte. So the whole line is compared; it has the time in it.
      return unless data.key?("line") && line_before(journal(dir), data["position"]) == data["line"]

      [ Engine.load(data["state"]), data["position"] ]
    rescue SystemCallError, JSON::ParserError
      nil
    end

    # The journal's line that ends at this position. nil at the beginning, and
    # "" when the journal is shorter: no line is ever empty.
    def line_before(path, position)
      return if position.zero?
      return "" if !File.exist?(path) || File.size(path) < position

      from = [ position - 4096, 0 ].max # a line is far shorter
      File.binread(path, position - from, from).lines.last.force_encoding("UTF-8")
    end
  end
end
