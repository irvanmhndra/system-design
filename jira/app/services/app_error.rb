# Raised anywhere in the app; ApplicationController turns it into the one error
# envelope, {"error": {"code", "message"}}.
class AppError < StandardError
  attr_reader :code, :status

  def initialize(code, message, status)
    @code = code
    @status = status
    super(message)
  end
end
