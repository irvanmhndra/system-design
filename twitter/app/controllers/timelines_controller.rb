class TimelinesController < ApplicationController
  before_action :authenticate!

  # GET /v1/timeline — home timeline (see HomeTimeline for the design).
  def show
    render_page(*HomeTimeline.new(current_user).page(**page_params))
  end
end
