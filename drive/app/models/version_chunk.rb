class VersionChunk < ApplicationRecord
  belongs_to :file_version
  belongs_to :chunk, foreign_key: :chunk_sha, inverse_of: false
end
