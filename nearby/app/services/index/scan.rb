module Index
  # Looks at everybody. Always right, so the others are tested against it.
  class Scan
    def initialize = @places = {}
    def put(id, lat, lng) = @places[id] = [ lat, lng ]
    def delete(id) = @places.delete(id)
    def size = @places.size

    # [[meters, id, lat, lng], ...], nearest first
    def nearest(lat, lng, count, within: Geo::HALF_WAY_ROUND)
      @places.filter_map { |id, (a, b)| (meters = Geo.distance(lat, lng, a, b)) <= within && [ meters, id, a, b ] }.min_by(count) { |entry| [ entry[0], entry[1].to_s ] }
    end
  end
end
