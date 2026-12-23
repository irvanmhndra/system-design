class ReportsController < ApplicationController
  # GET /v1/top?seconds=300&limit=10&country=, your most clicked ads in the last
  # complete windows.
  def top
    seconds = integer_param(:seconds, 300)
    limit = integer_param(:limit, 10)
    invalid!("seconds must be 1 to 86400") unless seconds&.between?(1, MAX_RANGE_MS / 1000)
    invalid!("limit must be 1 to 100") unless limit&.between?(1, 100)

    to = Pipeline.window_start(Pipeline.now_ms)
    from = to - Pipeline.window_start(seconds * 1000 + Pipeline.settings.window_ms - 1)
    render json: {
      from: Report.iso(from), to: Report.iso(to), final: to <= Pipeline.final_until_ms,
      ads: Report.top(current_advertiser, from, to, country_param, limit)
    }
  end

  # How far behind each part of the pipeline is.
  def pipeline = render(json: Report.pipeline)
end
