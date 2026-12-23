class Ad < ApplicationRecord
  belongs_to :advertiser

  validates :name, presence: true, length: { maximum: 200 }
end
