module Leaderboard
  # Every result counts on three boards. The day ends at midnight in UTC, for
  # everybody at the same moment: otherwise a player in Tokyo would have a head start.
  module Periods
    module_function

    def boards(time)
      day = time.utc
      { "all" => "all", "week" => day.strftime("week-%G-%V"), "day" => day.strftime("day-%F") }
    end

    def find(name, time) = boards(time).fetch(name) { raise Invalid, "a board is all, week or day" }
  end
end
