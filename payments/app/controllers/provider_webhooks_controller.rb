class ProviderWebhooksController < ApplicationController
  def create
    body = request.raw_post
    unless Signature.valid?(request.headers["Provider-Signature"], Pay.settings.provider_secret, body)
      return render_error("unauthorized", "the signature is wrong or too old", :unauthorized)
    end

    event = JSON.parse(body)
    invalid!("not an event") unless event.is_a?(Hash)
    ProviderEvents.receive(event)
    head :no_content
  rescue JSON::ParserError
    invalid!("not an event")
  end
end
