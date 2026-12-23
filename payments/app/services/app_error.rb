# A problem the client caused and can read about.
class AppError < StandardError
  attr_reader :code, :status

  def initialize(code, message, status)
    super(message)
    @code = code
    @status = status
  end
end
