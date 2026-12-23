module Rides
  # Hexagons over a flat map of Java, like Uber's H3 but on a plane. A hexagon has six
  # neighbours, all equally far away; a square has four at one distance and four
  # corners 1.41 times as far, so "the cells around me" is a lopsided circle.
  #
  # A cell is "resolution:q:r" in axial coordinates (pointy top). Resolution 0 cells are
  # 8 km from centre to corner and say which shard owns a place; resolution 1 cells are
  # 0.5 km and are what drivers are filed under.
  module Hex
    LAT0 = -6.8 # the map is flat around here; at Java's size the error is under 1 %
    LNG0 = 107.0
    KM_PER_LAT = 110.57
    KM_PER_LNG = 111.32 * Math.cos(LAT0 * Math::PI / 180)
    SIZES = [ 8.0, 0.5 ].freeze # km from the centre to a corner
    SQRT3 = Math.sqrt(3)
    DIRECTIONS = [ [ 1, 0 ], [ 1, -1 ], [ 0, -1 ], [ -1, 0 ], [ -1, 1 ], [ 0, 1 ] ].freeze

    module_function

    # Kilometres east and north of the map's middle.
    def xy(lat, lng) = [ (lng - LNG0) * KM_PER_LNG, (lat - LAT0) * KM_PER_LAT ]
    def latlng(x, y) = [ LAT0 + y / KM_PER_LAT, LNG0 + x / KM_PER_LNG ]

    def km(a, b)
      (ax, ay), (bx, by) = xy(*a), xy(*b)
      Math.hypot(ax - bx, ay - by)
    end

    def cell(lat, lng, resolution)
      x, y = xy(lat, lng)
      size = SIZES.fetch(resolution)
      q, r = round((SQRT3 / 3 * x - y / 3.0) / size, (2.0 / 3 * y) / size)
      "#{resolution}:#{q}:#{r}"
    end

    def parse(cell) = cell.split(":").map { |part| Integer(part) }

    def center_xy(cell)
      resolution, q, r = parse(cell)
      size = SIZES.fetch(resolution)
      [ size * SQRT3 * (q + r / 2.0), size * 1.5 * r ]
    end

    def center(cell) = latlng(*center_xy(cell))

    # Corners in kilometres, to draw it.
    def corners_xy(cell)
      x, y = center_xy(cell)
      size = SIZES.fetch(parse(cell).first)
      Array.new(6) { |i| [ x + size * Math.cos(Math::PI / 180 * (60 * i - 30)), y + size * Math.sin(Math::PI / 180 * (60 * i - 30)) ] }
    end

    def neighbors(cell)
      resolution, q, r = parse(cell)
      DIRECTIONS.map { |dq, dr| "#{resolution}:#{q + dq}:#{r + dr}" }
    end

    # Every cell at most k steps away: 1, 7, 19, 37 ... cells.
    def disk(cell, k)
      resolution, q, r = parse(cell)
      (-k..k).flat_map do |dq|
        ([ -k, -dq - k ].max..[ k, -dq + k ].min).map { |dr| "#{resolution}:#{q + dq}:#{r + dr}" }
      end
    end

    def steps(a, b)
      (_, aq, ar), (_, bq, br) = parse(a), parse(b)
      ((aq - bq).abs + (ar - br).abs + (aq + ar - bq - br).abs) / 2
    end

    # The nearest cell centre to a point given in cell units: round the three cube
    # coordinates and fix the one that moved most, so they still add up to zero.
    def round(q, r)
      s = -q - r
      rq, rr, rs = q.round, r.round, s.round
      dq, dr, ds = (rq - q).abs, (rr - r).abs, (rs - s).abs
      if dq > dr && dq > ds
        rq = -rr - rs
      elsif dr > ds
        rr = -rq - rs
      end
      [ rq, rr ]
    end
  end
end
