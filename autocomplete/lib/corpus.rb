# Made-up searches to try things with: combinations of words, a few very popular
# and most of them rare, as real searches are (Zipf: the n-th phrase is searched
# for 1/n as often as the first).
class Corpus
  THINGS = %w[coffee tea bread noodles rice chicken tofu soup salad curry pancake chocolate cheese mango banana avocado bicycle
              motorbike car train bus flight hotel hostel beach mountain volcano island lake river camera phone laptop keyboard
              monitor headphones guitar piano drum violin camping hiking running swimming yoga football badminton chess garden
              kitchen bathroom bedroom sofa table chair lamp window door roof paint shoes jacket dress shirt hat bag watch ring
              school university course teacher exam job salary interview tax insurance passport visa weather news map museum
              library cinema concert festival wedding birthday baby cat dog bird fish horse snake spider doctor dentist hospital].freeze
  BEFORE = [ nil, "best", "cheap", "how to choose a", "used", "small", "vintage", "easy", "new", "electric", "homemade", "healthy", "famous", "modern", "simple" ].freeze
  AFTER = [ nil, "near me", "for beginners", "for kids", "recipe", "price", "review", "ideas", "tutorial", "repair", "for sale", "today", "in jakarta",
            "in bandung", "in bali", "in yogyakarta", "in surabaya", "history", "photos", "tips", "size guide", "online", "delivery", "at home", "2026" ].freeze

  def initialize(size, seed: 1)
    random = Random.new(seed)
    all = BEFORE.product(THINGS, AFTER).map { |words| words.compact.join(" ") }
    @phrases = all.shuffle(random:).first(size)
    # More than the combinations give: numbered models.
    @phrases += Array.new(size - @phrases.size) { |i| "#{THINGS[i % THINGS.size]} model #{i}" } if @phrases.size < size
  end

  attr_reader :phrases

  # { phrase => count }
  def counts(top: 10_000) = @phrases.each_with_index.to_h { |phrase, i| [ phrase, [ top / (i + 1), 3 ].max ] }

  # One search, as likely as it is popular.
  def pick(random) = @phrases[(@phrases.size**random.rand).floor - 1]
end
