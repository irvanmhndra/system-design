class Preference < ApplicationRecord
  CHANNELS = %w[email sms push].freeze
  CATEGORIES = %w[transactional marketing].freeze # security can't be switched off

  belongs_to :user
end
