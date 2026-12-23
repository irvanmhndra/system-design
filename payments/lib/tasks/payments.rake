namespace :payments do
  # Only for databases whose name ends in _demo: script/demo.rb starts from nothing.
  task reset: :environment do
    connection = ActiveRecord::Base.connection
    database = connection.current_database
    abort "refusing to reset #{database}" unless database.end_with?("_demo")

    tables = connection.tables - %w[schema_migrations ar_internal_metadata]
    connection.execute("TRUNCATE #{tables.join(', ')} RESTART IDENTITY CASCADE")
  end
end
