class Snapshot < ApplicationRecord
  def self.dir(version) = File.join(Typeahead.settings.snapshot_dir, version.to_s)
  def self.file(version, shard) = File.join(dir(version), "shard-#{shard}.trie")
  def self.delete_files(version) = FileUtils.rm_rf(dir(version))

  def self.write_file(version, shard, data)
    FileUtils.mkdir_p(dir(version))
    File.open(file(version, shard), "wb") { |file| file.write(data) && file.fsync }
  end
end
