# A grid over the world: geohashes of 6 characters, about 1.2 km × 0.6 km at the
# equator. A place becomes a short name, and "who is near me" becomes "who is in
# these few cells", which any key-value store can answer.
module Cells
  LETTERS = "0123456789bcdefghjkmnpqrstuvwxyz"
  LENGTH = 6
  SIDE = 2**15 # 30 bits: 15 for the longitude, 15 for the latitude

  module_function

  def at(lat, lng) = [ column(lng), row(lat) ]
  def column(lng) = ((lng + 180) / 360.0 * SIDE).floor % SIDE
  def row(lat) = ((lat + 90) / 180.0 * SIDE).floor.clamp(0, SIDE - 1)

  # Bits of both, in turn, so that places with the same beginning are neighbors.
  # Not the other way round: two houses on both sides of a line can have names
  # that share nothing. Looking only at one's own cell is the classic mistake.
  def name(column, row)
    bits = 0
    14.downto(0) { |i| bits = bits << 2 | column[i] << 1 | row[i] }
    (LENGTH - 1).downto(0).map { |i| LETTERS[bits >> (5 * i) & 31] }.join
  end

  # Every cell that a circle touches (and some in the corners).
  def covering(lat, lng, meters)
    south, north, west, east = Geo.box(lat, lng, meters)
    first = ((west + 180) / 360.0 * SIDE).floor
    last = ((east + 180) / 360.0 * SIDE).floor
    columns = last - first >= SIDE ? (0...SIDE).to_a : (first..last).map { |column| column % SIDE } # across the date line
    columns.product((row(south)..row(north)).to_a)
  end

  # [south, north, west, east]
  def box(column, row)
    [ row * 180.0 / SIDE - 90, (row + 1) * 180.0 / SIDE - 90, column * 360.0 / SIDE - 180, (column + 1) * 360.0 / SIDE - 180 ]
  end

  # The nearest `count` things, by looking at bigger and bigger circles. The block
  # gets the new cells of each circle and returns [[id, lat, lng, ...], ...].
  #
  # Only what is inside the circle counts. A driver found in the corner of a cell
  # may be further away than one in a cell that we haven't looked at yet.
  def nearest(lat, lng, count, within:, start: 500.0)
    seen, found = Set.new, []
    meters = [ start, within ].min
    loop do
      fresh = covering(lat, lng, meters).reject { |cell| seen.include?(cell) }
      seen.merge(fresh)
      found.concat(yield(fresh).map { |entry| [ Geo.distance(lat, lng, entry[1], entry[2]), *entry ] }) if fresh.any?
      inside = found.select { |entry| entry[0] <= meters }
      return inside.min_by(count) { |entry| [ entry[0], entry[1].to_s ] } if inside.size >= count || meters >= within

      meters = [ meters * 2, within ].min
    end
  end
end
