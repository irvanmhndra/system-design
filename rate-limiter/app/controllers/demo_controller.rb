# Something to protect. The limits are in config/limits.yml.
class DemoController < ApplicationController
  before_action { response.headers["Cache-Control"] = "no-store" }

  def fixed_window = ok
  def sliding_log = ok
  def sliding_window = ok
  def token_bucket = ok
  def search = ok

  # There is no account behind it, so nobody ever gets in.
  def login
    raise AppError.new("invalid", "email and password must be text", :unprocessable_content) unless params[:email].is_a?(String) && params[:password].is_a?(String)

    render_error("unauthorized", "wrong email or password", :unauthorized)
  end

  # A slow one. ms: how slow.
  def report
    sleep params.fetch(:ms, "1000").to_i.clamp(0, 10_000) / 1000.0
    ok
  end

  private

  def ok = render(json: { ok: true })
end
