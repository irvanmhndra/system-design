# searching → offered → accepted → riding → completed
#     ↑_________|__________|                 (declined, expired, driver gave up)
class Trip < ApplicationRecord
  WITH_DRIVER = %w[offered accepted riding].freeze
  ACTIVE = [ "searching", *WITH_DRIVER ].freeze

  belongs_to :rider, class_name: "Person"
  belongs_to :driver, class_name: "Person", optional: true
  has_many :offers

  def self.current_for(driver_id) = find_by(driver_id:, status: WITH_DRIVER)
end
