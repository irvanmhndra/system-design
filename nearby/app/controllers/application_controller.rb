class ApplicationController < ActionController::API
  wrap_parameters false

  rescue_from(AppError) { |e| render_error(e.code, e.message, e.status) }
  rescue_from(ActiveRecord::RecordNotFound) { render_error("not_found", "not found", :not_found) }
  rescue_from(ActionController::BadRequest, ActionDispatch::Http::Parameters::ParseError) { render_error("invalid", "the request can't be read", :bad_request) }
  rescue_from(ActiveRecord::ConnectionNotEstablished, RedisClient::ConnectionError) do |e|
    Rails.logger.error("#{e.class}: #{e.message}")
    response.headers["Retry-After"] = "1"
    render_error("unavailable", "try again shortly", :service_unavailable)
  end

  private

  attr_reader :person

  def authenticate!(role = nil)
    token = request.authorization.to_s.scrub[/\ABearer (tk_\h{40})\z/, 1]
    @person = token && Person.find_by(token_digest: Person.digest(token))
    return render_error("unauthorized", "missing or invalid token", :unauthorized) unless @person

    render_error("forbidden", "this is for #{role}s", :forbidden) if role && @person.role != role
  end

  def invalid!(message) = raise(AppError.new("invalid", message, :unprocessable_content))

  # Numbers, not text, and nothing at the poles, where a longitude means nothing.
  def place(value, name)
    lat, lng = value.is_a?(ActionController::Parameters) ? value.values_at(:lat, :lng) : nil
    invalid!("#{name} needs lat (-85 to 85) and lng (-180 to 180) as numbers") unless lat.is_a?(Numeric) && lng.is_a?(Numeric) && lat.between?(-85, 85) && lng.between?(-180, 180)
    [ lat.to_f, lng.to_f ]
  end

  # From a query string, where everything is text.
  def place_in_query
    numbers = [ params[:lat], params[:lng] ].map { |text| Float(text, exception: false) if text.is_a?(String) }
    place(ActionController::Parameters.new(lat: numbers[0], lng: numbers[1]), "the query")
  end

  def render_error(code, message, status) = render(json: { error: { code:, message: } }, status:)

  # Rider and driver see different things: nobody learns more than they need.
  def trip_json(trip)
    driver = trip.driver_id if trip.status.in?(%w[accepted riding])
    shown = { id: trip.id, status: trip.status, pickup: { lat: trip.pickup_lat, lng: trip.pickup_lng }, dropoff: { lat: trip.dropoff_lat, lng: trip.dropoff_lng }, pickup_meters: trip.pickup_meters, created_at: trip.created_at }
    if person.role == "driver"
      shown.merge(rider: trip.status == "offered" ? nil : { name: trip.rider.name }, offer_expires_at: trip.offer_expires_at)
    else
      shown.merge(driver: driver && { name: trip.driver.name, location: location_json(driver) })
    end
  end

  # Without Redis the trip goes on, only the moving dot is missing.
  def location_json(driver_id)
    place = Locations.find([ driver_id ])[driver_id]
    place && { lat: place.lat, lng: place.lng, seconds_ago: place.seconds_ago }
  rescue RedisClient::Error
    nil
  end
end
