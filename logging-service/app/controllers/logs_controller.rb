# Read side. In production this sits behind SSO / an internal network; here
# it's open so you can explore.
class LogsController < ApplicationController
  # GET /v1/logs?service=&level=&q=&trace_id=&since=&until=&cursor=&limit=
  def index
    result = Logs::Search.call(
      service: params[:service], level: params[:level], q: params[:q], trace_id: params[:trace_id],
      since: time_param(:since), until_time: time_param(:until), cursor: params[:cursor].presence,
      limit: params.fetch(:limit, 100).to_i.clamp(1, 500)
    )
    render json: result
  end

  # GET /v1/traces/:trace_id — one request's journey across services, in order.
  def trace
    logs = LogEntry.where(trace_id: params[:trace_id], ts: time_param(:since) || 1.day.ago..).order(:ts, :id).limit(1_000)
    render json: { trace_id: params[:trace_id], services: logs.map(&:service).uniq, logs: }
  end

  # GET /v1/stats?minutes=60 — entries per service and level (what dashboards/alerts read).
  def stats
    minutes = params.fetch(:minutes, 60).to_i.clamp(1, 24 * 60)
    counts = LogEntry.where(ts: minutes.minutes.ago..).group(:service, :level).count
    by_service = counts.each_with_object(Hash.new { |h, k| h[k] = LogEntry::LEVELS.index_with(0) }) { |((svc, lvl), n), acc| acc[svc][lvl] = n }
    render json: { minutes:, buffer_backlog: LogBuffer.backlog, services: by_service }
  end

  private

  def time_param(key)
    params[key].presence && Time.iso8601(params[key])
  rescue ArgumentError
    raise ApiError.new("invalid_time", "#{key} must be ISO 8601", :unprocessable_content)
  end
end
