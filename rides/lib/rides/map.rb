module Rides
  CITIES = {
    "jakarta" => { "center" => [ -6.2, 106.83 ], "radius" => 18.0 },
    "bandung" => { "center" => [ -6.917, 107.61 ], "radius" => 10.0 },
    "surabaya" => { "center" => [ -7.27, 112.75 ], "radius" => 12.0 }
  }.freeze

  SHARDS = %w[jakarta-west jakarta-east bandung surabaya].freeze

  # Which shard owns which place. A city is the natural unit: nobody in Bandung needs a
  # driver in Surabaya. But Jakarta alone has more drivers than one shard should hold,
  # so its big hexagons are split between two shards, west and east of the middle.
  # Near that line, a search has to ask both.
  module Map
    module_function

    def city(lat, lng) = city_of_cell(Hex.cell(lat, lng, 0))

    # A big hexagon belongs to a city if its centre is within the city's radius plus one
    # hexagon, so the hexagons cover the whole circle.
    def city_of_cell(cell)
      point = Hex.center(cell)
      CITIES.find { |_, city| Hex.km(point, city["center"]) <= city["radius"] + Hex::SIZES[0] }&.first
    end

    def shard_of_cell(cell)
      case city_of_cell(cell)
      when nil then nil
      when "jakarta" then Hex.center(cell)[1] < CITIES["jakarta"]["center"][1] ? "jakarta-west" : "jakarta-east"
      else city_of_cell(cell)
      end
    end

    def shard(lat, lng) = shard_of_cell(Hex.cell(lat, lng, 0))

    # The shards that own some of the small cells within k steps of a place.
    def shards_near(lat, lng, k)
      Hex.disk(Hex.cell(lat, lng, 1), k).map { |cell| shard(*Hex.center(cell)) }.compact.uniq
    end

    # A driver's home shard, where its offers and trips are kept, wherever it drives.
    # Drivers are named after their city, like jakarta-17.
    def home(driver)
      city = CITIES.each_key.find { |name| driver.start_with?("#{name}-") } or raise Refused.new("bad_request", "#{driver} has no city")
      shards = SHARDS.select { |shard| shard.start_with?(city) }
      shards[Zlib.crc32(driver) % shards.size]
    end

    # The big hexagons of a city, for the page.
    def cells(name)
      center = Hex.cell(*CITIES.fetch(name)["center"], 0)
      Hex.disk(center, 4).select { |cell| city_of_cell(cell) == name }
    end

    # Somewhere served, near the middle of a city.
    def place(name, random)
      city = CITIES.fetch(name)
      loop do
        angle = random.rand * 2 * Math::PI
        distance = Math.sqrt(random.rand) * city["radius"]
        x, y = Hex.xy(*city["center"])
        point = Hex.latlng(x + distance * Math.cos(angle), y + distance * Math.sin(angle)).map { |v| v.round(5) }
        return point if city(*point) == name
      end
    end
  end

  # What a ride costs: deterministic, so the workflow may work it out itself.
  def self.fare(from, to) = ((5000 + 3000 * Hex.km(from, to)) / 500).round * 500
end
