# Up to 4 MiB of file content, named by its own SHA-256. Same bytes, same name,
# so it's stored once however many files contain it, and it never changes.
#
# Invariant: a row that isn't condemned has its object in the store.
class Chunk < ApplicationRecord
  MAX_SIZE = 4.megabytes

  scope :available, -> { where(condemned_at: nil) }

  def self.object_key(sha) = "chunks/#{sha[0, 2]}/#{sha}"
end
