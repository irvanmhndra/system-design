namespace :demo do
  desc "Print a 1-hour access token for a demo user, e.g. bin/rails 'demo:token[ana]'"
  task :token, [ :handle ] => :environment do |_, args|
    abort "development only" if Rails.env.production?

    user = User.find_by(handle: args[:handle]) or
      abort "unknown user #{args[:handle].inspect}; pick one of: #{User.order(:id).pluck(:handle).join(", ")} (run bin/rails db:seed first)"
    now = Time.now.to_i
    claims = { sub: user.id, iss: Rails.configuration.x.jwt_issuer, iat: now, exp: now + 3600 }
    puts JWT.encode(claims, Rails.configuration.x.jwt_secret, "HS256")
  end
end
