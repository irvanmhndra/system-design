class Url < ApplicationRecord
  belongs_to :host
  has_one :page

  def self.digest(url) = Digest::SHA256.hexdigest(url)
end
