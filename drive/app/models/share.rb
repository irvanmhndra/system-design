class Share < ApplicationRecord
  belongs_to :node
  belongs_to :user

  validates :role, inclusion: { in: %w[viewer editor] }

  def summary = { user: user.summary, role: }
end
