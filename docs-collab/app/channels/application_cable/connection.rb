module ApplicationCable
  # No login here: the token comes with the subscription, inside the encrypted
  # connection. Browsers can't add headers to a WebSocket, and a token in the
  # URL would end up in every log on the way.
  class Connection < ActionCable::Connection::Base
  end
end
