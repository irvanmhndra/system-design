# Every click, as it was received, in files by hour: the stand-in for a data lake
# (S3 + Parquet). The counts can be thrown away and computed again from here.
module Archive
  module_function

  def dir = Pipeline.settings.archive_dir

  def path(partition, ms) = File.join(dir, Pipeline.time(ms).strftime("%Y-%m-%d/%H"), "p#{partition}.ndjson")

  # Returns when the lines are on disk.
  def append(path, lines)
    FileUtils.mkdir_p(File.dirname(path))
    File.open(path, "a+") do |file|
      # A crash can leave half a line. Start on a new one, so that it stays alone.
      file.seek(-1, IO::SEEK_END) if file.size.positive?
      prefix = file.size.positive? && file.read(1) != "\n" ? "\n" : ""
      file.write(prefix + lines.join("\n") + "\n")
      file.fsync
    end
  end

  # Yields [partition, click] for every line in files of this hour or later,
  # oldest first. A click is never in a file older than the time it happened.
  def each_click(from_ms)
    first = Pipeline.time(from_ms).strftime("%Y-%m-%d/%H")
    Dir.glob(File.join(dir, "*/*/p*.ndjson")).sort.each do |file|
      hour = file.delete_prefix("#{dir}/").split("/").first(2).join("/")
      next if hour < first

      partition = Integer(File.basename(file, ".ndjson").delete_prefix("p"))
      File.foreach(file) do |line|
        click = JSON.parse(line)
      rescue JSON::ParserError
        next # the half line of a crash; its click was written again afterwards
      else
        yield partition, click
      end
    end
  end
end
