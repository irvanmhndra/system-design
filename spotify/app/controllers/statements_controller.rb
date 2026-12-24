class StatementsController < ApplicationController
  before_action :authenticate_admin!

  def index
    render json: { statements: Statement.order(month: :desc).map { |s| s.as_json.except(:lines) } }
  end

  def show
    month = params[:month].to_s.match?(/\A\d{4}-(0[1-9]|1[0-2])\z/) ? Date.parse("#{params[:month]}-01") : nil
    raise AppError.new("invalid", "month must look like 2026-11", :unprocessable_entity) unless month

    render json: Statement.find_by!(month:)
  end
end
