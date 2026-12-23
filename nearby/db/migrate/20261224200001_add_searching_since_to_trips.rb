# A driver may give up after minutes on the way. Then the search starts again and
# needs its full time; counted from created_at it would be over at once.
class AddSearchingSinceToTrips < ActiveRecord::Migration[8.1]
  def change
    add_column :trips, :searching_since, :datetime, null: false, default: -> { "now()" }
    reversible { |dir| dir.up { execute "UPDATE trips SET searching_since = created_at" } }
  end
end
