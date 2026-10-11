class LinksController < ApplicationController
  CREATE_LIMIT = 20 # per IP per minute

  # POST /v1/links {url, alias?, expires_at?}
  def create
    unless RateLimit.allow?("create:#{request.remote_ip}", limit: CREATE_LIMIT, period: 60)
      raise ApiError.new("rate_limited", "too many links created; try again in a minute", :too_many_requests)
    end

    link = Links::Create.call(url: params.require(:url), custom_alias: params[:alias], expires_at: params[:expires_at])
    render json: link, status: :created
  end

  # GET /v1/links/:code/stats
  def stats
    link = Link.find_by!(code: params[:code])
    by_day = DailyClick.where(code: link.code).order(:day).pluck(:day, :clicks).to_h { |d, n| [ d.iso8601, n ] }
    ClickCounter.pending(link.code).each { |day, n| by_day[day] = by_day.fetch(day, 0) + n }
    render json: { code: link.code, total_clicks: by_day.values.sum, by_day: by_day.sort.to_h }
  end
end
