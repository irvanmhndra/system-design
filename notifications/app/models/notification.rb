class Notification < ApplicationRecord
  belongs_to :client
  belongs_to :user
  belongs_to :template
  belongs_to :campaign, optional: true
  has_many :deliveries, -> { order(:channel) }, inverse_of: :notification
end
