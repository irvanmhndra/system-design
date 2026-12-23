# Something that two sides see differently. A person decides what it means; the
# program only makes sure that nobody can overlook it.
class Discrepancy < ApplicationRecord
  scope :open, -> { where(resolved_at: nil) }

  def self.record(kind, reference, details) = insert_all([ { kind:, reference:, details: } ], unique_by: %i[kind reference])

  def as_public = { id:, kind:, reference:, details:, resolved_at: resolved_at&.iso8601, note:, created_at: created_at.iso8601 }
end
