# Demo users: bin/rails db:seed. Safe to run twice.
[ [ "ana", "Ana Wijaya" ], [ "budi", "Budi Santoso" ], [ "eko", "Eko Prasetyo" ] ].each do |handle, name|
  User.find_or_create_by!(handle:) { |user| user.name = name }
end

puts "Seeded. Start the server, then try: bin/rails demo:sync"
