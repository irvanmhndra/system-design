RSpec.configure do |config|
  config.after do
    ActiveRecord::Base.connection.execute("TRUNCATE users, chunks RESTART IDENTITY CASCADE")
    FileUtils.rm_rf(ObjectStore.root)
  end
end
