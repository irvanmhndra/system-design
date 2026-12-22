class Client < ApplicationRecord
  def self.digest(key) = Digest::SHA256.hexdigest(key)
end
