RSpec.configure do |config|
  config.after do
    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE discover_weekly, track_neighbors, recommendation_runs, statement_lines, plays, statements,
               tracks, artists, rights_holders, users RESTART IDENTITY CASCADE
    SQL
  end
end
