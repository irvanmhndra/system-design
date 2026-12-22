class Comment < ApplicationRecord
  belongs_to :issue
  belongs_to :author, class_name: "User"

  validates :body, presence: true, length: { maximum: 10_000 }

  def as_json(*)
    { id:, body:, author: author.summary, created_at: }
  end
end
