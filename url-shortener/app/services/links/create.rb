module Links
  # Creates a short link.
  #
  # Code generation: 7 random base62 characters (62^7 ≈ 3.5 trillion codes),
  # inserted directly; the UNIQUE index rejects a collision and we retry with
  # a new code. No "check if it exists, then insert" — that has a race window
  # between two servers. Random codes are also not guessable in sequence.
  class Create
    ALPHABET = [ *"0".."9", *"a".."z", *"A".."Z" ].freeze
    LENGTH = 7
    MAX_ATTEMPTS = 5

    def self.call(...) = new(...).call

    def initialize(url:, custom_alias: nil, expires_at: nil, generator: -> { random_code })
      @url = url
      @alias = custom_alias.presence
      @expires_at = parse_expiry(expires_at)
      @generator = generator
    end

    def call
      return insert!(@alias) if @alias

      attempts = 0
      begin
        attempts += 1
        insert!(@generator.call)
      rescue ActiveRecord::RecordNotUnique
        retry if attempts < MAX_ATTEMPTS # collision: astronomically rare at our scale
        raise
      end
    end

    def self.random_code = Array.new(LENGTH) { ALPHABET[SecureRandom.random_number(ALPHABET.size)] }.join

    private

    # ActiveRecord turns a time it can't read into nil, which here means "never expires".
    def parse_expiry(value)
      return if value.blank?

      time = Time.iso8601(value.to_s)
      return time if time.future?

      raise ApplicationController::ApiError.new("invalid_expiry", "expires_at has passed", :unprocessable_content)
    rescue ArgumentError
      raise ApplicationController::ApiError.new("invalid_expiry", "expires_at must be ISO 8601", :unprocessable_content)
    end

    def random_code = self.class.random_code

    def insert!(code)
      Link.create!(code:, long_url: @url, expires_at: @expires_at).tap { Resolve.remember(it) }
    rescue ActiveRecord::RecordNotUnique
      raise ApplicationController::ApiError.new("alias_taken", "that alias is already taken", :conflict) if @alias

      raise
    end
  end
end
