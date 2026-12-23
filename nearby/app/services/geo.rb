# Distances on a ball. In meters and degrees.
module Geo
  RADIUS = 6_371_008.8
  RAD = Math::PI / 180
  HALF_WAY_ROUND = Math::PI * RADIUS

  module_function

  # Haversine. Straight through the air: a river without a bridge isn't in it.
  def distance(lat1, lng1, lat2, lng2)
    a = Math.sin((lat2 - lat1) * RAD / 2)**2 + Math.cos(lat1 * RAD) * Math.cos(lat2 * RAD) * Math.sin((lng2 - lng1) * RAD / 2)**2
    2 * RADIUS * Math.asin([ Math.sqrt(a), 1.0 ].min)
  end

  # The smallest box of latitudes and longitudes around a circle:
  # [south, north, west, east]. West may be below -180 and east above 180.
  #
  # One degree of longitude is 111 km at the equator and nothing at the poles, so
  # the box gets wider with the latitude. And it is widest not at the middle of the
  # circle but a bit nearer to the pole; hence the asin and not just a division.
  def box(lat, lng, meters)
    angle = meters / RADIUS
    north, south = lat + angle / RAD, lat - angle / RAD
    return [ [ south, -90.0 ].max, [ north, 90.0 ].min, -180.0, 180.0 ] if north >= 90 || south <= -90 # a pole is inside

    wide = Math.asin(Math.sin(angle) / Math.cos(lat * RAD)) / RAD
    [ south, north, lng - wide, lng + wide ]
  end

  # No point in the box is nearer than this.
  def at_least(lat, lng, south, north, west, east)
    up = [ south - lat, lat - north, 0 ].max * RAD
    return up * RADIUS if lng.between?(west, east)

    side = [ (west - lng) % 360, (lng - east) % 360 ].min
    across = Math.asin(Math.sin(side * RAD) * Math.cos(lat * RAD)) # to that meridian
    [ up, across ].max * RADIUS
  end

  # Some meters north and east of a point. For short ways, not near a pole.
  def move(lat, lng, north, east)
    [ lat + north / RADIUS / RAD, lng + east / (RADIUS * Math.cos(lat * RAD)) / RAD ]
  end
end
