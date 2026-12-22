RSpec.configure do |config|
  config.after { ActiveRecord::Base.connection.execute("TRUNCATE hosts RESTART IDENTITY CASCADE") }
end
