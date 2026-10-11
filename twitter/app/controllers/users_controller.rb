class UsersController < ApplicationController
  # POST /v1/users {handle, name} -> the token is shown once, never again.
  def create
    user, token = User.register!(**params.require(:user).permit(:handle, :name).to_h.symbolize_keys)
    render json: { user:, token: }, status: :created
  rescue ActiveRecord::RecordNotUnique
    render_error("handle_taken", "that handle is taken", :conflict) # lost a race the validation didn't see
  end

  def show = render(json: find_user)
end
