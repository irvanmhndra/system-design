namespace :demo do
  def demo_token(handle)
    abort "development only" if Rails.env.production?

    user = User.find_by(handle:) or
      abort "unknown user #{handle.inspect}; pick one of: #{User.order(:id).pluck(:handle).join(", ")} (run bin/rails db:seed first)"
    now = Time.now.to_i
    JWT.encode({ sub: user.id, iss: Rails.configuration.x.jwt_issuer, iat: now, exp: now + 3600 }, Rails.configuration.x.jwt_secret, "HS256")
  end

  desc "Print a 1-hour access token for a demo user, e.g. bin/rails 'demo:token[ana]'"
  task(:token, [ :handle ] => :environment) { |_, args| puts demo_token(args[:handle]) }

  desc "Two devices of the same user sync files through the running server"
  task sync: :environment do
    laptop = DriveClient.new("laptop", demo_token("ana"))
    phone = DriveClient.new("phone ", demo_token("ana"))
    name = "report-#{Time.now.strftime("%H%M%S")}.bin"
    original = Random.bytes(10 * DriveClient::CHUNK_SIZE)

    puts "1. The laptop uploads a new file, the phone syncs"
    id = laptop.upload(original, name:)["id"]
    [ laptop, phone ].each(&:sync)

    puts "2. The laptop changes a few bytes: only one chunk travels"
    edited = original.dup.tap { |bytes| bytes[200_000, 5] = "HELLO" }
    laptop.upload(edited, node_id: id)

    puts "3. The phone, which hasn't synced, edits the old version: both are kept"
    copy = phone.upload(original + "from the phone", node_id: id)
    [ laptop, phone ].each(&:sync)

    puts "4. The conflicted copy goes to the trash"
    phone.trash(copy["id"])
    [ laptop, phone ].each(&:sync)

    same = laptop.files.transform_values { |file| file[:content] } == phone.files.transform_values { |file| file[:content] }
    abort "The devices differ!" unless same && phone.files[id][:content] == edited
    puts "Both devices have the same files."
  end
end
