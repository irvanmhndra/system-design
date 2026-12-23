# The rules file, read again when it changes.
class Rules
  attr_reader :all, :callers

  class << self
    def current
      return @current if @current && Limits.now < @look_again

      @lock ||= Mutex.new
      @lock.synchronize { look } if @current.nil? || !@lock.locked?
      @current
    end

    def reset = @current = @version = nil

    private

    def look
      @look_again = Limits.now + Limits.settings.reload_seconds
      text = File.read(Limits.settings.rules_file)
      return if @current && @version == text

      @version = text
      @current = new(YAML.safe_load(text))
      Rails.logger.info("limits: #{@current.all.size} rules loaded")
    rescue StandardError => e # whatever is wrong with the file, the API goes on
      raise unless @current # nothing to go on with: better not to start

      Rails.logger.error("limits: the new rules are refused, the old ones stay: #{e.message}")
    end
  end

  def initialize(data)
    raise Rule::Invalid, "the file needs a list of rules" unless data.is_a?(Hash) && data["rules"].is_a?(Array) && data["rules"].all?(Hash)

    @all = data["rules"].map { |rule| Rule.new(rule) }.freeze
    twice = @all.map(&:name).tally.select { |_, count| count > 1 }.keys
    raise Rule::Invalid, "two rules have the name #{twice.first}" if twice.any?

    @callers = data["callers"] || {}
    @for = Hash.new { |hash, action| hash[action] = @all.select { |rule| rule.for?(action) } }
  end

  def for(action) = @for[action]
end
