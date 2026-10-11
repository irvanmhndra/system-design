class Tweet < ApplicationRecord
  belongs_to :user
  has_many :likes # removed by the FK (on_delete: :cascade) when a tweet is deleted

  validates :body, presence: true, length: { maximum: 280 }

  before_create { self.id ||= Snowflake.default.next_id }

  # Ids are sent as strings: a 64-bit integer doesn't fit in a JavaScript
  # number (max safe 2^53), which is exactly why Twitter's API added "id_str".
  def as_json(liked: false)
    { id: id.to_s, body:, likes_count:, liked:, created_at: created_at.iso8601(3), user: { handle: user.handle, name: user.name } }
  end
end
