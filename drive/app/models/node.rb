# A file or a folder. Two separate version numbers, on purpose:
# - version      the content. Uploading bumps it.
# - lock_version the metadata (name, folder). Renaming and moving bump it.
# So renaming a file on the laptop while editing it on the phone is no conflict.
class Node < ApplicationRecord
  belongs_to :owner, class_name: "User"
  belongs_to :parent, class_name: "Node", optional: true
  has_many :file_versions, dependent: nil # the database cascades
  has_many :shares, dependent: nil

  normalizes :name, with: ->(name) { name.to_s.unicode_normalize(:nfc).strip }
  validates :name, length: { in: 1..255 }, exclusion: { in: %w[. ..] },
                   format: { without: %r{[/\u0000-\u001f]}, message: "can't contain / or control characters" }

  scope :live, -> { where(trashed_at: nil) }

  def folder? = kind == "folder"
  def file? = kind == "file"
  def root? = parent_id.nil?

  # Friendlier than letting the unique index fail. Safe from races because
  # callers hold the drive lock; the index is still there as the last guard.
  def self.name_taken?(parent_id, name, except: nil)
    live.where(parent_id:).where("lower(name) = lower(?)", name).where.not(id: except).exists?
  end

  def self.ensure_name_free!(parent_id, name, except: nil)
    return unless name_taken?(parent_id, name, except:)

    raise AppError.new("name_taken", "this folder already has an item called #{name.inspect}", :conflict)
  end
end
