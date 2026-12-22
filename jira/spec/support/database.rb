RSpec.configure do |config|
  config.after do
    ActiveRecord::Base.connection.execute("TRUNCATE organizations RESTART IDENTITY CASCADE")
  end
end
