class Artist < ApplicationRecord
  belongs_to :rights_holder
  has_many :tracks
end
