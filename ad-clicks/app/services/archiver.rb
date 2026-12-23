# Copies the log into the archive. At least once: a crash after writing but before
# moving the position writes the same lines again. Whoever reads the archive
# removes duplicates by click id anyway.
class Archiver < StreamConsumer
  KIND = "archiver".freeze

  private

  def loaded(_row) = nil

  def handle(entries)
    entries.group_by { |id, _| Archive.path(partition, Pipeline.id_ms(id)) }.each do |path, list|
      Archive.append(path, list.map { |id, click| JSON.generate(click.merge("sid" => id)) })
    end
    ActiveRecord::Base.transaction { advance!(entries.last.first) }
    @position = entries.last.first
  end
end
