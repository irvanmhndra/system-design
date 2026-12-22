RSpec.configure do |config|
  config.after do
    ActiveRecord::Base.connection.execute("TRUNCATE users RESTART IDENTITY CASCADE")
  end
end
