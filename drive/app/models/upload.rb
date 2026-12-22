class Upload < ApplicationRecord
  TTL = 24.hours

  belongs_to :user
  belongs_to :parent, class_name: "Node", optional: true
  belongs_to :node, optional: true
  belongs_to :file_version, optional: true

  def completed? = status == "completed"
  def expired? = status == "expired" || (!completed? && expires_at.past?)

  def shas = manifest.map { |chunk| chunk["sha256"] }
  def target_id = node_id || parent_id

  # Uploads land here first, under this upload's own prefix, and only move to
  # chunks/ on completion. Checking chunks/ directly would answer "does anyone
  # on this service have this content?", which is not for this user to know.
  def staging_prefix = "staging/#{id}/"
  def staging_key(sha) = "#{staging_prefix}#{sha}"

  # Manifest entries whose bytes we still need from this user.
  def missing
    have = Uploads::KnownChunks.for(user:, node:, shas:) | ObjectStore.list(staging_prefix)
    manifest.uniq { |chunk| chunk["sha256"] }.reject { |chunk| have.include?(chunk["sha256"]) }
  end
end
