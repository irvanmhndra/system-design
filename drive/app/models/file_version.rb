class FileVersion < ApplicationRecord
  belongs_to :node
  belongs_to :author, class_name: "User"
  has_many :version_chunks, -> { order(:position) }, dependent: nil, inverse_of: :file_version

  def readonly? = persisted?
  def summary = { number:, size:, author: author.handle, created_at: }
end
