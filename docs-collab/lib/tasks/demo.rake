namespace :demo do
  desc "Print a 1-hour access token for a demo user, e.g. bin/rails 'demo:token[ana]'"
  task(:token, [ :handle ] => :environment) do |_, args|
    abort "development only" if Rails.env.production?

    puts User.find_by!(handle: args[:handle]).token
  end
end
