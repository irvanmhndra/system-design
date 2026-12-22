class User < ApplicationRecord
  # The user this access token belongs to, or nil. Used by HTTP requests and by
  # the WebSocket.
  def self.from_token(token)
    claims, = JWT.decode(token.to_s, Rails.configuration.x.jwt_secret, true,
                         algorithm: "HS256", iss: Rails.configuration.x.jwt_issuer, verify_iss: true)
    find_by(id: claims["sub"])
  rescue JWT::DecodeError
    nil
  end

  def token
    now = Time.now.to_i
    JWT.encode({ sub: id, iss: Rails.configuration.x.jwt_issuer, iat: now, exp: now + 3600 }, Rails.configuration.x.jwt_secret, "HS256")
  end
end
