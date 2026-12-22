class Document < ApplicationRecord
  belongs_to :owner, class_name: "User"
  has_many :shares

  def self.visible_to(user) = where(owner: user).or(where(id: Share.where(user:).select(:document_id)))

  # "owner", "editor", "viewer" or nil.
  def role_of(user) = user.id == owner_id ? "owner" : shares.find_by(user:)&.role

  # The text as it was: the nearest snapshot before it, plus what came after.
  def content_at(number)
    snapshot = Snapshot.where(document_id: id, revision: ..number).order(revision: :desc).first
    Operation.where(document_id: id, revision: (snapshot&.revision.to_i + 1)..number).order(:revision).pluck(:ops)
             .reduce(snapshot&.content || "") { |text, ops| Ot.apply(text, ops) }
  end

  def stream = "document:#{id}"
end
