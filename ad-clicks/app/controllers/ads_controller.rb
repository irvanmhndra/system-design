class AdsController < ApplicationController
  def index
    render json: { ads: current_advertiser.ads.order(:id).map { |ad| view(ad) } }
  end

  def create
    ad = current_advertiser.ads.new(name: params[:name])
    ad.save ? render(json: view(ad), status: :created) : invalid!(ad.errors.full_messages.to_sentence)
  end

  # GET /v1/ads/:id/clicks?from=&to=&country=, one entry per window. The default is
  # the last hour, up to now.
  def clicks
    ad = current_advertiser.ads.find(params[:id]) # someone else's ad: 404
    window = Pipeline.settings.window_ms
    to = Pipeline.window_start(time_param(:to, Pipeline.now_ms) + window - 1)
    from = Pipeline.window_start(time_param(:from, to - 3_600_000))
    invalid!("from must be before to, and at most 24 hours apart") unless from < to && to - from <= MAX_RANGE_MS

    windows = Report.windows(ad, from, to, country_param)
    render json: {
      ad_id: ad.id, window_seconds: window / 1000, final_until: Report.iso(Pipeline.final_until_ms),
      total: windows.sum { |entry| entry[:clicks] }, windows:
    }
  end

  private

  def view(ad) = { id: ad.id, name: ad.name }
end
