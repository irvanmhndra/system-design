class IngestController < ApplicationController
  # POST /v1/logs  (Authorization: Bearer <service api key>)
  # Body: {"logs": [ {...}, ... ]} as JSON, or one JSON object per line
  # (Content-Type: application/x-ndjson), which is what log shippers stream.
  def create
    result = Logs::Ingest.call(service: current_service, entries:)
    render json: { accepted: result.accepted, rejected: result.rejected }, status: :accepted
  end

  private

  def current_service
    key = request.authorization.to_s[/\ABearer (.+)\z/, 1]
    Service.authenticate(key) || raise(ApiError.new("unauthorized", "missing or invalid API key", :unauthorized))
  end

  def entries
    if request.media_type == "application/x-ndjson"
      request.raw_post.each_line.filter_map { it.strip.presence && (JSON.parse(it) rescue :invalid) }
    else
      logs = params.require(:logs)
      raise ApiError.new("invalid_body", "logs must be an array", :unprocessable_content) unless logs.is_a?(Array)

      logs.map { it.respond_to?(:to_unsafe_h) ? it.to_unsafe_h.deep_stringify_keys : it }
    end
  end
end
