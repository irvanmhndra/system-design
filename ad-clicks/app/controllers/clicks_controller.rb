class ClicksController < ApplicationController
  skip_before_action :authenticate!

  # POST /v1/clicks {clicks: [...]}. 202: on the log, counted within seconds.
  # Sending the same click again is safe, and the right thing after a timeout.
  def create
    clicks = params.to_unsafe_h["clicks"]
    invalid!("clicks must be a list of 1 to #{Ingest::MAX_BATCH}") unless clicks.is_a?(Array) && clicks.size.between?(1, Ingest::MAX_BATCH)

    results = Ingest.call(clicks.map { |click| click.is_a?(Hash) ? click.to_h.stringify_keys : click })
    response.headers["Retry-After"] = "1" if results.any? { |result| result[:status] == "retry_later" }
    tally = results.map { |result| result[:status] }.tally
    render status: :accepted, json: {
      accepted: tally.fetch("accepted", 0), duplicates: tally.fetch("duplicate", 0), retry_later: tally.fetch("retry_later", 0),
      results:
    }
  end
end
