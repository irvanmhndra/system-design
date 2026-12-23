module Flix
  SEGMENT = 4 # seconds of video in one file
  LADDER = [ 150, 400, 800, 1400, 2400 ].freeze # the qualities, in kilobits a second
  HEIGHTS = [ 180, 270, 360, 540, 720 ].freeze
  REGIONS = %w[jakarta surabaya medan].freeze
  NEW = "t000" # the new series: on the edges before it may be watched

  # What there is to watch. It changes slowly and is known in advance, which is what
  # lets the caches be filled the night before instead of when somebody asks.
  module Catalog
    COUNT = 120
    SEGMENTS = 15 # a minute each, so a demo sees whole plays
    CLIPS = 6 # real video files on this machine; titles take turns using them
    TASTE = 1.0 # Zipf: the n-th most watched title is watched 1/n as often as the first
    GENRES = %w[Drama Comedy Thriller Documentary Animation Horror].freeze
    FIRST = %w[Silent Monsoon Harbour Midnight Paper Iron Hidden Island Garden Signal River Golden Broken Northern Lantern Glass Empire Tide Ember Orchard Frontier Echo Velvet Copper].freeze
    SECOND = %w[Days Letters Road House Season Hours Line Kings Ward Tapes Sisters Code].freeze

    module_function

    def titles = @titles ||= Array.new(COUNT) { |i| format("t%03d", i + 1) }
    def all = [ NEW ] + titles
    def number(title) = title[1..].to_i

    def name(title)
      return "Season of Rain" if title == NEW

      n = number(title) # FIRST by the remainder and SECOND by the quotient: never twice the same
      "#{FIRST[n % FIRST.size]} #{SECOND[(n / FIRST.size + n) % SECOND.size]}"
    end

    def genre(title) = title == NEW ? "Drama" : GENRES[number(title) % GENRES.size]
    def clip(title) = number(title) % CLIPS
    def info(title) = { "id" => title, "name" => name(title), "genre" => genre(title), "clip" => clip(title), "minutes" => SEGMENTS * SEGMENT / 60.0 }

    # Kilobytes of one file at a bitrate.
    def kb(bitrate) = bitrate * SEGMENT / 8
    def title_kb = SEGMENTS * LADDER.sum { |bitrate| kb(bitrate) }
    def key(title, bitrate, segment) = "#{title}/#{bitrate}/#{segment}"

    # How likely a play in a region is each title. The regions share most of their
    # taste, but a quarter of the ranks are their own.
    def popularity(region)
      (@popularity ||= {})[region] ||= begin
        ranked = titles.shuffle(random: Random.new(7))
        local = Random.new(Zlib.crc32(region))
        (COUNT / 4).times do
          i, j = local.rand(COUNT), local.rand(COUNT)
          ranked[i], ranked[j] = ranked[j], ranked[i]
        end
        weights = ranked.each_with_index.to_h { |title, i| [ title, 1.0 / ((i + 1)**TASTE) ] }
        total = weights.values.sum
        weights.transform_values { |weight| weight / total }
      end
    end

    # A viewer likes some genres more: what they pick is the region's popularity,
    # weighted by their taste. That is what makes "because you watched" work.
    def pick(region, random, taste: nil)
      chances = popularity(region)
      chances = chances.to_h { |title, chance| [ title, chance * taste.fetch(genre(title), 1.0) ] } if taste
      left = random.rand * chances.values.sum
      chances.each do |title, chance|
        left -= chance
        return title if left <= 0
      end
      titles.last
    end

    def taste(random) = GENRES.to_h { |genre| [ genre, 0.2 ] }.merge(GENRES.sample(2, random:).to_h { |genre| [ genre, 3.0 ] })
  end
end
