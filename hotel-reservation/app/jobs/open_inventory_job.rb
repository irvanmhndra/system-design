# Daily: keep a rolling 365-night window on sale for every room type.
class OpenInventoryJob < ApplicationJob
  WINDOW = 365

  def perform
    RoomType.find_each { |rt| RoomInventory.open!(rt, from: Date.current, to: Date.current + WINDOW) }
  end
end
