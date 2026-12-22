# Development only (see config/routes.rb): lets public/index.html log in as a demo user.
class DevTokensController < ActionController::API
  def show = render(json: { token: User.find_by!(handle: params[:handle]).token })
end
