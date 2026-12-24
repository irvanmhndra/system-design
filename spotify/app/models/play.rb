class Play < ApplicationRecord
  # Played for at least this long, a play is a stream: it counts, and pays.
  STREAM_MS = 30_000

  belongs_to :user
  belongs_to :track
  belongs_to :statement, optional: true
end
