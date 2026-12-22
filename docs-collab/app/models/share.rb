class Share < ApplicationRecord
  ROLES = %w[viewer editor].freeze

  belongs_to :document
  belongs_to :user
end
