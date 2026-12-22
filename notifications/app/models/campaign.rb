class Campaign < ApplicationRecord
  belongs_to :client
  belongs_to :template
  has_many :notifications
end
