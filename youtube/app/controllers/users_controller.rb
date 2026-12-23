class UsersController < ApplicationController
  skip_before_action :authenticate!, only: :create

  # A channel, and its token, shown once.
  def create
    user, token = User.create_with_token!(name: string_param(:name, max: 50, required: true).strip)
    render json: { id: user.id, name: user.name, token: }, status: :created
  end

  def me = render(json: { id: current_user.id, name: current_user.name })
end
