class RoomType < ApplicationRecord
  belongs_to :hotel
  has_many :inventories, class_name: "RoomInventory", dependent: :delete_all
  has_many :reservations, dependent: :restrict_with_exception
end
