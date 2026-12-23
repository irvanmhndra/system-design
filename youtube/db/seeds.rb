# A channel to try the API with. Prints its token once: bin/rails db:seed
unless User.exists?(name: "Demo")
  _, token = User.create_with_token!(name: "Demo")
  puts "Demo's token: #{token}"
end
