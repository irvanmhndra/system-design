class UserChunk < ApplicationRecord
  belongs_to :user
  belongs_to :chunk, foreign_key: :chunk_sha, inverse_of: false
end
