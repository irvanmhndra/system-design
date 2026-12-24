# One track of one listener's Discover Weekly for one week.
class DiscoverWeeklyEntry < ApplicationRecord
  self.table_name = "discover_weekly"
  self.primary_key = %i[week user_id position]

  belongs_to :track
end
